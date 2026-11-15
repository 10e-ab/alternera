defmodule AlterneraProxy.Pipelines.YamlSource do
  @moduledoc """
  The text a stored schema (`Pipelines.Schema.source`) or API definition
  (`Pipelines.ApiDefinition.source`) is written in: YAML, kept as the user
  wrote it, comments and key order included. The map beside it (`body`,
  `document`) is read from it at every save and is what everything else
  uses.

    * `read/1` reads a text as YAML, or as JSON, which it turns into YAML
      with the keys in the order the JSON had them (`from_json/1`). JSON is
      YAML too, but kept as it was it would stay JSON in the editor.
    * `from_json/1` is that conversion alone: the editor's paste of JSON
      sends its text here, as a JavaScript object would reorder keys such
      as `"200"`.
    * `write/1` writes a map that comes without a text (an MCP call with a
      map, an import, a row older than the text) as YAML: the keys that
      give a schema or an OpenAPI document its shape first, in the order
      they are read in (`$schema`, `type`, `properties`, …; `openapi`,
      `info`, `paths`, …), the rest alphabetically; under a key whose
      children are names (`properties`, `paths`, `responses`, …) every
      name alphabetically.

  A text whose value is not a map, or holds a value JSON cannot hold (a
  YAML `.inf`, a binary), is refused: the map is JSON Schema or OpenAPI,
  which are JSON.
  """

  require Logger

  alias AlterneraProxy.OrderedMap

  # The keys of a schema or an OpenAPI object, in the order they are read.
  @head ~w(
    openapi jsonSchemaDialect $schema $id $anchor $dynamicAnchor info title version summary
    description operationId tags servers deprecated name in type format enum const default
    $ref allOf anyOf oneOf not if then else properties patternProperties
    additionalProperties items prefixItems required minimum maximum exclusiveMinimum
    exclusiveMaximum minLength maxLength pattern minItems maxItems uniqueItems paths
    webhooks parameters requestBody content schema examples example responses components
    security
  )

  # Keys whose children are names a user chose: written alphabetically,
  # each child's own keys ranked again.
  @named ~w(
    properties patternProperties $defs definitions dependentSchemas paths webhooks
    responses content headers schemas parameters requestBodies securitySchemes links
    callbacks examples variables mapping encoding
  )

  @doc """
  The text's value and its text as kept: YAML as written, JSON as YAML.
  `{:error, message}` when it is empty, does not read, is not a map or
  holds a value JSON cannot hold.
  """
  @spec read(String.t()) :: {:ok, map(), String.t()} | {:error, String.t()}
  def read(text) when is_binary(text) do
    cond do
      String.trim(text) == "" ->
        {:error, "is empty"}

      json?(text) ->
        # A line number would count lines of the YAML, not of the JSON given.
        with {:ok, yaml} <- from_json(text),
             {:error, message} <- read_yaml(yaml),
             do: {:error, String.replace(message, ~r/^line \d+: /, "")}

      true ->
        read_yaml(text)
    end
  end

  @doc """
  A JSON text as YAML, keys in the JSON's order; `{:error, message}` when it
  is not JSON. An array or a scalar converts too (a pasted fragment).
  """
  @spec from_json(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def from_json(text) when is_binary(text) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, value} ->
        emit(ordered(value))

      {:error, %Jason.DecodeError{} = error} ->
        {:error, "is not JSON: " <> Exception.message(error)}
    end
  end

  @doc "A map as YAML, with the keys ranked as the moduledoc says; no `---` marker."
  @spec write(map()) :: String.t()
  def write(map) when is_map(map) do
    case emit(rank(map, false)) do
      {:ok, yaml} ->
        yaml

      {:error, message} ->
        Logger.error("YamlSource: could not write a map as YAML: #{message}")
        raise "Failed to write YAML: #{message}"
    end
  end

  @doc "Whether a text is JSON rather than YAML: it starts with `{` or `[` and decodes."
  @spec json?(String.t()) :: boolean()
  def json?(text) do
    String.trim_leading(text) |> String.starts_with?(["{", "["]) and
      match?({:ok, _value}, Jason.decode(text))
  end

  defp read_yaml(text) do
    case keys_message(text) do
      nil -> construct(text)
      message -> {:error, message}
    end
  end

  defp construct(text) do
    case YamlElixir.read_from_string(text) do
      {:ok, %{} = value} ->
        value = stringify(value)

        case Jason.encode(value) do
          {:ok, _json} ->
            {:ok, value, text}

          {:error, error} ->
            {:error, "holds a value JSON cannot hold: " <> Exception.message(error)}
        end

      {:ok, _other} ->
        {:error, "must be a YAML map of keys"}

      {:error, %YamlElixir.ParsingError{} = error} ->
        {:error, "is not YAML: " <> yaml_message(error)}

      {:error, error} ->
        Logger.warning("YamlSource: the YAML parser failed: #{inspect(error)}")
        {:error, "is not YAML"}
    end
  end

  # The YAML parser keeps one value of a key written twice and drops the
  # other without a word, and a key that is a list or a map has no JSON
  # form: either would make the map differ from the text it is read from.
  # Its token stream shows both, so it is walked before the text is read
  # (`keys_problem/1`).
  defp keys_message(text) do
    case keys_problem(text) do
      {line, message} -> "line #{line}: #{message}"
      nil -> nil
    end
  end

  @max_values 1_000_000

  # The value count's state: a frame per open collection (`{values so
  # far, its anchor}`), the sizes of the anchors closed so far, the anchor
  # waiting for its node, and the values counted.
  defp count_token({:yamerl_anchor, _line, _col, name}, state), do: %{state | anchor: name}

  defp count_token({:yamerl_collection_start, _line, _col, _tag, _style, _kind}, state),
    do: %{state | frames: [{0, state.anchor} | state.frames], anchor: nil}

  defp count_token({:yamerl_collection_end, line, _col, _style, _kind}, state) do
    [{values, anchor} | frames] = state.frames
    anchors = if anchor, do: Map.put(state.anchors, anchor, values + 1), else: state.anchors
    add(%{state | frames: frames, anchors: anchors}, values + 1, line, 1)
  end

  defp count_token({:yamerl_scalar, line, _col, _tag, _style, _substyle, _chars}, state) do
    anchors = if state.anchor, do: Map.put(state.anchors, state.anchor, 1), else: state.anchors
    add(%{state | anchors: anchors, anchor: nil}, 1, line, 1)
  end

  defp count_token({:yamerl_alias, line, _col, name}, state),
    do: add(state, Map.get(state.anchors, name, 1), line, Map.get(state.anchors, name, 1))

  defp count_token(_token, state), do: state

  # Adds `size` to the open collection; `new` of them are values not
  # counted before (a closed collection's were counted as they came).
  defp add(state, size, line, new) do
    total = state.total + new
    if total > @max_values, do: throw({:too_many_values, line})

    frames =
      case state.frames do
        [{values, anchor} | rest] -> [{values + size, anchor} | rest]
        [] -> []
      end

    %{state | frames: frames, total: total}
  end

  @doc """
  A key written twice in one map, a key that is a list, a map or an
  alias, or more than #{@max_values} values once the aliases are
  expanded, as `{line, message}`; `nil` when there is none or the text
  does not parse (the reader says why). `read/1` refuses such a text; the
  editor marks it as it is typed.

  The parser shares an aliased node, but the mapping to Elixir terms
  copies it, so a few hundred bytes of aliases of aliases (ten levels of
  ten aliases each are 10^10 values) would take the node's memory. The
  count runs on the same tokens as the key checks, before any mapping: an
  anchored node's size is recorded when it ends, an alias adds the size
  of its anchor, and the count stops at the limit.
  """
  @spec keys_problem(String.t()) :: {pos_integer(), String.t()} | nil
  def keys_problem(text) do
    sizes = %{frames: [{0, nil}], anchors: %{}, anchor: nil, total: 0}

    parser =
      :yamerl_parser.string(String.to_charlist(text),
        token_fun: checker(key_checker([], nil), sizes)
      )

    case :yamerl_parser.get_token_fun(parser).(:result) do
      {:problem, problem} -> problem
      _state -> nil
    end
  catch
    {:too_many_values, line} ->
      {line, "holds more than #{@max_values} values once its aliases are expanded"}

    _kind, _reason ->
      nil
  end

  # Runs each token through the key checks and the value count.
  defp checker(keys, sizes) do
    fn
      :result ->
        keys.(:result)

      token ->
        {:ok, keys} = keys.(token)
        {:ok, checker(keys, count_token(token, sizes))}
    end
  end

  # A token fun with its state in the closure: `stack` holds a frame per
  # open collection, `{:map, keys, expecting_key?}` or `:seq`. Once a
  # problem is found, it is kept and the rest is skipped.
  defp key_checker(stack, problem) do
    fn
      :result -> if problem, do: {:problem, problem}, else: stack
      _token when problem != nil -> {:ok, key_checker(stack, problem)}
      token -> {:ok, next_checker(token, stack)}
    end
  end

  defp next_checker(
         {:yamerl_collection_start, line, _col, _tag, _style, _kind},
         [
           {:map, _keys, true} | _
         ] = stack
       ),
       do: key_checker(stack, {line, "a key must be text, not a list or a map"})

  defp next_checker({:yamerl_alias, line, _col, _name}, [{:map, _keys, true} | _] = stack),
    do: key_checker(stack, {line, "a key must be text, not an alias"})

  defp next_checker({:yamerl_collection_start, _line, _col, _tag, _style, :mapping}, stack),
    do: key_checker([{:map, MapSet.new(), false} | stack], nil)

  defp next_checker({:yamerl_collection_start, _line, _col, _tag, _style, :sequence}, stack),
    do: key_checker([:seq | stack], nil)

  defp next_checker({:yamerl_collection_end, _line, _col, _style, _kind}, [_frame | rest]),
    do: key_checker(rest, nil)

  defp next_checker({:yamerl_mapping_key, _line, _col}, [{:map, keys, false} | rest]),
    do: key_checker([{:map, keys, true} | rest], nil)

  # A key left empty (`? ` alone): what comes next is its value.
  defp next_checker({:yamerl_mapping_value, _line, _col}, [{:map, keys, true} | rest]),
    do: key_checker([{:map, keys, false} | rest], nil)

  defp next_checker(
         {:yamerl_scalar, line, _col, _tag, _style, _substyle, chars},
         [{:map, keys, true} | rest] = stack
       ) do
    key = List.to_string(chars)

    if MapSet.member?(keys, key) do
      key_checker(stack, {line, "the key #{inspect(key)} is written twice in one map"})
    else
      key_checker([{:map, MapSet.put(keys, key), false} | rest], nil)
    end
  end

  defp next_checker(_token, stack), do: key_checker(stack, nil)

  defp yaml_message(%{line: line, message: message}) when is_integer(line),
    do: "line #{line}: #{message}"

  defp yaml_message(%{message: message}), do: message

  # YAML keys may be numbers (`200:` under responses) or booleans; JSON's
  # are text. A list or a map as a key was refused before (`keys_problem/1`).
  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {key(k), stringify(v)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other

  defp key(key) when is_binary(key), do: key
  defp key(key), do: to_string(key)

  # An empty map stays a map: Ymlr writes it as `{}`, an empty OrderedMap
  # as nothing.
  defp ordered(%Jason.OrderedObject{values: []}), do: %{}

  defp ordered(%Jason.OrderedObject{values: pairs}),
    do: %OrderedMap{pairs: Enum.map(pairs, fn {k, v} -> {k, ordered(v)} end)}

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(other), do: other

  # `named?`: the map's keys are names a user chose, not keywords.
  defp rank(map, _named?) when map == %{}, do: map

  defp rank(map, named?) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> {k, rank(v, not named? and k in @named)} end)
      |> Enum.sort_by(fn {k, _v} -> position(k, named?) end)

    %OrderedMap{pairs: pairs}
  end

  defp rank(list, _named?) when is_list(list), do: Enum.map(list, &rank(&1, false))
  defp rank(other, _named?), do: other

  defp position(key, true), do: {1, key}

  defp position(key, false) do
    case Enum.find_index(@head, &(&1 == key)) do
      nil -> {1, key}
      index -> {0, index}
    end
  end

  defp emit(value) do
    case Ymlr.document(value) do
      {:ok, yaml} -> {:ok, String.replace_prefix(yaml, "---\n", "")}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end
end
