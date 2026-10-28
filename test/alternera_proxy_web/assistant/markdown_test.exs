defmodule AlterneraProxyWeb.Assistant.MarkdownTest do
  @moduledoc """
  The agent's answers in the sidebar, rendered from markdown: the allowed
  tags render, raw HTML and attributes never do, and only `app:` links the
  checker accepts are live.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Assistant.Markdown

  @tenant Ecto.UUID.generate()

  defp html(text), do: text |> Markdown.to_html(@tenant) |> Phoenix.HTML.safe_to_string()

  test "emphasis, lists, inline code and line breaks render" do
    out = html("1. **Pipeline step:** uses `rewrite-1`\n2. second\nline two")

    assert out =~ "<ol><li><strong>Pipeline step:</strong> uses <code>rewrite-1</code></li>"
    assert out =~ "<li>second<br>line two</li></ol>"
  end

  test "code blocks, quotes, tables and headings render without attributes" do
    out =
      html("# Title\n\n> quoted\n\n```elixir\nIO.puts 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |")

    assert out =~ "<p><strong>Title</strong></p>"
    assert out =~ "<blockquote><p>quoted</p></blockquote>"
    assert out =~ "<pre><code>IO.puts 1</code></pre>"
    assert out =~ "<table><thead><tr><th>a</th><th>b</th></tr></thead>"
    refute out =~ "style="
    refute out =~ "class=\"elixir\""
  end

  test "an accepted app: link is a live in-app link" do
    out = html("Open [the monitor](app:/monitor?monitor_tab=http).")

    assert out =~ ~s(<a href="/monitor?monitor_tab=http" data-phx-link="redirect")
    assert out =~ ~s(data-assistant-link="")
    assert out =~ ">the monitor</a>"
  end

  test "a link to a user guide heading keeps its fragment" do
    out = html("See [the palette](app:/docs/getting-started#the-command-palette).")

    assert out =~
             ~s(<a href="/docs/getting-started#the-command-palette" data-phx-link="redirect")
  end

  test "a refused app: link or an external link stays the markdown the agent wrote" do
    out = html("Not [admin](app:/admin) or [a site](https://example.com) or https://bare.example")

    refute out =~ "<a "
    assert out =~ "[admin](app:/admin)"
    assert out =~ "[a site](https://example.com)"
    assert out =~ "https://bare.example"
  end

  test "a refused link's target is shown on one line and cut short" do
    long = "https://example.com/" <> String.duplicate("a", 300)
    out = html("[x](#{long})")

    refute out =~ String.duplicate("a", 200)
    assert out =~ "[x](https://example.com/aaa"
    assert out =~ "…)"
  end

  test "a link with an escape that is not UTF-8 renders as text instead of raising" do
    out = html("[x](app:/monitor?url=%E0%A4) and [y](app:/monitor?url=%zz)")

    assert out =~ "[x](app:/monitor?url=%E0%A4)"
    assert out =~ ~s(<a href="/monitor?url=%25zz")
  end

  test "raw HTML is shown as text, never as markup" do
    out = html("<script>alert(1)</script>\n\nand <b>bold</b> <img src=x onerror=alert(1)>")

    refute out =~ "<script"
    refute out =~ "<b>"
    refute out =~ "<img"
    assert out =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert out =~ "&lt;b&gt;bold&lt;/b&gt;"
  end

  test "an image is its markdown, so nothing is fetched" do
    out = html("![chart](https://tracker.example/pixel.png)")

    refute out =~ "<img"
    assert out =~ "![chart](https://tracker.example/pixel.png)"
  end

  test "a quote in a link target cannot break out of the attribute" do
    out = html(~s|[x](app:/monitor?monitor_tab=http" onmouseover="alert(1))|)

    refute out =~ ~s(onmouseover="alert)
  end

  # The parser starts a table only after a blank line; agents often write
  # one straight under a line of text.
  test "a table right under a line of text still renders as a table" do
    out = html("Request headers\n| Header | Value |\n|---|---|\n| accept | json |")

    assert out =~ "<p>Request headers</p>"
    assert out =~ "<table><thead><tr><th>Header</th><th>Value</th></tr></thead>"
    refute out =~ "| Header"
  end

  test "a table-looking line inside a code block is left as written" do
    text = "```\nshell output\n| a | b |\n|---|---|\n```"

    assert Markdown.table_breaks(text) == text
    refute html(text) =~ "<table>"
  end

  test "no text, no markup" do
    assert html(nil) == ""
    assert html("") == ""
  end
end
