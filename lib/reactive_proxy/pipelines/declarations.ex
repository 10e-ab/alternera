defmodule ReactiveProxy.Pipelines.Declarations do
  @moduledoc """
  The parameters a pipeline declares for its callers (spec 059 FR-001,
  FR-007, FR-010), stored on the pipeline's `parameters` attribute, in
  order:

      [%{"name" => "name", "required" => true, "type" => "text",
         "description" => "the name to greet"},
       %{"name" => "lang", "required" => false, "type" => "text",
         "default" => "en", "description" => "sv, de or en"}]

  A name follows the input name rule (`Pipelines.CallInputs.name?/1`);
  `type` is `text` (the default), `number`, `boolean` or `json`; a
  `default` only on an optional parameter; it must convert to the type
  and hold at most what a variable may (`Location.max_var_bytes/0`). At
  most 32 parameters, as a Call passes at most 32 inputs.

  An empty list declares nothing: the pipeline takes any input, as in
  spec 056 S4. A declaring pipeline is bound with `bind/3` before any of
  its steps runs: an omitted optional parameter gets its default, each
  value is converted to its type (`convert/2`), and a missing required
  one, a value that does not convert or a name not declared is an error
  the runner turns into `input_error`. Only an omitted input is missing:
  an empty text is a value and replaces the default.

  `errors/1` is the save's check of the declaration
  (`Changes.ValidateDeclarations`); `normalize/1` the form it is stored
  in.

  A wrapper's expected values (`expects`, spec 059 part 2) have the same
  shape without a default (`expects_errors/1`). `check_provided/4` holds
  what the pipelines inside it provided to them when the response comes
  back through its Continue.
  """

  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Plugins.Location

  @max 32
  @types ~w(text number boolean json)
  @keys ~w(name required type default description)

  @typedoc "A stored parameter (string keys), as `normalize/1` leaves it."
  @type parameter :: %{required(String.t()) => term()}

  @doc "The types a parameter may have."
  @spec types() :: [String.t()]
  def types, do: @types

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

  @doc """
  What is wrong with a stored list of expected values, as `errors/1`
  says it ("expected value <n> (<name>): …"); an expected value takes no
  default: a missing optional one reads as missing.
  """
  @spec expects_errors(term()) :: [String.t()]
  def expects_errors(nil), do: []

  def expects_errors(list) when is_list(list) and length(list) > @max,
    do: ["a pipeline expects at most #{@max} values"]

  def expects_errors(list) when is_list(list) do
    defaults =
      for {entry, index} <- Enum.with_index(list, 1), is_map(entry), has?(entry, "default") do
        "#{label(entry, index)}: an expected value takes no default; a missing optional one " <>
          "reads as missing"
      end

    (errors(list) ++ defaults)
    |> Enum.map(&String.replace(&1, ~r/\Aparameter /, "expected value "))
  end

  def expects_errors(_other), do: ["expects must be a list"]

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
      if(not is_nil(required) and not is_boolean(required),
        do: "required is true or false"
      ),
      if(not is_nil(get(entry, "description")) and not is_binary(get(entry, "description")),
        do: "the description is text"
      ),
      default_error(entry, required, type)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp entry_errors(_other), do: ["a parameter is an object with a name"]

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
  `type` and `description` explicit. Run on a valid list (`errors/1`).
  """
  @spec normalize(list() | nil) :: [parameter()]
  def normalize(nil), do: []

  def normalize(list) when is_list(list) do
    Enum.map(list, fn entry ->
      base = %{
        "name" => entry |> get("name") |> String.trim(),
        "required" => get(entry, "required") == true,
        "type" => get(entry, "type") || "text",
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
  stored declaration: `{:ok, inputs}` with the defaults filled and every
  value converted, or `{:error, message}` naming the parameter and
  `callee` (its name). A pipeline that declares nothing takes the inputs
  as passed.
  """
  @spec bind(list() | nil, map(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def bind(parameters, inputs, _callee) when parameters in [nil, []], do: {:ok, inputs}

  def bind(parameters, inputs, callee) when is_list(parameters) and is_map(inputs) do
    declared = names(parameters)

    case Enum.find(Map.keys(inputs), &(&1 not in declared)) do
      nil ->
        Enum.reduce_while(parameters, {:ok, %{}}, fn parameter, {:ok, acc} ->
          case bind_one(parameter, inputs, callee) do
            {:ok, name, value} -> {:cont, {:ok, Map.put(acc, name, value)}}
            :omitted -> {:cont, {:ok, acc}}
            {:error, message} -> {:halt, {:error, message}}
          end
        end)

      name ->
        {:error, "#{callee} takes no parameter #{name} (declared: #{Enum.join(declared, ", ")})"}
    end
  end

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
  The values `provided` (name => value, what the pipelines inside wrote)
  held to `expects`, the wrapper's declaration, when the response came
  back from `endpoint` (its name): `{:ok, provided}` with each expected
  value converted to its type, or `{:error, message}` for the first
  required one missing or a value that does not convert. Names the
  wrapper does not expect are kept as they are.
  """
  @spec check_provided(list() | nil, map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, String.t()}
  def check_provided(expects, provided, _wrapper, _endpoint) when expects in [nil, []],
    do: {:ok, provided}

  def check_provided(expects, provided, wrapper, endpoint) do
    Enum.reduce_while(expects, {:ok, provided}, fn entry, {:ok, acc} ->
      name = entry |> get("name") |> trim()
      type = get(entry, "type") || "text"

      case Map.fetch(acc, name) do
        {:ok, value} ->
          case convert(value, type) do
            {:ok, converted} ->
              {:cont, {:ok, Map.put(acc, name, converted)}}

            :error ->
              {:halt,
               {:error,
                "#{name} must be a #{type} for #{wrapper}, got #{shown(value)} from #{endpoint}"}}
          end

        :error ->
          if get(entry, "required") == true,
            do:
              {:halt,
               {:error, "#{name} is expected by #{wrapper} and #{endpoint} did not provide it"}},
            else: {:cont, {:ok, acc}}
      end
    end)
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
