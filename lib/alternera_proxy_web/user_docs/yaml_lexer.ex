defmodule AlterneraProxyWeb.UserDocs.YamlLexer do
  @moduledoc """
  A small YAML lexer for the user guide's ```` ```yaml ```` examples, used by
  `AlterneraProxyWeb.UserDocs.Builder` through `Makeup.highlight_inner_html/2`.

  Makeup ships no YAML lexer, and the guide's examples are pipelines as the
  Text layout shows them. This tells apart what those need, and nothing more:

    * comments and the dash of a list item,
    * a key and its colon,
    * strings, plain or quoted, with each `${…}` template in them picked out,
    * numbers, `true`, `false` and `null`,
    * a block scalar: its `|` or `>` and the lines under it, a script's Lua.

  It is not a YAML parser: flow collections come out as plain strings. It
  never fails and never drops a character, so concatenating the token values
  gives back the source (`Makeup.Lexer.unlex/1`). Colours come from the same
  Makeup styles as the JSON and Elixir blocks.
  """

  @key ~r/\A([A-Za-z_][\w.-]*|"[^"\n]*")(:)(?=\s|\z)/
  @template ~r/\$\{[^}\n]*\}/

  @doc "Tokenises `source` for Makeup. `opts` is accepted and ignored."
  @spec lex(String.t(), keyword()) :: [Makeup.Lexer.Types.token()]
  def lex(source, _opts \\ []) do
    source
    |> String.split("\n")
    |> walk([])
    |> Enum.reverse()
  end

  defp walk([line], acc), do: line |> line(acc) |> elem(0)

  defp walk([line | rest], acc) do
    case line(line, acc) do
      {acc, nil} ->
        walk(rest, [token(:whitespace, "\n") | acc])

      {acc, column} ->
        {scalar, rest} = Enum.split_while(rest, &under?(&1, column))
        block(scalar, rest, [token(:whitespace, "\n") | acc])
    end
  end

  # The trailing empty string of a final newline goes with the block's text.
  defp block(scalar, [], acc), do: [token(:string, Enum.join(scalar, "\n")) | acc]
  defp block([], rest, acc), do: walk(rest, acc)

  defp block(scalar, rest, acc) do
    walk(rest, [token(:whitespace, "\n"), token(:string, Enum.join(scalar, "\n")) | acc])
  end

  defp under?(line, column) do
    String.trim(line) == "" or byte_size(line) - byte_size(String.trim_leading(line)) > column
  end

  # `{acc, column}`: the column of the key of a block scalar this line opens,
  # `nil` when it opens none.
  defp line(line, acc) do
    [prefix] = Regex.run(~r/\A *(?:- +)*/, line)
    rest = drop(line, prefix)
    acc = prefix(prefix, acc)
    column = byte_size(prefix)

    cond do
      String.starts_with?(rest, "#") ->
        {[token(:comment_single, rest) | acc], nil}

      match = Regex.run(@key, rest) ->
        [whole, key, colon] = match

        value(
          drop(rest, whole),
          [token(:punctuation, colon), token(:name_tag, key) | acc],
          column
        )

      true ->
        value(rest, acc, column)
    end
  end

  defp prefix("", acc), do: acc

  defp prefix(prefix, acc) do
    ~r/-/
    |> Regex.split(prefix, include_captures: true, trim: true)
    |> Enum.reduce(acc, fn
      "-", acc -> [token(:punctuation, "-") | acc]
      spaces, acc -> [token(:whitespace, spaces) | acc]
    end)
  end

  defp value("", acc, _column), do: {acc, nil}

  defp value(<<c, _::binary>> = value, acc, column) when c == ?\s do
    [spaces] = Regex.run(~r/\A +/, value)
    value(drop(value, spaces), [token(:whitespace, spaces) | acc], column)
  end

  defp value(value, acc, column) do
    cond do
      Regex.match?(~r/\A[|>][+-]?\z/, value) ->
        {[token(:operator, value) | acc], column}

      Regex.match?(~r/\A-?\d+(?:\.\d+)?\z/, value) ->
        {[token(:number_integer, value) | acc], nil}

      value in ~w(true false null) ->
        {[token(:keyword_constant, value) | acc], nil}

      value in ~w({} []) ->
        {[token(:punctuation, value) | acc], nil}

      true ->
        {string(value, acc), nil}
    end
  end

  defp string(value, acc) do
    type = if String.starts_with?(value, "\""), do: :string_double, else: :string

    @template
    |> Regex.split(value, include_captures: true, trim: true)
    |> Enum.reduce(acc, fn part, acc ->
      if Regex.match?(@template, part),
        do: [token(:name_variable, part) | acc],
        else: [token(type, part) | acc]
    end)
  end

  defp drop(source, prefix),
    do: binary_part(source, byte_size(prefix), byte_size(source) - byte_size(prefix))

  defp token(type, value), do: {type, %{}, value}
end
