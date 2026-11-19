defmodule AlterneraProxy.Pipelines.Declarations do
  @moduledoc """
  The parameters a pipeline declares (spec 059 FR-001, FR-007, FR-010,
  Q10), stored on the pipeline's `parameters` attribute, in order:

      [%{"name" => "name", "required" => true, "type" => "text",
         "kind" => "input", "description" => "the name to greet"},
       %{"name" => "lang", "required" => false, "type" => "text",
         "kind" => "input", "default" => "en", "description" => "sv, de or en"}]

  A parameter's `kind` says who fills it (spec 063 D5): `input` (the
  default), a Call step or Lua `pipeline.call`; `inner`, the pipelines
  inside a wrapper's Continue, with a To row to `{"in": "outer", "name":
  …}` (Q10). Both kinds are read as `input.<name>`. The kinds of spec 059,
  `call` and `wrapper`, are refused, naming the kind that replaced them.

  A name follows the input name rule (`Pipelines.CallInputs.name?/1`);
  `type` is `text` (the default), `number`, `boolean` or `json`; a
  `default` only on an optional parameter; it must convert to the type
  and hold at most what a variable may (`Location.max_var_bytes/0`). At
  most 32 parameters, as a Call passes at most 32 inputs.

  An empty list declares nothing: the pipeline takes any input, as in
  spec 056 S4. A declaring pipeline's input parameters are bound with
  `bind/3` before any of its steps runs: an omitted optional parameter
  gets its default, each value is converted to its type (`convert/2`),
  and a missing required one, a value that does not convert, a name not
  declared or an inner parameter is an error the runner turns into
  `input_error`. Only an omitted input is missing: an empty text is a
  value and replaces the default.

  `errors/1` is the save's check of the declaration
  (`Changes.ValidateDeclarations`); `normalize/1` the form it is stored
  in.

  An inner parameter is read from what the pipelines inside wrote
  (`inner_input/2`, its default when none did); `check_inner/4` holds
  those values to the declaration when the response comes back through
  the wrapper's Continue.
  """

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.JsonSchema
  alias AlterneraProxy.Plugin.ValueType

  require Logger

  @max 32
  @types ~w(text number boolean json)
  @kinds ~w(input inner)
  # Spec 059's kinds, refused with the name that replaced them (spec 063).
  @renamed %{"call" => "input", "wrapper" => "inner"}
  @keys ~w(name required type kind default description schema)
  @max_schema_bytes 65_536

  @typedoc "A stored parameter (string keys), as `normalize/1` leaves it."
  @type parameter :: %{required(String.t()) => term()}

  @doc "The types a parameter may have."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "The kinds a parameter may have."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The most parameters a pipeline declares."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  What is wrong with a stored declaration (nil or a list), one message per
  problem, `"parameter <n> (<name>): …"`; `[]` when it is valid.
  """
  @spec errors(term()) :: [String.t()]
  def errors(nil), do: []

  def errors(list) when is_list(list) and length(list) > @max,
    do: ["a pipeline declares at most #{@max} parameters"]

  def errors(list) when is_list(list) do
    {errors, _seen} =
      list
      |> Enum.with_index(1)
      |> Enum.reduce({[], MapSet.new()}, fn {entry, index}, {errors, seen} ->
        case entry_errors(entry) do
          [] ->
            name = entry |> get("name") |> String.trim()

            if MapSet.member?(seen, name),
              do: {["parameter #{index} (#{name}): declared twice" | errors], seen},
              else: {errors, MapSet.put(seen, name)}

          problems ->
            label = label(entry, index)
            {Enum.reverse(Enum.map(problems, &"#{label}: #{&1}")) ++ errors, seen}
        end
      end)

    Enum.reverse(errors)
  end

  def errors(_other), do: ["parameters must be a list"]

  defp label(%{} = entry, index) do
    case get(entry, "name") do
      name when is_binary(name) -> "parameter #{index} (#{String.trim(name)})"
      _none -> "parameter #{index}"
    end
  end

  defp label(_entry, index), do: "parameter #{index}"

  defp entry_errors(%{} = entry) do
    keys = Enum.map(Map.keys(entry), &to_string/1)
    name = get(entry, "name")
    type = type(entry)
    required = get(entry, "required")

    [
      if(not (is_binary(name) and CallInputs.name?(String.trim(name))),
        do: "a name needs a letter or _ first, then letters, digits and _ (at most 64)"
      ),
      if(keys -- @keys != [],
        do: "unknown key(s) #{Enum.join(Enum.sort(keys -- @keys), ", ")}"
      ),
      if(type not in @types, do: "the type is text, number, boolean or json"),
      kind_error(get(entry, "kind") || "input"),
      flag_error(required),
      description_error(get(entry, "description")),
      schema_error(entry, type),
      default_error(entry, required, type)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp entry_errors(_other), do: ["a parameter is an object with a name"]

  defp kind_error(kind) when kind in @kinds, do: nil

  defp kind_error(kind) when is_map_key(@renamed, kind),
    do: "kind #{kind} is now #{Map.fetch!(@renamed, kind)}"

  defp kind_error(_kind), do: "the kind is input or inner"

  defp flag_error(required) when is_nil(required) or is_boolean(required), do: nil
  defp flag_error(_required), do: "required is true or false"

  defp description_error(description) when is_nil(description) or is_binary(description),
    do: nil

  defp description_error(_description), do: "the description is text"

  # A `json` parameter's `schema`: a registry name, or a schema written in.
  defp schema_error(entry, type) do
    case get(entry, "schema") do
      nil ->
        nil

      _schema when type != "json" ->
        "only a json parameter has a schema"

      name when is_binary(name) ->
        if Closure.valid_reference?(name),
          do: nil,
          else: "the schema #{inspect(name)} is no schema name"

      schema when is_map(schema) ->
        cond do
          json_size(schema) > @max_schema_bytes ->
            "the schema holds more than #{@max_schema_bytes} bytes"

          match?({:error, _}, JsonSchema.check(schema)) ->
            {:error, reason} = JsonSchema.check(schema)
            "the schema is not valid: #{reason}"

          true ->
            nil
        end

      _other ->
        "the schema is a schema name or a JSON Schema object"
    end
  end

  defp default_error(entry, required, type) do
    cond do
      not has?(entry, "default") ->
        nil

      required == true ->
        "a required parameter has no default: a default makes it optional"

      type in @types and convert(get(entry, "default"), type) == :error ->
        "the default #{shown(get(entry, "default"))} is not a #{type}"

      json_size(get(entry, "default")) > Location.max_var_bytes() ->
        "the default holds more than #{Location.max_var_bytes()} bytes"

      true ->
        inline_default_error(entry, type)
    end
  end

  # A default against a schema written in that names no stored one; one
  # that does is checked with the tenant's schemas
  # (`Changes.ValidateDeclarations`).
  defp inline_default_error(entry, "json") do
    with schema when is_map(schema) <- get(entry, "schema"),
         [] <- JsonSchema.registry_references(schema),
         :ok <- JsonSchema.check(schema),
         {:ok, value} <- convert(get(entry, "default"), "json"),
         {:error, errors} <- JsonSchema.validate(schema, value) do
      "the default does not match the schema: #{JsonSchema.summary(errors, 3)}"
    else
      _fits_or_not_checked_here -> nil
    end
  end

  defp inline_default_error(_entry, _type), do: nil

  @doc """
  `value` (converted to the parameter's type) held to the schema of
  `parameter`, a `json` parameter's, as preparing resolved it
  (`Runner.Prepare.prepare_parameters/2`): `:ok` or `{:error, message}`
  that names where and why, never a value.
  """
  @spec schema_check(map(), term()) :: :ok | {:error, String.t()}
  def schema_check(parameter, value) do
    case schema_result(parameter, value) do
      {:mismatch, summary} -> {:error, "does not match its schema: #{summary}"}
      result -> result
    end
  end

  @doc """
  What `value` breaks of `parameter`'s schema, as preparing resolved it,
  summarised; nil when it matches, when the parameter has no schema, and
  when the schema could not be read or is not valid, which is no fault of
  the value (`schema_check/2` says those).
  """
  @spec schema_mismatch(map(), term()) :: String.t() | nil
  def schema_mismatch(parameter, value) do
    case schema_result(parameter, value) do
      {:mismatch, summary} -> summary
      _other -> nil
    end
  end

  defp schema_result(parameter, value) do
    case {get(parameter, "schema"), get(parameter, "schema_error")} do
      {nil, _} ->
        :ok

      {_schema, reason} when is_binary(reason) ->
        {:error, "its schema could not be read: #{reason}"}

      {schema, nil} when is_map(schema) ->
        if JsonSchema.unresolved_references(schema) != [] do
          {:error, "its schema was not read from the registry"}
        else
          case JsonSchema.run(schema, value) do
            :ok ->
              :ok

            {:error, errors} ->
              {:mismatch, JsonSchema.summary(errors, 3)}

            {:invalid_schema, reason} ->
              {:error, "its schema is not valid: #{reason}"}
          end
        end

      {name, nil} when is_binary(name) ->
        {:error, "its schema #{name} was not read from the registry"}
    end
  end

  @doc """
  Whether a value a caller passes is known when it is saved: any value
  but a text holding a `${…}` or `{{…}}` template, which is rendered
  only when the call runs.
  """
  @spec constant?(term()) :: boolean()
  def constant?(value) when is_binary(value), do: not String.contains?(value, ["${", "{{"])
  def constant?(_value), do: true

  @doc """
  A constant `value` a schedule stores for `parameter`, checked at save as
  a run holds it: turned into its text as the call stores it
  (`CallInputs.value_text/1`, which refuses an object or a list), the text
  converted to the parameter's type, and the result held to its schema
  (`constant_schema_check/3`). `:ok` for a value that is not constant
  (`constant?/1`), `{:error, why}` otherwise, `why` read after the
  parameter's name and never naming the value: an input may be a secret.
  """
  @spec constant_check(map(), term(), Closure.lookup()) :: :ok | {:error, String.t()}
  def constant_check(parameter, value, lookup) do
    type = type(parameter)

    with true <- constant?(value),
         {:text, {:ok, text}} <- {:text, CallInputs.value_text(value)},
         {:convert, {:ok, converted}} <- {:convert, convert(text, type)} do
      fits_schema(converted, resolve_schema(parameter, lookup))
    else
      false ->
        :ok

      {:text, :error} ->
        {:error, "must be text, true, false or a number: write an object or a list as JSON text"}

      {:convert, :error} ->
        {:error, type_mismatch(type)}
    end
  end

  @doc """
  Why a text does not convert to `type`, read after the value's name: what
  `constant_check/3` and a Call step's save say.
  """
  @spec type_mismatch(String.t()) :: String.t()
  def type_mismatch("boolean"), do: "is not a boolean: write true or false, without quotes"

  def type_mismatch("number"),
    do: "is not a number: write a number such as 3 or 1.5, without quotes"

  def type_mismatch("json"), do: "is not JSON"
  def type_mismatch(type), do: "is not a #{type}"

  @doc """
  A constant `value` a caller stores for `parameter` (a Call step's input)
  held to the parameter's schema at save, as binding holds it when the
  call runs (`schema_check/2`). `resolved` is the parameter's schema
  resolved (`resolve_schema/2`), or a lookup (`Closure.lookup()`) to
  resolve it with. `:ok` for a value that is not constant, that does not
  convert to the parameter's type (refused on its own), or a schema that
  does not resolve (logged; the callee's own save refuses that, and the
  call fails binding it); `{:error, message}` naming why, never the value.
  """
  @spec constant_schema_check(map(), term(), Closure.lookup() | resolved()) ::
          :ok | {:error, String.t()}
  def constant_schema_check(parameter, value, lookup) when is_function(lookup, 1) do
    if constant?(value),
      do: constant_schema_check(parameter, value, resolve_schema(parameter, lookup)),
      else: :ok
  end

  def constant_schema_check(parameter, value, resolved) do
    with true <- constant?(value),
         {:ok, converted} <- convert(value, type(parameter)) do
      fits_schema(converted, resolved)
    else
      _unknown -> :ok
    end
  end

  @typedoc "A parameter's schema resolved: none declared, resolved, or not resolved."
  @type resolved :: :none | {:ok, map()} | :error

  @doc """
  The schema of `parameter` (`schema_of/1`) with its registry names
  resolved by `lookup` (`Closure.resolve/2`): `:none` when it declares
  none, `:error` when it does not resolve, which is logged.
  """
  @spec resolve_schema(map(), Closure.lookup()) :: resolved()
  def resolve_schema(parameter, lookup) do
    case schema_of(parameter) do
      nil ->
        :none

      schema ->
        case Closure.resolve(schema, lookup) do
          {:ok, resolved} ->
            {:ok, resolved}

          # Named by the schema, not the parameter: a save resolves a
          # schema once for every parameter that shares it.
          {:error, reason} ->
            Logger.warning(
              "[Declarations] The parameter schema #{schema_label(parameter)} did not " <>
                "resolve, so a constant value for it is not checked at save: #{inspect(reason)}"
            )

            :error
        end
    end
  end

  defp schema_label(parameter) do
    case get(parameter, "schema") do
      name when is_binary(name) -> name
      _written -> "written in"
    end
  end

  defp fits_schema(converted, {:ok, schema}),
    do: schema_check(%{"schema" => schema}, converted)

  defp fits_schema(_converted, _none_or_error), do: :ok

  @doc """
  The schema a parameter's `schema` stands for before it is resolved: a
  stored name as `{"$ref": "registry:<name>"}`, a schema as written; nil
  for none.
  """
  @spec schema_of(map()) :: map() | nil
  def schema_of(parameter) do
    case get(parameter, "schema") do
      name when is_binary(name) -> %{"$ref" => Closure.ref(name)}
      schema when is_map(schema) -> schema
      _none -> nil
    end
  end

  @doc """
  The declaration as it is stored: string keys, names trimmed, `required`,
  `type`, `kind` and `description` explicit. Run on a valid list (`errors/1`).
  """
  @spec normalize(list() | nil) :: [parameter()]
  def normalize(nil), do: []

  def normalize(list) when is_list(list) do
    Enum.map(list, fn entry ->
      base = %{
        "name" => entry |> get("name") |> String.trim(),
        "required" => get(entry, "required") == true,
        "type" => type(entry),
        "kind" => get(entry, "kind") || "input",
        "description" => get(entry, "description") || ""
      }

      base =
        if has?(entry, "default"), do: Map.put(base, "default", get(entry, "default")), else: base

      if get(entry, "schema") != nil,
        do: Map.put(base, "schema", get(entry, "schema")),
        else: base
    end)
  end

  @doc """
  The places `pipeline` (a map holding `parameters`) declares a parameter
  (`Pipelines.Refs.Ref`, form `:declaration`, kind `:input` or `:inner` by
  the parameter's kind), in order: `path` leads to the entry.
  """
  @spec sites(map()) :: [Ref.t()]
  def sites(pipeline) when is_map(pipeline) do
    key = if Map.has_key?(pipeline, "parameters"), do: "parameters", else: :parameters

    case Map.get(pipeline, key) do
      list when is_list(list) ->
        for {entry, index} <- Enum.with_index(list),
            is_map(entry),
            name = trim(get(entry, "name")),
            is_binary(name),
            do: %Ref{
              kind: if(kind(entry) == "inner", do: :inner, else: :input),
              name: name,
              path: [key, index],
              form: :declaration,
              role: :declare
            }

      _none ->
        []
    end
  end

  @doc "The input parameter (`input_parameters/1`) named `name`, or nil."
  @spec input_parameter(list() | nil, String.t()) :: map() | nil
  def input_parameter(list, name),
    do: list |> input_parameters() |> Enum.find(&(names([&1]) == [name]))

  @doc "The declared names, in order."
  @spec names(list() | nil) :: [String.t()]
  def names(list) when is_list(list), do: Enum.map(list, &(get(&1, "name") |> trim()))
  def names(_none), do: []

  @doc "The required names, in order."
  @spec required(list() | nil) :: [String.t()]
  def required(list) when is_list(list),
    do: for(entry <- list, get(entry, "required") == true, do: entry |> get("name") |> trim())

  def required(_none), do: []

  @doc "A parameter's kind: `input` unless it says `inner`."
  @spec kind(map()) :: String.t()
  def kind(entry), do: get(entry, "kind") || "input"

  @doc "A parameter's value type: `text` unless it names one."
  @spec type(map()) :: String.t()
  def type(entry), do: get(entry, "type") || "text"

  @doc "The parameters a caller fills (kind `input`), in order."
  @spec input_parameters(list() | nil) :: [map()]
  def input_parameters(list) when is_list(list), do: Enum.filter(list, &(kind(&1) == "input"))
  def input_parameters(_none), do: []

  @doc "The parameters the pipelines inside a wrapper fill (kind `inner`), in order."
  @spec inner_parameters(list() | nil) :: [map()]
  def inner_parameters(list) when is_list(list),
    do: Enum.filter(list, &(kind(&1) == "inner"))

  def inner_parameters(_none), do: []

  @doc "`value` as `type`: `{:ok, converted}` or `:error` (`Plugin.ValueType.convert/2`)."
  @spec convert(term(), String.t()) :: {:ok, term()} | :error
  defdelegate convert(value, type), to: ValueType

  @doc """
  A call's `inputs` (name => value) bound to `parameters`, the callee's
  stored declaration: `{:ok, inputs}` with the defaults of its input
  parameters filled and every value converted, or `{:error, message}`
  naming the parameter and `callee` (its name). A pipeline that declares
  nothing takes the inputs as passed; an inner parameter is never
  passed: a call skips the callee's Continue, so it reads its default, or
  as missing without one.
  """
  @spec bind(list() | nil, map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def bind(parameters, inputs, _callee) when parameters in [nil, []], do: {:ok, inputs}

  def bind(parameters, inputs, callee) when is_list(parameters) and is_map(inputs) do
    calls = input_parameters(parameters)
    declared = names(calls)
    inner = names(inner_parameters(parameters))

    case Enum.find(Map.keys(inputs), &(&1 not in declared)) do
      nil ->
        calls
        |> Enum.reduce_while({:ok, %{}}, fn parameter, {:ok, acc} ->
          case bind_one(parameter, inputs, callee) do
            {:ok, name, value} -> {:cont, {:ok, Map.put(acc, name, value)}}
            :omitted -> {:cont, {:ok, acc}}
            {:error, message} -> {:halt, {:error, message}}
          end
        end)
        |> with_inner_defaults(parameters)

      name ->
        if name in inner,
          do:
            {:error,
             "#{name} is an inner parameter of #{callee}: the pipelines inside it fill it, " <>
               "not a caller"},
          else: {:error, "#{callee} takes no parameter #{name} #{declared_note(declared)}"}
    end
  end

  @doc """
  How a refusal of an undeclared name ends: the input parameters a
  pipeline declares, or that it declares none (only inner parameters).
  """
  @spec declared_note([String.t()]) :: String.t()
  def declared_note([]), do: "(it declares no input parameters, only inner parameters)"
  def declared_note(declared), do: "(declared: #{Enum.join(declared, ", ")})"

  # In a call nothing inside the callee writes its inner parameters:
  # those with a default read it, as `inner_input/2` gives it.
  defp with_inner_defaults({:ok, bound}, parameters),
    do: {:ok, Map.merge(inner_input(parameters, %{}) || %{}, bound)}

  defp with_inner_defaults(error, _parameters), do: error

  defp bind_one(parameter, inputs, callee) do
    name = parameter |> get("name") |> trim()
    type = type(parameter)

    case Map.fetch(inputs, name) do
      {:ok, value} ->
        converted(parameter, name, value, type, callee)

      :error ->
        cond do
          has?(parameter, "default") ->
            converted(parameter, name, get(parameter, "default"), type, callee)

          get(parameter, "required") == true ->
            {:error, "#{name} is required by #{callee}"}

          true ->
            :omitted
        end
    end
  end

  @doc """
  The values the pipelines inside a wrapper wrote (`written`, name =>
  value, the exchange's `outer` values) held to `parameters`, the
  wrapper's declaration, when the response came back from `endpoint`
  (its name): `:ok`, or `{:error, message}` for the first required
  inner parameter missing or a value that does not convert to its type.
  """
  @spec check_inner(list() | nil, map(), String.t(), String.t()) :: :ok | {:error, String.t()}
  def check_inner(parameters, written, wrapper, endpoint) do
    parameters
    |> inner_parameters()
    |> Enum.reduce_while(:ok, fn entry, :ok ->
      name = entry |> get("name") |> trim()
      type = type(entry)

      case Map.fetch(written, name) do
        {:ok, value} ->
          with {:ok, converted} <- convert(value, type),
               :ok <- schema_check(entry, converted) do
            {:cont, :ok}
          else
            :error ->
              {:halt, {:error, "#{name} must be a #{type} for #{wrapper}, from #{endpoint}"}}

            {:error, why} ->
              {:halt, {:error, "#{name} for #{wrapper}, from #{endpoint}: #{why}"}}
          end

        :error ->
          if get(entry, "required") == true and not has?(entry, "default"),
            do:
              {:halt,
               {:error,
                "#{name} is an inner parameter of #{wrapper} and #{endpoint} did not fill it"}},
            else: {:cont, :ok}
      end
    end)
  end

  @doc """
  What a wrapper reads as `input` (name => value): each of its inner
  parameters as the pipelines inside wrote it (`written`), converted to
  its type, or its default when none did; nil when it declares none. A
  value that does not convert is kept as written: `check_inner/4` is
  what refuses it.
  """
  @spec inner_input(list() | nil, map() | nil) :: map() | nil
  def inner_input(parameters, written) do
    case inner_parameters(parameters) do
      [] ->
        nil

      wrapper ->
        written = written || %{}

        Enum.reduce(wrapper, %{}, fn entry, acc ->
          name = entry |> get("name") |> trim()
          type = type(entry)

          case Map.fetch(written, name) do
            {:ok, value} ->
              case convert(value, type) do
                {:ok, converted} -> Map.put(acc, name, converted)
                :error -> Map.put(acc, name, value)
              end

            :error ->
              if has?(entry, "default"),
                do: Map.put(acc, name, default_value(entry, type)),
                else: acc
          end
        end)
    end
  end

  defp default_value(entry, type) do
    case convert(get(entry, "default"), type) do
      {:ok, converted} -> converted
      :error -> get(entry, "default")
    end
  end

  # The message names the parameter and the callee, never the value: an
  # input may be a request's body or a secret.
  defp converted(parameter, name, value, type, callee) do
    with {:ok, converted} <- convert(value, type),
         :ok <- schema_check(parameter, converted) do
      {:ok, name, converted}
    else
      :error -> {:error, "#{name} must be a #{type} for #{callee}"}
      {:error, why} -> {:error, "#{name} for #{callee}: #{why}"}
    end
  end

  defp shown(value) when is_binary(value) and byte_size(value) > 60,
    do: inspect(binary_part(value, 0, 60) <> "…")

  defp shown(value) when is_binary(value), do: inspect(value)

  defp shown(value) do
    case Jason.encode(value) do
      {:ok, json} when byte_size(json) > 60 -> binary_part(json, 0, 60) <> "…"
      {:ok, json} -> json
      {:error, _reason} -> inspect(value, limit: 5)
    end
  end

  # A default by its bytes, a text as it is, any other value as JSON (as a
  # variable is measured).
  defp json_size(value) when is_binary(value), do: byte_size(value)

  defp json_size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      {:error, _reason} -> 0
    end
  end

  # A stored entry has string keys, one built in code may have atoms.
  defp get(%{} = entry, key) do
    case Map.fetch(entry, key) do
      {:ok, value} -> value
      :error -> Map.get(entry, String.to_existing_atom(key))
    end
  end

  defp get(_entry, _key), do: nil

  defp has?(%{} = entry, key),
    do: Map.has_key?(entry, key) or Map.has_key?(entry, String.to_existing_atom(key))

  defp trim(name) when is_binary(name), do: String.trim(name)
  defp trim(other), do: other
end
