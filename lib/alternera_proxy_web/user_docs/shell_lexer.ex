defmodule AlterneraProxyWeb.UserDocs.ShellLexer do
  @moduledoc """
  A small shell lexer for the user guide's ```` ```bash ```` examples, used by
  `AlterneraProxyWeb.UserDocs.Builder` through `Makeup.highlight_inner_html/2`.

  Makeup ships no shell lexer, and the guide's examples are command lines:
  `export`, `curl`, `java -D…`, `keytool`. This tells apart what those need,
  and nothing more:

    * comments (`# …` at the start of a word),
    * single- and double-quoted strings, with `$VAR` inside double quotes,
    * variables (`$NAME`, `${NAME}`, `$?` and the other specials),
    * the command word of each command, and shell keywords such as `export`,
    * options (`-x`, `--proxy-user`, `-Dhttp.proxyHost=…`),
    * assignments (`NAME=value`), numbers, and the operators `|`, `&&`,
      `;`, `>` and the trailing `\\` of a continued line.

  It is not a shell parser: heredocs, `$(…)` and arithmetic come out as plain
  text. It never fails and never drops a character, so concatenating the
  token values gives back the source (`Makeup.Lexer.unlex/1`). Colours come
  from the same Makeup styles as the JSON and Elixir blocks.
  """

  @keywords ~w(export if then else elif fi for while until do done case esac in
               function return local set unset source)

  @variable ~r/\A(?:\$\{[^}\n]*\}|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9@#?*!$-])/

  @doc "Tokenises `source` for Makeup. `opts` is accepted and ignored."
  @spec lex(String.t(), keyword()) :: [Makeup.Lexer.Types.token()]
  def lex(source, _opts \\ []) do
    source
    |> tokenize([], :command)
    |> Enum.reverse()
  end

  # `position` is :command where a word starts a command (a line start or
  # after an operator) and :argument everywhere else. A continued line (a
  # trailing backslash) keeps the command it continues.
  defp tokenize("", acc, _position), do: acc

  defp tokenize("\\\n" <> rest, acc, position),
    do: tokenize(rest, [token(:whitespace, "\n"), token(:punctuation, "\\") | acc], position)

  defp tokenize("\n" <> rest, acc, _position),
    do: tokenize(rest, [token(:whitespace, "\n") | acc], :command)

  defp tokenize(<<c, _::binary>> = source, acc, position) when c in [?\s, ?\t] do
    [spaces] = Regex.run(~r/\A[ \t]+/, source)
    tokenize(drop(source, spaces), [token(:whitespace, spaces) | acc], position)
  end

  defp tokenize("#" <> _ = source, acc, _position) do
    [comment] = Regex.run(~r/\A#[^\n]*/, source)
    tokenize(drop(source, comment), [token(:comment_single, comment) | acc], :argument)
  end

  defp tokenize("'" <> _ = source, acc, _position) do
    [string] = Regex.run(~r/\A'[^']*'?/, source)
    tokenize(drop(source, string), [token(:string_single, string) | acc], :argument)
  end

  defp tokenize("\"" <> _ = source, acc, _position) do
    [string] = Regex.run(~r/\A"(?:[^"\\]|\\.)*"?/s, source)
    tokenize(drop(source, string), double_quoted(string) ++ acc, :argument)
  end

  defp tokenize("$" <> _ = source, acc, _position) do
    case Regex.run(@variable, source) do
      [variable] ->
        tokenize(drop(source, variable), [token(:name_variable, variable) | acc], :argument)

      nil ->
        tokenize(drop(source, "$"), [token(:text, "$") | acc], :argument)
    end
  end

  defp tokenize(source, acc, position) do
    case Regex.run(~r/\A(?:&&|\|\||[|;&<>])/, source) do
      [operator] ->
        tokenize(drop(source, operator), [token(:operator, operator) | acc], :command)

      nil ->
        [word] = Regex.run(~r/\A(?:[^\s"'$|;&<>\\]|\\.)+|\A./s, source)
        {tokens, next} = word(word, position)
        tokenize(drop(source, word), Enum.reverse(tokens) ++ acc, next)
    end
  end

  defp word(word, position) do
    cond do
      Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=/, word) ->
        {split_at_equals(word, :name_variable), position}

      position == :command and word in @keywords ->
        {[token(:keyword, word)], :command}

      position == :command ->
        {[token(:name_builtin, word)], :argument}

      true ->
        {argument(word), :argument}
    end
  end

  # `-x`, `--proxy-user`, `-Dhttp.proxyPort=8888`; a lone `-` is stdin, not an
  # option.
  defp argument("-" <> _ = option) when option != "-" do
    if String.contains?(option, "="),
      do: split_at_equals(option, :name_attribute),
      else: [token(:name_attribute, option)]
  end

  defp argument(word) do
    if Regex.match?(~r/\A\d+\z/, word),
      do: [token(:number_integer, word)],
      else: [token(:text, word)]
  end

  defp split_at_equals(word, type) do
    [name, value] = String.split(word, "=", parts: 2)
    [token(type, name), token(:operator, "="), token(:text, value)]
  end

  # `"Bearer $API_KEY"`: the string, with each variable in it picked out.
  # Returned in reverse, like the accumulator it is prepended to.
  defp double_quoted(string) do
    ~r/\$\{[^}\n]*\}|\$[A-Za-z_][A-Za-z0-9_]*/
    |> Regex.split(string, include_captures: true, trim: true)
    |> Enum.map(fn part ->
      if String.starts_with?(part, "$") and Regex.match?(@variable, part),
        do: token(:name_variable, part),
        else: token(:string_double, part)
    end)
    |> Enum.reverse()
  end

  defp drop(source, prefix),
    do: binary_part(source, byte_size(prefix), byte_size(source) - byte_size(prefix))

  defp token(type, value), do: {type, %{}, value}
end
