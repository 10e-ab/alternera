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
  alias AlterneraProxy.Plugins.Location

  @max 32
  @types ~w(text number boolean json)
  @kinds ~w(input inner)
  # Spec 059's kinds, refused with the name that replaced them (spec 063).
  @renamed %{"call" => "input", "wrapper" => "inner"}
  @keys ~w(name required type kind default description)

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
    type = get(entry, "type") || "text"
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
        nil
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
        "type" => get(entry, "type") || "text",
        "kind" => get(entry, "kind") || "input",
        "description" => get(entry, "description") || ""
      }

      if has?(entry, "default"), do: Map.put(base, "default", get(entry, "default")), else: base
    end)
  end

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

  @doc "The parameters a caller fills (kind `input`), in order."
  @spec input_parameters(list() | nil) :: [map()]
  def input_parameters(list) when is_list(list), do: Enum.filter(list, &(kind(&1) == "input"))
  def input_parameters(_none), do: []

  @doc "The parameters the pipelines inside a wrapper fill (kind `inner`), in order."
  @spec inner_parameters(list() | nil) :: [map()]
  def inner_parameters(list) when is_list(list),
    do: Enum.filter(list, &(kind(&1) == "inner"))

  def inner_parameters(_none), do: []

  @doc """
  `value` as `type`: `{:ok, converted}` or `:error`. text takes text as
  is and any other value as its JSON text; number takes a number or a
  text that reads as an integer or a decimal (`1.5e-3` too, not `.5` or
  `1.`); boolean takes `true`, `false` or their text; json takes any
  value and parses a text.
  """
  @spec convert(term(), String.t()) :: {:ok, term()} | :error
  def convert(value, "text") when is_binary(value), do: {:ok, value}

  def convert(value, "text") do
    case Jason.encode(value) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> :error
    end
  end

  def convert(value, "number") when is_number(value), do: {:ok, value}

  def convert(value, "number") when is_binary(value) do
    text = String.trim(value)

    case Integer.parse(text) do
      {integer, ""} ->
        {:ok, integer}

      _other ->
        case Float.parse(text) do
          {float, ""} -> {:ok, float}
          _other -> :error
        end
    end
  end

  def convert(value, "boolean") when is_boolean(value), do: {:ok, value}
  def convert("true", "boolean"), do: {:ok, true}
  def convert("false", "boolean"), do: {:ok, false}

  def convert(value, "json") when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> :error
    end
  end

  def convert(value, "json"), do: {:ok, value}
  def convert(_value, _type), do: :error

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
    type = get(parameter, "type") || "text"

    case Map.fetch(inputs, name) do
      {:ok, value} ->
        converted(name, value, type, callee)

      :error ->
        cond do
          has?(parameter, "default") -> converted(name, get(parameter, "default"), type, callee)
          get(parameter, "required") == true -> {:error, "#{name} is required by #{callee}"}
          true -> :omitted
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
      type = get(entry, "type") || "text"

      case Map.fetch(written, name) do
        {:ok, value} ->
          case convert(value, type) do
            {:ok, _converted} ->
              {:cont, :ok}

            :error ->
              {:halt,
               {:error,
                "#{name} must be a #{type} for #{wrapper}, got #{shown(value)} from #{endpoint}"}}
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
          type = get(entry, "type") || "text"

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

  defp converted(name, value, type, callee) do
    case convert(value, type) do
      {:ok, converted} -> {:ok, name, converted}
      :error -> {:error, "#{name} must be a #{type} for #{callee}, got #{shown(value)}"}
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
