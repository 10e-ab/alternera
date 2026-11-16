defmodule AlterneraProxy.YamlText do
  @moduledoc """
  What the Text layouts share (a pipeline's, `ExportImport.PipelineText`, and a
  test's, `Testing.TestText`): reading a YAML text that someone is typing,
  with each reason it cannot be read on its line, and finding the lines a
  later check's errors are about.

    * `read/2` reads the text as a map, or the reasons it cannot: an empty
      text, a text that is not a map, and YAML the parser gives up on. The
      parser names the line it gave up on, which for a bracket or a quote
      never closed is where the text ran out: the line it opened on is put
      in its place (`open_line/1`). A block scalar's lines (a script's Lua,
      a body) are skipped, as their brackets and quotes are not YAML's. The
      parser's own words name its tokens: they go to the log, and the
      reason shown says what to check, with the line when one is known.
      A top-level key written twice is refused on its second line: the
      parser would keep one of the two without a word.
    * `unknown_fields/4` refuses the top-level keys a document does not
      have, each on its line.
    * `write/2` writes a map with its keys in reading order
      (`OrderedMap`), without the document marker.
    * `key_line/2` and `line_of/2` find a line; `block_end/2` the last line
      of the block scalar under a key.

  A diagnostic is `%{line, severity, message}`, the shape the editor's
  `setDiagnosticsList` draws.
  """

  require Logger

  alias AlterneraProxy.OrderedMap
  alias AlterneraProxy.YamlValues

  # A key whose value is a block scalar (`|`, `|-`, `>`, …): the lines
  # under it are its text, not YAML.
  @block_scalar ~r/:\s*[|>][-+0-9]*\s*(#.*)?$/

  @type diagnostic :: %{line: pos_integer(), severity: String.t(), message: String.t()}

  @doc "Whether a line ends in a block scalar: a key's value that is the lines under it."
  @spec block_scalar?(String.t()) :: boolean()
  def block_scalar?(line), do: Regex.match?(@block_scalar, line)

  @doc """
  The text as a map, or why it cannot be read. `noun` names the document in
  the messages (`"pipeline"`, `"test"`), `example` the map it should be
  (`"name: …, before: […], …"`).
  """
  @spec read(String.t(), keyword()) :: {:ok, map()} | {:error, [diagnostic()]}
  def read(text, opts) when is_binary(text) do
    noun = Keyword.fetch!(opts, :noun)

    if String.trim(text) == "" do
      {:error, [error(1, "The #{noun} is empty.")]}
    else
      case YamlValues.parse(text) do
        {:ok, %{} = data} ->
          case twice(text) do
            [] -> {:ok, data}
            errors -> {:error, errors}
          end

        {:ok, _other} ->
          {:error,
           [
             error(
               1,
               "The #{noun} must be a map of fields (#{Keyword.fetch!(opts, :example)})."
             )
           ]}

        {:error, %YamlElixir.ParsingError{type: :too_many_values} = error} ->
          Logger.warning("YamlText: the #{noun} refused: line #{error.line}: #{error.message}")
          {:error, [error(error.line, "The #{noun} " <> YamlValues.message() <> ".")]}

        {:error, %YamlElixir.ParsingError{} = error} ->
          Logger.warning(
            "YamlText: the #{noun} does not read as YAML: line #{inspect(error.line)}: " <>
              error.message
          )

          # Without a line, the parser ran out of text: what is still open
          # at its end is the place.
          lines = String.split(text, "\n")
          line = yaml_error_line(text, max(error.line || length(lines), 1))

          {:error, [error(line, yaml_message(error.line || open_line(lines), line))]}
      end
    end
  end

  # A top-level key written twice: the parser keeps one of the two without
  # a word, so a list added under a key the text already has (`before: []`
  # and a second `before:` below) would be lost. A top-level key starts its
  # line; a block scalar's lines are indented under their key.
  @top_key ~r/\A([A-Za-z_][A-Za-z0-9_-]*)\s*:(\s|\z)/

  defp twice(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, number} ->
      case Regex.run(@top_key, line, capture: :all_but_first) do
        [key | _space] -> [{key, number}]
        nil -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.filter(fn {_key, lines} -> length(lines) > 1 end)
    |> Enum.sort_by(fn {_key, [first | _]} -> first end)
    |> Enum.map(fn {key, [first, second | _]} ->
      error(
        second,
        "#{key} is written twice (lines #{first} and #{second}); write it once, " <>
          "with everything it holds."
      )
    end)
  end

  @doc """
  `:ok`, or an error for each top-level key of `data` not in `known`, on
  its line.
  """
  @spec unknown_fields(map(), String.t(), [String.t()], String.t()) ::
          :ok | {:error, [diagnostic()]}
  def unknown_fields(data, text, known, noun) do
    case Enum.reject(Map.keys(data), &(&1 in known)) do
      [] ->
        :ok

      unknown ->
        {:error,
         Enum.map(unknown, fn key ->
           error(
             key_line(text, to_string(key)) || 1,
             "Unknown field #{inspect(key)}. A #{noun} has #{Enum.join(known, ", ")}."
           )
         end)}
    end
  end

  # `known`: a line the parser named, or one a bracket or quote opened on;
  # else `line` is only where the text ended.
  defp yaml_message(nil, _line),
    do: "YAML could not be read: check brackets, quotes and indentation."

  defp yaml_message(_known, line),
    do: "YAML could not be read on line #{line}: check brackets, quotes and indentation."

  @doc "`map` as YAML, its keys ranked by `rank` (`OrderedMap`), no `---` marker."
  @spec write(map(), OrderedMap.rank()) :: String.t()
  def write(map, rank) when is_map(map) do
    case map |> OrderedMap.order(rank) |> Ymlr.document() do
      {:ok, yaml} ->
        String.replace_prefix(yaml, "---\n", "")

      {:error, reason} ->
        Logger.error("YamlText: could not write YAML: #{inspect(reason)}")
        raise "Failed to generate YAML: #{inspect(reason)}"
    end
  end

  @doc "An error diagnostic."
  @spec error(pos_integer(), String.t()) :: diagnostic()
  def error(line, message), do: %{line: line, severity: "error", message: message}

  @doc "The line (1-based) of the top-level key `key`, or nil."
  @spec key_line(String.t(), String.t()) :: pos_integer() | nil
  def key_line(text, key) do
    line_of(text, fn line ->
      case String.split(line, ":", parts: 2) do
        [name, _rest] -> String.trim_trailing(name) == key
        _no_colon -> false
      end
    end)
  end

  @doc "The first line (1-based) of `text` that `match?` takes, untouched, or nil."
  @spec line_of(String.t(), (String.t() -> boolean())) :: pos_integer() | nil
  def line_of(text, match?) do
    text
    |> String.split("\n")
    |> Enum.find_index(match?)
    |> case do
      nil -> nil
      index -> index + 1
    end
  end

  @doc "The last line of the block scalar under the key on line `key` of `lines`."
  @spec block_end([String.t()], pos_integer()) :: pos_integer()
  def block_end(lines, key) do
    key_indent = indent(Enum.at(lines, key - 1))

    lines
    |> Enum.with_index(1)
    |> Enum.drop(key)
    |> Enum.take_while(fn {line, _number} ->
      String.trim(line) == "" or indent(line) > key_indent
    end)
    |> Enum.reject(fn {line, _number} -> String.trim(line) == "" end)
    |> List.last()
    |> case do
      nil -> key
      {_line, number} -> number
    end
  end

  @doc "A line's indentation, in characters."
  @spec indent(String.t()) :: non_neg_integer()
  def indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))

  # The line a YAML error is about. The parser names the line it gave up
  # on, which for a `[` or `{` never closed, or a quote never closed, is
  # where the text ran out of lines to close it in: the line it opened on
  # is meant (`open_line/1`).
  defp yaml_error_line(text, reported) do
    text
    |> String.split("\n")
    |> Enum.take(reported)
    |> open_line()
    |> Kernel.||(reported)
  end

  # The line (1-based) of the outermost flow collection or quoted scalar
  # still open at the end of `lines`, or nil. A block scalar's lines (a
  # script's Lua) are skipped: its brackets and quotes are not YAML's.
  # A bracket or quote opens one only where a value starts (after a key's
  # colon, a dash, a comma or another bracket); elsewhere it is part of a
  # plain scalar.
  defp open_line(lines) do
    initial = %{depth: 0, quote: nil, opened: nil, block: nil}

    lines
    |> Enum.with_index(1)
    |> Enum.reduce(initial, &scan_line/2)
    |> case do
      %{depth: 0, quote: nil} -> nil
      %{opened: opened} -> opened
    end
  end

  defp scan_line({line, number}, state) do
    indent = indent(line)

    if state.block != nil and (String.trim(line) == "" or indent > state.block) do
      state
    else
      state = scan_chars(line, number, %{state | block: nil})

      if state.depth == 0 and state.quote == nil and block_scalar?(line),
        do: %{state | block: indent},
        else: state
    end
  end

  # `prev` is the last character before this one that is not a space,
  # `space?` whether a space (or the line's start) came right before it.
  defp scan_chars(line, number, state), do: scan_chars(line, number, nil, true, state)

  defp scan_chars(<<>>, _number, _prev, _space?, state), do: state

  # In a quoted scalar: an escape (`\\"` in double quotes, `''` in single)
  # does not close it.
  defp scan_chars(<<?\\, _escaped, rest::binary>>, number, prev, _space?, %{quote: ?"} = state),
    do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<?', ?', rest::binary>>, number, prev, _space?, %{quote: ?'} = state),
    do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<q, rest::binary>>, number, _prev, _space?, %{quote: q} = state),
    do: scan_chars(rest, number, q, false, close(%{state | quote: nil}))

  defp scan_chars(<<_c, rest::binary>>, number, prev, _space?, %{quote: q} = state)
       when q != nil,
       do: scan_chars(rest, number, prev, false, state)

  defp scan_chars(<<c, rest::binary>>, number, prev, _space?, state) when c in [?\s, ?\t],
    do: scan_chars(rest, number, prev, true, state)

  # A comment: the rest of the line is not YAML.
  defp scan_chars(<<?#, _rest::binary>>, _number, _prev, true, state), do: state

  defp scan_chars(<<c, rest::binary>>, number, prev, _space?, state),
    do:
      scan_chars(
        rest,
        number,
        c,
        false,
        token(c, prev in [nil, ?:, ?-, ?,, ?[, ?{], number, state)
      )

  # What a character outside a quoted scalar opens or closes; `start?`
  # whether a value may start at it.
  defp token(c, true, number, state) when c in [?", ?'], do: open(%{state | quote: c}, number)

  defp token(c, start?, number, state) when c in [?[, ?{] and (start? or state.depth > 0),
    do: open(%{state | depth: state.depth + 1}, number)

  defp token(c, _start?, _number, %{depth: depth} = state) when c in [?], ?}] and depth > 0,
    do: close(%{state | depth: depth - 1})

  defp token(_c, _start?, _number, state), do: state

  # The outermost open thing's line is kept; once nothing is open it goes.
  defp open(%{opened: nil} = state, number), do: %{state | opened: number}
  defp open(state, _number), do: state

  defp close(%{depth: 0, quote: nil} = state), do: %{state | opened: nil}
  defp close(state), do: state
end
