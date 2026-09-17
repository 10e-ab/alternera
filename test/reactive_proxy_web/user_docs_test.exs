defmodule ReactiveProxyWeb.UserDocsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.UserDocs
  alias ReactiveProxyWeb.UserDocs.{Builder, Page}

  @moduletag :tmp_dir

  # Builds a page from `markdown` in `tmp_dir` with valid front matter;
  # `front` overrides or adds keys (a nil value drops the key).
  defp build(tmp_dir, slug, markdown, front \\ []) do
    path = Path.join(tmp_dir, slug <> ".md")
    File.write!(path, page_source(slug, markdown, front))
    Builder.build_page(path)
  end

  defp page_source(slug, markdown, front) do
    keys =
      [title: slug, section: "Basics", order: 1, summary: "A test page.", verified: ~s("0.1.0")]
      |> Keyword.merge(front)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    "---\n" <> Enum.map_join(keys, "\n", fn {k, v} -> "#{k}: #{v}" end) <> "\n---\n" <> markdown
  end

  # Every `-light` image needs its `-dark` twin on disk (Builder checks).
  defp touch_images(tmp_dir, names) do
    dir = Path.join(tmp_dir, "images")
    File.mkdir_p!(dir)
    for name <- names, do: File.write!(Path.join(dir, name), "")
    dir
  end

  describe "recompiling when a page or image is added" do
    # `@external_resource` only watches the files that existed at compile
    # time, so a new page stayed out of /docs until a forced compile.
    test "discover_files/1 sees files added after compilation", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "README.md"), "the authoring guide, not a page")
      File.write!(Path.join(dir, "b.md"), "")
      compiled = Builder.discover_files(dir)

      assert compiled == %{pages: [Path.join(dir, "b.md")], images: []}

      File.write!(Path.join(dir, "a.md"), "")
      File.mkdir_p!(Path.join(dir, "images"))
      File.write!(Path.join([dir, "images", "shot-light.png"]), "")

      assert Builder.discover_files(dir) == %{
               pages: [Path.join(dir, "a.md"), Path.join(dir, "b.md")],
               images: [Path.join([dir, "images", "shot-light.png"])]
             }
    end

    test "the compiled guide asks for no recompile while the files are unchanged" do
      refute UserDocs.__mix_recompile__?()
    end
  end

  describe "Builder.build_page/1" do
    test "reads the front matter and derives the slug from the file name", %{tmp_dir: dir} do
      page = build(dir, "sample", "Hello.")

      assert %Page{slug: "sample", title: "sample", section: "Basics", order: 1} = page
      assert page.summary == "A test page."
      assert page.verified == "0.1.0"
      assert page.licensed == nil
      assert page.generated == false
      assert page.html =~ "<p>Hello.</p>"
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
      page = build(dir, "python", "```python\nprint('http://a/<b>')\n```\n")

      assert page.html =~ ~s(<pre class="plain"><code class="python">)
      assert page.html =~ "&lt;b&gt;"
      refute page.html =~ "<b>"
    end

    test "highlights shell blocks with the shell lexer, escaped", %{tmp_dir: dir} do
      page =
        build(
          dir,
          "shell",
          "```bash\n# note\nexport P=http://p:8888\ncurl -x \"$P\" 'http://a/<b>'\n```\n"
        )

      assert page.html =~ ~s(<pre class="highlight"><code class="language-bash">)
      assert page.html =~ ~s(<span class="c1"># note</span>)
      assert page.html =~ ~s(<span class="k">export</span>)
      assert page.html =~ ~s(<span class="nb">curl</span>)
      assert page.html =~ ~s(<span class="na">-x</span>)
      assert page.html =~ ~s(<span class="nv">$P</span>)
      assert page.html =~ "&lt;b&gt;"
      refute page.html =~ "<b>"
    end

    # CVE-2026-48591: Earmark.Transform spliced attribute values in verbatim.
    test "escapes a quote in a link URL and title instead of closing the attribute",
         %{tmp_dir: dir} do
      page =
        build(
          dir,
          "xss",
          ~s|[click](http://example.com/?a=x" onerror="alert(1) 't" onclick="x')\n|
        )

      assert page.html =~ ~s(href="http://example.com/?a=x&quot;)
      assert page.html =~ ~s(title="t&quot; onclick=&quot;x")
      refute page.html =~ ~s(" onerror=")
      refute page.html =~ ~s(" onclick=")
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
               {2, "first-step", "First step", false},
               {3, "with-code", "With code!", false},
               {2, "second", "Second", false}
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
      touch_images(dir, ~w(toggle-light.png toggle-dark.png plain.png))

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
      touch_images(dir, ~w(t-light.svg t-dark.svg))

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

    test "refuses an unknown section", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/section.*Nowhere/, fn ->
        build(dir, "sec", "body", section: "Nowhere")
      end
    end

    test "requires `verified` on a written page", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/needs `verified`/, fn ->
        build(dir, "unverified", "body", verified: nil)
      end
    end

    test "requires `verified` to be a version", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/verified/, fn ->
        build(dir, "badver", "body", verified: ~s("soon"))
      end
    end

    test "a written page cannot claim to be generated", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/generated/, fn ->
        build(dir, "fake-gen", "body", generated: true)
      end
    end

    test "build_page_from_string/2 builds a generated page and forbids `verified` on it" do
      source = page_source("gen", "## Part\n\nText.", generated: true, verified: nil)
      page = Builder.build_page_from_string("gen", source)
      assert %Page{slug: "gen", generated: true, verified: nil} = page
      assert page.toc == [{2, "part", "Part", false}]

      with_verified = page_source("gen", "body", generated: true)

      assert_raise ArgumentError, ~r/generated.*verified|verified.*generated/, fn ->
        Builder.build_page_from_string("gen", with_verified)
      end
    end

    test "`licensed` must name a licensing feature", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/licensed.*nope/, fn ->
        build(dir, "gated", "body", licensed: "nope")
      end

      page = build(dir, "gated-ok", "body", licensed: "reverse_proxy")
      assert page.licensed == :reverse_proxy
    end

    test "a `[pro]` heading marker becomes a badge and leaves the id and toc text clean",
         %{tmp_dir: dir} do
      page = build(dir, "pro", "## Scheduled scenarios [pro]\n\nText.\n\n### Plain\n")

      assert page.toc == [
               {2, "scheduled-scenarios", "Scheduled scenarios", true},
               {3, "plain", "Plain", false}
             ]

      assert page.html =~
               ~r|<h2 id="scheduled-scenarios">\s*Scheduled scenarios\s*<span class="docs-pro-badge">\s*Pro\s*</span>\s*</h2>|

      refute page.html =~ "[pro]"
    end

    test "refuses a mermaid diagram type outside the allowed set", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/gantt/, fn ->
        build(dir, "gantt", "```mermaid\ngantt\n  title x\n```\n")
      end

      for keyword <- ~w(sequenceDiagram flowchart graph stateDiagram stateDiagram-v2) do
        page = build(dir, "ok-#{keyword}", "```mermaid\n#{keyword} LR\n  A-->B\n```\n")
        assert page.html =~ ~s(class="mermaid")
      end
    end

    test "refuses a -light image whose -dark twin is missing", %{tmp_dir: dir} do
      touch_images(dir, ~w(lonely-light.png))

      assert_raise ArgumentError, ~r/lonely-dark\.png/, fn ->
        build(dir, "lonely", "![L](images/lonely-light.png)\n")
      end
    end

    test "collects a search section per page and per heading, including code and table text",
         %{tmp_dir: dir} do
      page =
        build(dir, "idx", """
        Intro sentence here.

        ## Alpha [pro]

        | Field | Value |
        |-------|-------|
        | cell  | tabletext |

        ```elixir
        codetoken()
        ```

        ### Beta

        Deep text.
        """)

      assert [intro, alpha, beta] = page.sections

      assert %{slug: "idx", anchor: nil, heading: nil, title: "idx", pro?: false} = intro
      assert intro.text =~ "Intro sentence here."

      assert %{anchor: "alpha", heading: "Alpha", pro?: true} = alpha
      assert alpha.text =~ "tabletext"
      assert alpha.text =~ "codetoken()"
      refute alpha.text =~ "[pro]"
      refute alpha.text =~ "Deep text"

      assert %{anchor: "beta", heading: "Beta", pro?: false} = beta
      assert beta.text =~ "Deep text."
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

    test "every page carries a verified marker or is generated" do
      for page <- UserDocs.all() do
        if page.generated,
          do: assert(page.verified == nil, page.slug),
          else: assert(is_binary(page.verified), page.slug)
      end
    end

    test "sections/0 follows the fixed section order" do
      names = Enum.map(UserDocs.sections(), &elem(&1, 0))
      assert names == Enum.filter(UserDocs.section_names(), &(&1 in names))
      assert "Basics" == hd(names)
    end

    test "app_version/0 and stale_pages/1" do
      assert UserDocs.app_version() == to_string(Application.spec(:reactive_proxy, :vsn))
      assert UserDocs.stale_pages(UserDocs.app_version()) == []

      stale = UserDocs.stale_pages("999.0.0")

      assert Enum.map(stale, & &1.slug) ==
               UserDocs.all() |> Enum.reject(& &1.generated) |> Enum.map(& &1.slug)
    end

    test "search_index/0 has one entry per page plus one per heading" do
      index = UserDocs.search_index()

      expected =
        Enum.reduce(UserDocs.all(), 0, fn page, n -> n + 1 + length(page.toc) end)

      assert length(index) == expected
    end

    test "stylesheet/0 covers both themes" do
      css = UserDocs.stylesheet()
      assert css =~ ~r/^\.highlight \{background-color/m
      assert css =~ "[data-theme=dark] .highlight {background-color"
      refute css =~ "[data-theme=dark] [data-theme=dark]"
    end
  end
end
