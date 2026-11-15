defmodule AlterneraProxy.YamlValues do
  @moduledoc """
  A limit on how many values a YAML text holds once its aliases are
  expanded, checked before the text is mapped to Elixir terms.

  The YAML parser shares an aliased node, but `YamlElixir`'s mapping to
  terms copies it, so a few hundred bytes of aliases of aliases (ten
  levels of ten aliases each are 10^10 values) would take the node's
  memory. The count runs on the parser's tokens, before any mapping: an
  anchored node's size is recorded when it ends, an alias adds the size of
  its anchor, and the count stops at 1,000,000 values.

    * `parse/1` is `YamlElixir.read_from_string/1` with the check first:
      every reader of YAML a user gives goes through it.
    * `problem/1` is the check alone.
    * `start/0` and `count/2` let a token fun that checks something else
      as well (`Pipelines.YamlSource.keys_problem/1`) count in the same
      pass; it catches `{:too_many_values, line}` and says
      `message/0`.
  """

  require Logger

  @max_values 1_000_000

  @typedoc "The count's state; see `start/0`."
  @type state :: map()

  @doc "The most values a text may hold with its aliases expanded."
  @spec max_values() :: pos_integer()
  def max_values, do: @max_values

  @doc "What a text past the limit is told, after its line."
  @spec message() :: String.t()
  def message, do: "holds more than #{@max_values} values once its aliases are expanded"

  @doc """
  `YamlElixir.read_from_string/1`, refusing a text past the limit with a
  `YamlElixir.ParsingError` that names the line, as the parser's own
  errors do, and has the type `:too_many_values`.
  """
  @spec parse(String.t()) :: {:ok, term()} | {:error, term()}
  def parse(text) when is_binary(text) do
    case problem(text) do
      nil ->
        YamlElixir.read_from_string(text)

      {line, message} ->
        {:error,
         %YamlElixir.ParsingError{
           line: line,
           column: 1,
           type: :too_many_values,
           message: "the text " <> message
         }}
    end
  end

  @doc """
  `{line, message}` when `text` holds more than the limit, `nil` when it
  does not or does not parse (the parse that follows says why). A
  failure of the check itself is logged and refuses the text.
  """
  @spec problem(String.t()) :: {pos_integer(), String.t()} | nil
  def problem(text) when is_binary(text) do
    parser =
      :yamerl_parser.string(String.to_charlist(text), token_fun: counter(start()))

    _state = :yamerl_parser.get_token_fun(parser).(:result)
    nil
  catch
    kind, reason -> caught(kind, reason)
  end

  @doc """
  What a check that counts inside its own token fun returns for something
  it caught: `{line, message}` past the limit, `nil` for a text that does
  not parse, and a refusal, logged, for anything else.
  """
  @spec caught(atom(), term()) :: {pos_integer(), String.t()} | nil
  def caught(:throw, {:too_many_values, line}), do: {line, message()}
  def caught(:throw, {:yamerl_exception, _errors}), do: nil

  def caught(kind, reason) do
    Logger.error("YamlValues: the value count failed: #{inspect({kind, reason})}")
    {1, "could not be checked for its size"}
  end

  defp counter(state) do
    fn
      :result -> state
      token -> {:ok, counter(count(token, state))}
    end
  end

  @doc """
  A new count: a frame per open collection (`{values so far, its
  anchor}`), the sizes of the anchors closed so far, the anchor waiting
  for its node, and the values counted.
  """
  @spec start() :: state()
  def start, do: %{frames: [{0, nil}], anchors: %{}, anchor: nil, total: 0}

  @doc "The count after a parser `token`; throws `{:too_many_values, line}` past the limit."
  @spec count(tuple(), state()) :: state()
  def count({:yamerl_anchor, _line, _col, name}, state), do: %{state | anchor: name}

  def count({:yamerl_collection_start, _line, _col, _tag, _style, _kind}, state),
    do: %{state | frames: [{0, state.anchor} | state.frames], anchor: nil}

  def count({:yamerl_collection_end, line, _col, _style, _kind}, state) do
    [{values, anchor} | frames] = state.frames
    anchors = if anchor, do: Map.put(state.anchors, anchor, values + 1), else: state.anchors
    add(%{state | frames: frames, anchors: anchors}, values + 1, line, 1)
  end

  def count({:yamerl_scalar, line, _col, _tag, _style, _substyle, _chars}, state) do
    anchors = if state.anchor, do: Map.put(state.anchors, state.anchor, 1), else: state.anchors
    add(%{state | anchors: anchors, anchor: nil}, 1, line, 1)
  end

  def count({:yamerl_alias, line, _col, name}, state) do
    size = Map.get(state.anchors, name, 1)
    add(state, size, line, size)
  end

  def count(_token, state), do: state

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
end
