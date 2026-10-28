defmodule AlterneraProxyWeb.UserDocsShellLexerTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.UserDocs.ShellLexer

  defp tokens(source),
    do: Enum.map(ShellLexer.lex(source), fn {type, _, value} -> {type, value} end)

  defp typed(source, type), do: for({^type, value} <- tokens(source), do: value)

  test "every shell example in the guide lexes back to its own source" do
    blocks =
      for path <- Path.wildcard("docs/user/*.md"),
          [_, block] <- Regex.scan(~r/^```(?:bash|sh|shell)\n(.*?)^```/ms, File.read!(path)),
          do: block

    assert blocks != []

    for block <- blocks do
      assert block |> ShellLexer.lex() |> Makeup.Lexer.unlex() == block
    end
  end

  test "an assignment after export: keyword, variable, operator, value" do
    assert tokens("export http_proxy=http://localhost:8888") == [
             {:keyword, "export"},
             {:whitespace, " "},
             {:name_variable, "http_proxy"},
             {:operator, "="},
             {:text, "http://localhost:8888"}
           ]
  end

  test "the command word, options and an option's value" do
    source = "java -Dhttp.proxyPort=8888 --verbose -jar app.jar"

    assert typed(source, :name_builtin) == ["java"]
    assert typed(source, :name_attribute) == ["-Dhttp.proxyPort", "--verbose", "-jar"]
    assert typed(source, :text) == ["8888", "app.jar"]
  end

  test "a continued line stays inside its command" do
    source = "curl -x http://p:8888 \\\n  --cacert ca.pem https://example.com/"

    assert typed(source, :name_builtin) == ["curl"]
    assert typed(source, :punctuation) == ["\\"]
    assert typed(source, :name_attribute) == ["-x", "--cacert"]
  end

  test "an operator starts a new command" do
    assert typed("cat a.pem | openssl x509 && echo done", :name_builtin) ==
             ["cat", "openssl", "echo"]
  end

  test "strings, and variables inside double quotes" do
    source = ~s(curl -H "Authorization: Bearer $API_KEY" -u 'user:$not_a_var')

    assert typed(source, :string_double) == [~s("Authorization: Bearer ), ~s(")]
    assert typed(source, :name_variable) == ["$API_KEY"]
    assert typed(source, :string_single) == ["'user:$not_a_var'"]
  end

  test "a # starts a comment only at the start of a word" do
    assert typed("# note\nopen http://a/#frag # trailing", :comment_single) ==
             ["# note", "# trailing"]
  end

  test "input it does not understand is kept, not dropped" do
    for source <- [~s(echo "unterminated), "echo 'unterminated", "echo $", "a\\", "x=$(date)"] do
      assert source |> ShellLexer.lex() |> Makeup.Lexer.unlex() == source
    end
  end
end
