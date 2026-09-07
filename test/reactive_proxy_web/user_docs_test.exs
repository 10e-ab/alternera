defmodule ReactiveProxyWeb.UserDocsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.UserDocs
  alias ReactiveProxyWeb.UserDocs.{Builder, Page}

  @moduletag :tmp_dir

  defp build(tmp_dir, slug, markdown) do
    path = Path.join(tmp_dir, slug <> ".md")

    File.write!(path, """
    ---
    title: #{slug}
    section: Test
    order: 1
    summary: A test page.
    ---
    #{markdown}
    """)

    Builder.build_page(path)
  end

  describe "Builder.build_page/1" do
    test "reads the front matter and derives the slug from the file name", %{tmp_dir: dir} do
      page = build(dir, "sample", "Hello.")

      assert %Page{slug: "sample", title: "sample", section: "Test", order: 1} = page
      assert page.summary == "A test page."
      assert page.html =~ "<p>\nHello.</p>"
    end

    test "refuses a file without front matter", %{tmp_dir: dir} do
      path = Path.join(dir, "bare.md")
      File.write!(path, "# No front matter\n")

      assert_raise ArgumentError, ~r/missing front matter/, fn -> Builder.build_page(path) end
    end

    test "refuses front matter missing a required key", %{tmp_dir: dir} do
      path = Path.join(dir, "partial.md")
      File.write!(path, "---\ntitle: x\n---\nbody\n")

      assert_raise ArgumentError, ~r/needs `section`/, fn -> Builder.build_page(path) end
    end

    test "highlights elixir and json blocks with Makeup", %{tmp_dir: dir} do
      page =
        build(dir, "code", "```elixir\ndefmodule A do\nend\n```\n\n```json\n{\"a\": 1}\n```\n")

      assert page.html =~ ~s(<pre class="highlight"><code class="language-elixir">)
      assert page.html =~ ~s(<span class="kd">defmodule</span>)
      assert page.html =~ ~s(<pre class="highlight"><code class="language-json">)
    end

    test "leaves unknown languages as a plain, escaped code block", %{tmp_dir: dir} do
      page = build(dir, "shell", "```bash\ncurl -x http://p:8888 'http://a/<b>'\n```\n")

      assert page.html =~ ~s(<pre class="plain"><code class="bash">)
      assert page.html =~ "&lt;b&gt;"
      refute page.html =~ "<b>"
    end

    test "turns a mermaid block into a hook element carrying the escaped source",
         %{tmp_dir: dir} do
      page =
        build(
          dir,
          "diagram",
          "```mermaid\ngraph LR\n  A-->B\n```\n\n```mermaid\ngraph TD\n  C-->D\n```\n"
        )

      assert page.html =~
               ~s(<pre id="mermaid-diagram-1" class="mermaid" phx-hook="MermaidDiagram" phx-update="ignore">graph LR)

      assert page.html =~ ~s(id="mermaid-diagram-2")
      assert page.html =~ "A--&gt;B"
    end

    test "gives h2/h3 headings ids and collects them into the toc", %{tmp_dir: dir} do
      page = build(dir, "headings", "## First step\n\n### With `code`!\n\n## Second\n")

      assert page.html =~ ~s(<h2 id="first-step">)
      assert page.html =~ ~s(<h3 id="with-code">)

      assert page.toc == [
               {2, "first-step", "First step"},
               {3, "with-code", "With code!"},
               {2, "second", "Second"}
             ]
    end

    test "rewrites links to sibling markdown files into /docs routes", %{tmp_dir: dir} do
      page =
        build(dir, "links", "[a](other-page.md) [b](other-page.md#part) [c](https://x.test/y.md)")

      assert page.html =~ ~s(<a href="/docs/other-page">)
      assert page.html =~ ~s(<a href="/docs/other-page#part">)
      assert page.html =~ ~s(<a href="https://x.test/y.md">)
    end

    test "serves relative images from the app path and pairs -light with -dark",
         %{tmp_dir: dir} do
      page =
        build(dir, "shots", "![Toggle](images/toggle-light.png)\n\n![Plain](images/plain.png)\n")

      assert page.html =~ ~s(<span class="docs-shot">)

      assert page.html =~
               ~s(<img data-shot="light" src="/images/docs/toggle-light.png" alt="Toggle">)

      assert page.html =~
               ~s(<img data-shot="dark" src="/images/docs/toggle-dark.png" alt="Toggle">)

      assert page.html =~ ~s(<img src="/images/docs/plain.png" alt="Plain">)
      refute page.html =~ ~s(src="images/)
    end

    test "strips GitHub's theme suffixes and drops the dark-only twin", %{tmp_dir: dir} do
      page =
        build(
          dir,
          "gh",
          "![T](images/t-light.svg#gh-light-mode-only)\n![T](images/t-dark.svg#gh-dark-mode-only)\n"
        )

      assert page.html =~ ~s(<img data-shot="light" src="/images/docs/t-light.svg" alt="T">)
      assert page.html =~ ~s(<img data-shot="dark" src="/images/docs/t-dark.svg" alt="T">)
      assert length(Regex.scan(~r/<img /, page.html)) == 2
      refute page.html =~ "gh-"
    end

    test "heading ids follow GitHub's rules", %{tmp_dir: dir} do
      page =
        build(dir, "gh-ids", "## Request / Response\n\n## snake_case & Co.\n\n## Ünïcode ok\n")

      assert Enum.map(page.toc, &elem(&1, 1)) == [
               "request--response",
               "snake_case--co",
               "ünïcode-ok"
             ]
    end
  end

  describe "the compiled guide" do
    test "has at least one page and unique slugs" do
      slugs = Enum.map(UserDocs.all(), & &1.slug)
      assert slugs != []
      assert slugs == Enum.uniq(slugs)
    end

    test "sections/0 preserves reading order and first/0 is the first page" do
      [{_section, [first | _]} | _] = UserDocs.sections()
      assert UserDocs.first() == first

      assert Enum.flat_map(UserDocs.sections(), fn {_, pages} -> pages end) |> length() ==
               length(UserDocs.all())
    end

    test "fetch/1" do
      assert {:ok, %Page{slug: "getting-started"}} = UserDocs.fetch("getting-started")
      assert :error = UserDocs.fetch("no-such-page")
    end

    test "every internal link points at an existing page" do
      for page <- UserDocs.all(),
          [_, slug] <- Regex.scan(~r{href="/docs/([a-z0-9-]+)}, page.html) do
        assert {:ok, _} = UserDocs.fetch(slug), "#{page.slug} links to missing page #{slug}"
      end
    end

    test "stylesheet/0 covers both themes" do
      css = UserDocs.stylesheet()
      assert css =~ ~r/^\.highlight \{background-color/m
      assert css =~ "[data-theme=dark] .highlight {background-color"
      refute css =~ "[data-theme=dark] [data-theme=dark]"
    end
  end
end
