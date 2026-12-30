defmodule AlterneraWeb.MarkdownTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.Markdown

  defp prose(text), do: text |> Markdown.prose() |> Phoenix.HTML.safe_to_string()

  test "a mermaid block is drawn by the guide's hook; another type stays code" do
    html = prose("```mermaid\nflowchart LR\n  A[\"x<br/>y\"] <--> B\n```")
    doc = LazyHTML.from_fragment(html)

    assert [pre] = doc |> LazyHTML.query("pre.mermaid[phx-hook=MermaidDiagram]") |> Enum.to_list()
    assert LazyHTML.attribute(pre, "phx-update") == ["ignore"]
    assert [id] = LazyHTML.attribute(pre, "id")
    assert String.starts_with?(id, "mermaid-")
    # The source is the element's text, escaped: no markup gets in.
    assert LazyHTML.text(pre) =~ "x<br/>y"
    assert doc |> LazyHTML.query("pre br") |> Enum.empty?()
    # The same text keeps its id, so a re-render leaves the diagram drawn.
    assert html == prose("```mermaid\nflowchart LR\n  A[\"x<br/>y\"] <--> B\n```")

    assert prose("```mermaid\npie\n  \"a\" : 1\n```") =~ "<pre><code>pie"

    # Only prose draws: the assistant's answers keep it as code.
    refute Markdown.to_html("```mermaid\nflowchart LR\n```", [])
           |> Phoenix.HTML.safe_to_string() =~ "MermaidDiagram"
  end

  test "a diagram that would draw markup or fetch a picture stays code" do
    for node <- [
          ~S(A["<img src='https://x.example/p.gif'>"] --> B),
          ~S(A["<a href='https://x.example'>Approve</a>"] --> B),
          ~S(A@{ img: "https://x.example/p.png" } --> B),
          ~S(%%{init: {"themeCSS": "x"}}%%)
        ] do
      html = prose("```mermaid\nflowchart LR\n  #{node}\n```")
      refute html =~ "MermaidDiagram", node
      assert html =~ "<pre><code>flowchart LR"
    end
  end

  test "nothing written is nothing shown" do
    assert prose(nil) == ""
    assert prose("") == ""
  end

  test "paragraphs, emphasis, lists, code, quotes and tables are kept" do
    html =
      prose("""
      One **bold** and *italic* and `code`, and ~~gone~~.
      Next line.

      - a
      - b

      1. first

      > quoted

      ```elixir
      x = 1
      ```

      | Case | Answer |
      |---|---|
      | one | 400 |
      """)

    assert html =~ "<p>One <strong>bold</strong> and <em>italic</em> and <code>code</code>"
    assert html =~ "<del>gone</del>"
    assert html =~ "<br>Next line."
    assert html =~ "<ul><li>a</li><li>b</li></ul>"
    assert html =~ "<ol><li>first</li></ol>"
    assert html =~ "<blockquote><p>quoted</p></blockquote>"
    assert html =~ "<pre><code>x = 1</code></pre>"
    assert html =~ "<table><thead><tr><th>Case</th><th>Answer</th></tr></thead>"
    assert html =~ "<td>400</td>"
  end

  test "no attribute survives but a live link's" do
    html = prose("| a |\n|:--|\n| b |\n\n```lua\nx\n```")
    refute html =~ "style="
    refute html =~ "class="
  end

  test "headings sit under the card's h3: # and ## as h4, ### and below as h5" do
    assert prose("# One\n## Two\n### Three\n#### Four") ==
             "<h4>One</h4><h4>Two</h4><h5>Three</h5><h5>Four</h5>"
  end

  test "the assistant's headings stay bold paragraphs" do
    html = "## Two" |> Markdown.to_html(headings: :bold) |> Phoenix.HTML.safe_to_string()
    assert html == "<p><strong>Two</strong></p>"
  end

  test "raw HTML is shown as the text it is" do
    assert prose("a <b onclick=\"x()\">b</b> c") =~
             "a &lt;b onclick=&quot;x()&quot;&gt;b&lt;/b&gt; c"

    html = prose("<script>alert(1)</script>\n\n<div style=\"x\">hi</div>")
    refute html =~ "<script"
    refute html =~ "<div"
    assert html =~ "&lt;script&gt;"
  end

  test "a web link opens in a new tab without the opener" do
    assert prose("[the page](https://example.com/a?b=1)") ==
             ~s(<p><a href="https://example.com/a?b=1" target="_blank" rel="noopener noreferrer">the page</a></p>)
  end

  test "a path in the app is navigated by LiveView" do
    assert prose("[Shofia](/systems/shofia)") ==
             ~s(<p><a href="/systems/shofia" data-phx-link="redirect" data-phx-link-state="push">Shofia</a></p>)
  end

  test "any other target is shown as the Markdown that was written" do
    for target <- [
          "javascript:alert(1)",
          "data:text/html,x",
          "//evil.example/x",
          "/\\\\evil.example",
          "mailto:a@example.com",
          "relative/path",
          "http:/missing-host"
        ] do
      html = prose("[click](#{target})")
      refute html =~ "<a", "#{target} must not be a link"
      assert html =~ "[click]("
    end
  end

  test "a quote in a target cannot leave the attribute" do
    html = prose(~s{[x](https://example.com/"onmouseover="alert(1))})
    refute html =~ ~s{" onmouseover}
    assert html =~ "&quot;"
  end

  test "an image is shown as its Markdown, so nothing is fetched" do
    html = prose("![a cat](https://example.com/cat.png)")
    refute html =~ "<img"
    assert html =~ "![a cat](https://example.com/cat.png)"
  end

  test "a pasted mail's signature delimiter is text, not a heading's underline" do
    html = prose("Thanks,\nAnna\n-- \nAnna Berg, Shop AB")
    refute html =~ "<h"
    assert html =~ "Anna<br>--<br>Anna Berg, Shop AB"

    # In a code fence it is left as written; a longer rule still is one.
    assert prose("```\n--\n```") =~ "<code>--"
    assert prose("Title\n---") =~ "<h4>Title</h4>"
  end

  test "a table straight after a line of text is still a table" do
    assert prose("The cases:\n| a | b |\n|---|---|\n| 1 | 2 |") =~ "<table>"
  end

  test "a line as plain text, for a title" do
    assert Markdown.plain_line("## Orders into the **ERP**") == "Orders into the ERP"

    assert Markdown.plain_line("- [the wiki](https://wiki.example) and `code`") ==
             "the wiki and code"

    assert Markdown.plain_line("> Hi, could you help?") == "Hi, could you help?"
    assert Markdown.plain_line("Plain words, 3 * 4 = 12") == "Plain words, 3 * 4 = 12"
    assert Markdown.plain_line("---") == "---"
  end

  test "a target with white space or a control character is refused" do
    # A browser drops the tab: /<TAB>/evil.com would be //evil.com.
    assert Markdown.prose_link("/\t/evil.com") == :error
    assert Markdown.prose_link("/\n/evil.com") == :error
    assert Markdown.prose_link("https://a\tb.example") == :error
    assert Markdown.prose_link("/systems/\u0000x") == :error
    assert {:ok, _} = Markdown.prose_link("/systems/sap")
  end

  test "the prose link rule on its own" do
    assert {:ok, _} = Markdown.prose_link("HTTPS://example.com")
    assert {:ok, _} = Markdown.prose_link("/work?tab=tasks")
    assert :error = Markdown.prose_link("https:///nohost")
    assert :error = Markdown.prose_link("vbscript:x")
    # A browser reads `/\host` as `//host`, another site.
    assert :error = Markdown.prose_link("/\\evil.example")
  end
end
