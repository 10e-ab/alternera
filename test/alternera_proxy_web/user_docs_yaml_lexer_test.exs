defmodule AlterneraProxyWeb.UserDocsYamlLexerTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.UserDocs.YamlLexer

  defp tokens(source),
    do: Enum.map(YamlLexer.lex(source), fn {type, _, value} -> {type, value} end)

  defp typed(source, type), do: for({^type, value} <- tokens(source), do: value)

  test "every YAML example in the guide lexes back to its own source" do
    blocks =
      for path <-
            Path.wildcard("docs/user/*.md") ++
              Path.wildcard("lib/alternera_proxy/plugins/*/docs/user.md"),
          [_, block] <- Regex.scan(~r/^ *```yaml\n(.*?)^ *```/ms, File.read!(path)),
          do: block

    assert blocks != []

    for block <- blocks do
      assert block |> YamlLexer.lex() |> Makeup.Lexer.unlex() == block
    end
  end

  test "a list item's keys, values and dash" do
    assert tokens("- plugin: fail\n  status: 404\n") == [
             {:punctuation, "-"},
             {:whitespace, " "},
             {:name_tag, "plugin"},
             {:punctuation, ":"},
             {:whitespace, " "},
             {:string, "fail"},
             {:whitespace, "\n"},
             {:whitespace, "  "},
             {:name_tag, "status"},
             {:punctuation, ":"},
             {:whitespace, " "},
             {:number_integer, "404"},
             {:whitespace, "\n"}
           ]
  end

  test "a template in a string is picked out" do
    assert typed("message: no route for ${path}", :name_variable) == ["${path}"]
    assert typed("message: no route for ${path}", :string) == ["no route for "]
  end

  test "a colon inside a value is not a key" do
    assert typed("url: https://api.example.com", :name_tag) == ["url"]
    assert typed("url: https://api.example.com", :string) == ["https://api.example.com"]
  end

  test "booleans, null, quoted strings and empty collections" do
    source = "a: true\nb: null\nc: \"1\"\nd: {}\n"

    assert typed(source, :keyword_constant) == ["true", "null"]
    assert typed(source, :string_double) == ["\"1\""]
    assert typed(source, :punctuation) -- [":", ":", ":", ":"] == ["{}"]
  end

  test "the lines of a block scalar are one string, and the next key is a key" do
    source = "- source: |-\n    local a: 1\n    return a\n  mode: stream\n"

    assert typed(source, :operator) == ["|-"]
    assert "    local a: 1\n    return a" in typed(source, :string)
    assert typed(source, :name_tag) == ["source", "mode"]
  end

  test "a comment" do
    assert typed("# the first step\n", :comment_single) == ["# the first step"]
  end
end
