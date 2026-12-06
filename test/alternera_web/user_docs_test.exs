defmodule AlterneraWeb.UserDocsTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.UserDocs
  alias AlterneraWeb.UserDocs.{Builder, Page, Written}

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

  describe "recompiling when a page is added" do
    # `@external_resource` only watches the files that existed at compile
    # time, so a new page stayed out of /docs until a forced compile.
    test "discover_files/1 sees pages added after compilation", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "README.md"), "the authoring guide, not a page")
      File.write!(Path.join(dir, "b.md"), "")

      assert Builder.discover_files(dir) == [Path.join(dir, "b.md")]

      File.write!(Path.join(dir, "a.md"), "")

      assert Builder.discover_files(dir) == [Path.join(dir, "a.md"), Path.join(dir, "b.md")]
    end

    test "the compiled guide asks for no recompile while the files are unchanged" do
      refute Written.__mix_recompile__?()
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

    test "turns app: links into live-navigated links into the application", %{tmp_dir: dir} do
      page =
        build(
          dir,
          "app-links",
          "[HTTP](app:/monitor?monitor_tab=http&x=1) and " <>
            "[Proxy Users](app:/tenants/{tenant}?tenants_tab=proxy \"Title\")"
        )

      assert page.html =~
               ~s(<a href="/monitor?monitor_tab=http&amp;x=1" data-phx-link="redirect" data-phx-link-state="push" class="docs-app-link">HTTP</a>)

      assert page.html =~
               ~s(<a href="/tenants/{tenant}?tenants_tab=proxy" data-phx-link="redirect" data-phx-link-state="push" class="docs-app-link" title="Title">Proxy Users</a>)
    end

    test "refuses an app: link that is not an absolute path", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/absolute path.*app:monitor/, fn ->
        build(dir, "relative-app", "[x](app:monitor)")
      end
    end

    test "refuses the tenant placeholder outside an app: link", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/\{tenant\}/, fn ->
        build(dir, "stray-tenant", "[x](https://example.com/{tenant})")
      end
    end

    test "refuses an image, naming the page", %{tmp_dir: dir} do
      assert_raise ArgumentError, ~r/no-images\.md.*images are not allowed.*shot\.png/, fn ->
        build(dir, "no-images", "![Shot](images/shot.png)\n")
      end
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

      page = build(dir, "gated-ok", "body", licensed: "resources")
      assert page.licensed == :resources
    end

    test "a `[pro]` heading marker becomes a badge and leaves the id and toc text clean",
         %{tmp_dir: dir} do
      page = build(dir, "pro", "## Scheduled scenarios [pro]\n\nText.\n\n### Plain\n\n## Next\n")

      # The h3 under the marked h2 is gated with it; the next h2 is not.
      assert page.toc == [
               {2, "scheduled-scenarios", "Scheduled scenarios", true},
               {3, "plain", "Plain", true},
               {2, "next", "Next", false}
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

        ## Beta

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

  describe "gated sections" do
    @gated """
    Intro.

    ## Alpha [pro]

    Alpha text.

    ### Inner

    Inner text.

    ## Beta

    Beta text.

    ### Deep [pro]

    Deep text.

    ### Plain

    Plain text.
    """

    test "a marker gates the heading and every heading nested under it", %{tmp_dir: dir} do
      page = build(dir, "gated", @gated)

      assert page.toc == [
               {2, "alpha", "Alpha", true},
               {3, "inner", "Inner", true},
               {2, "beta", "Beta", false},
               {3, "deep", "Deep", true},
               {3, "plain", "Plain", false}
             ]

      assert Enum.map(page.sections, &{&1.anchor, &1.pro?}) == [
               {nil, false},
               {"alpha", true},
               {"inner", true},
               {"beta", false},
               {"deep", true},
               {"plain", false}
             ]

      assert Page.toc(page, :pro) == page.toc
      assert Enum.map(Page.toc(page, :free), &elem(&1, 1)) == ["beta", "plain"]
      assert Enum.map(Page.sections(page, :free), & &1.anchor) == [nil, "beta", "plain"]
    end

    test "the Free rendering drops the gated sections and keeps the rest", %{tmp_dir: dir} do
      page = build(dir, "gated", @gated)
      free = Page.html(page, :free)

      assert Page.html(page, :pro) == page.html
      assert free == page.free_html
      refute is_nil(free)

      for kept <- ["Intro.", ~s(<h2 id="beta">), "Beta text.", ~s(<h3 id="plain">), "Plain text."] do
        assert free =~ kept
        assert page.html =~ kept
      end

      for dropped <- [
            ~s(id="alpha"),
            "Alpha text.",
            ~s(id="inner"),
            "Inner text.",
            ~s(id="deep"),
            "Deep text."
          ] do
        refute free =~ dropped
        assert page.html =~ dropped
      end

      refute free =~ "docs-pro-badge"
      assert page.html =~ "docs-pro-badge"
    end

    test "a page without a gated section has one rendering", %{tmp_dir: dir} do
      page = build(dir, "plain", "## One\n\nText.\n\n### Two\n\nMore.\n")
      assert page.free_html == nil
      assert Page.html(page, :free) == page.html
      assert Page.toc(page, :free) == page.toc
    end

    test "a page gated as a whole is not part of the Free edition", %{tmp_dir: dir} do
      page = build(dir, "whole", @gated, licensed: "resources")
      assert page.free_html == nil
      refute Page.visible?(page, :free)
      assert Page.visible?(page, :pro)
      assert Page.sections(page, :free) == []
      assert Builder.unlink_gated(page, ["x"], ["/docs/y#z"]) == page
    end

    test "unlink_gated/3 unlinks links into gated targets and keeps the others",
         %{tmp_dir: dir} do
      page =
        build(dir, "linker", """
        See [gated part](other.md#gated), [open part](other.md#open),
        [gone page](gone.md) and [gone part](gone.md#part), plus
        [the app](app:/monitor) and [outside](https://example.com/).

        ## Here [pro]

        Own gated text.
        """)

      assert Builder.unlink_gated(page, [], []) == page

      unlinked = Builder.unlink_gated(page, ["gone"], ["/docs/other#gated"])
      free = Page.html(unlinked, :free)

      refute free =~ ~s(href="/docs/other#gated")
      refute free =~ ~s(href="/docs/gone")
      assert free =~ "See gated part, "
      assert free =~ "gone page and gone part, plus"
      assert free =~ ~s(<a href="/docs/other#open">open part</a>)
      assert free =~ ~s(<a href="/monitor")
      assert free =~ ~s(<a href="https://example.com/">outside</a>)
      refute free =~ "Own gated text."

      # The full rendering is untouched.
      assert unlinked.html == page.html
      assert unlinked.html =~ ~s(<a href="/docs/other#gated">gated part</a>)
    end

    test "a link to the page's own gated section is unlinked too, in HTML and Markdown",
         %{tmp_dir: dir} do
      page =
        build(dir, "self", """
        Read [the gated part](#here) or [the open part](#there).

        ## Here [pro]

        Own gated text.

        ## There

        Open text.
        """)

      # No other page is gated: the page's own gated section is reason enough.
      unlinked = Builder.unlink_gated(page, [], [])

      free = Page.html(unlinked, :free)
      assert free =~ "Read the gated part or "
      assert free =~ ~s(<a href="#there">the open part</a>)
      assert unlinked.html =~ ~s(<a href="#here">the gated part</a>)

      [intro | _] = Page.chunks(unlinked, :free)
      assert intro.markdown == "Read the gated part or [the open part](#there)."

      # Only the changed chunk is stored for the Free edition.
      assert unlinked.free_chunks == %{nil => intro.markdown}
      assert hd(Page.chunks(unlinked, :pro)).markdown =~ "[the gated part](#here)"
    end
  end

  describe "the compiled guide by edition" do
    test "edition/0 follows the licensing switch" do
      assert UserDocs.edition() == :pro
      Alternera.Licensing.put_test_override(:pro_edition, false)
      assert UserDocs.edition() == :free
    end

    test "the Free edition leaves out the gated pages, sections, headings and links" do
      gated_slugs = for page <- UserDocs.all(), page.licensed != nil, do: page.slug
      assert gated_slugs != []

      gated_hrefs =
        for page <- UserDocs.all(),
            page.licensed == nil,
            {_level, id, _text, true} <- page.toc,
            do: "/docs/#{page.slug}##{id}"

      assert gated_hrefs != []

      free_pages = Enum.flat_map(UserDocs.sections(:free), fn {_section, pages} -> pages end)
      assert Enum.map(free_pages, & &1.slug) == Enum.map(UserDocs.all(), & &1.slug) -- gated_slugs
      assert UserDocs.first(:free) == UserDocs.first(:pro)

      for page <- free_pages do
        free = Page.html(page, :free)
        refute free =~ "docs-pro-badge", "#{page.slug} shows a badge in the Free edition"
        refute Enum.any?(Page.toc(page, :free), &elem(&1, 3))
        refute Enum.any?(Page.sections(page, :free), & &1.pro?)

        for href <- gated_hrefs ++ Enum.map(gated_slugs, &"/docs/#{&1}") do
          refute free =~ ~s(href="#{href}), "#{page.slug} links to #{href} in the Free edition"
        end

        for {_level, id, _text, true} <- page.toc do
          refute free =~ ~s(href="##{id}"),
                 "#{page.slug} links to its own ##{id} in the Free edition"
        end
      end

      # The full edition keeps every link, so the unlinking is what removed them.
      assert Enum.any?(UserDocs.all(), fn page ->
               Enum.any?(gated_hrefs, &String.contains?(page.html, ~s(href="#{&1}")))
             end)

      assert Enum.all?(
               UserDocs.search_index(:free),
               &(not &1.pro? and &1.slug not in gated_slugs)
             )

      assert Enum.any?(UserDocs.search_index(:pro), & &1.pro?)
      assert length(UserDocs.search_index(:free)) < length(UserDocs.search_index(:pro))
    end
  end

  describe "heading ids" do
    test "a repeated heading gets GitHub's -1, -2 suffix in the toc, HTML and search", %{
      tmp_dir: dir
    } do
      page = build(dir, "repeats", "## Test\n\na\n\n## Test\n\nb\n\n### Test\n\nc\n")

      assert Enum.map(page.toc, &elem(&1, 1)) == ["test", "test-1", "test-2"]
      assert Enum.map(tl(page.sections), & &1.anchor) == ["test", "test-1", "test-2"]
      assert Enum.map(tl(page.chunks), & &1.anchor) == ["test", "test-1", "test-2"]
      assert page.html =~ ~s(<h2 id="test-1">)
      assert page.html =~ ~s(<h3 id="test-2">)
    end

    test "no compiled page repeats an id" do
      for page <- UserDocs.all() do
        ids = Enum.map(page.toc, &elem(&1, 1))
        assert ids == Enum.uniq(ids), "#{page.slug} repeats #{inspect(ids -- Enum.uniq(ids))}"
      end
    end
  end

  describe "Markdown chunks" do
    test "cut at every h2/h3 outside a code fence, with the toc's anchors", %{tmp_dir: dir} do
      page =
        build(dir, "chunks", """
        Intro text.

        ## First

        ```bash
        # a comment, not a heading
        ## nor this
        ```

        ### Nested [pro]

        Gated text.

        ## Second

        #### Deeper stays inside
        """)

      assert [intro, first, nested, second] = page.chunks
      assert %{anchor: nil, level: 1, markdown: "Intro text."} = intro
      assert %{anchor: "first", level: 2, gated?: false} = first
      assert first.markdown =~ "## nor this"
      assert %{anchor: "nested", level: 3, gated?: true, heading: "Nested"} = nested
      assert nested.markdown =~ ~r/\A### Nested \[pro\]/
      assert %{anchor: "second"} = second
      assert second.markdown =~ "#### Deeper stays inside"

      assert Enum.map(Page.chunks(page, :free), & &1.anchor) == [nil, "first", "second"]
    end

    test "a fence closes only on its own kind, at any indent", %{tmp_dir: dir} do
      page =
        build(dir, "fences", """
        1. A step:

               ````bash
               ## a comment
               ```
               ## still inside
               ````

        ## Real

        ~~~
        ## tilde block
        ```
        ~~~
        """)

      assert [_intro, %{anchor: "real"} = real] = page.chunks
      assert real.markdown =~ "## tilde block"
      assert hd(page.chunks).markdown =~ "## still inside"
    end

    test "a heading the line scan reads differently fails the build", %{tmp_dir: dir} do
      # Raw HTML hides one `##` line from EarmarkParser, a blockquote adds a
      # heading the line scan cannot see: the counts agree, the pairs do not.
      assert_raise ArgumentError, ~r/does not match EarmarkParser's heading/, fn ->
        build(dir, "shifted", """
        <div>
        ## Hidden in HTML
        </div>

        > ## Quoted

        ## Plain
        """)
      end
    end

    test "link forms the Free-edition unlinking cannot read fail the build", %{tmp_dir: dir} do
      for {markdown, form} <- [
            {"See [x][ref].\n\n[ref]: other.md", "reference-style"},
            {"See [x](<other.md>).", "angle brackets"},
            {~s|See [x](other.md "title").|, "link title"},
            {~s|See [x](#here "title").|, "link title"}
          ] do
        assert_raise ArgumentError, ~r/#{form}/, fn -> build(dir, "forms", markdown) end
      end

      # Links that are never unlinked keep every form.
      assert build(dir, "titled", ~s|[x](https://example.com "title")|)
    end

    test "every compiled page has one chunk per toc entry" do
      for page <- UserDocs.all() do
        assert tl(Enum.map(page.chunks, & &1.anchor)) == Enum.map(page.toc, &elem(&1, 1)),
               "#{page.slug}: chunks and toc disagree"
      end
    end

    test "the Free edition's chunks link to no gated page or section" do
      gated_slugs = for page <- UserDocs.all(), page.licensed != nil, do: page.slug

      gated_links =
        Enum.map(gated_slugs, &"](#{&1}.md") ++
          for page <- UserDocs.all(),
              page.licensed == nil,
              {_level, id, _text, true} <- page.toc,
              do: "](#{page.slug}.md##{id})"

      markdown = fn page, edition ->
        page |> Page.chunks(edition) |> Enum.map_join("\n", & &1.markdown)
      end

      for page <- UserDocs.all(), Page.visible?(page, :free), link <- gated_links do
        refute markdown.(page, :free) =~ link, "#{page.slug} keeps #{link} in the Free edition"
      end

      assert Enum.any?(UserDocs.all(), fn page ->
               Enum.any?(gated_links, &String.contains?(markdown.(page, :pro), &1))
             end)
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
          [_, slug] <- Regex.scan(~r{href="/docs/([a-z0-9_-]+)}, page.html) do
        assert {:ok, _} = UserDocs.fetch(slug), "#{page.slug} links to missing page #{slug}"
      end
    end

    # A `page.md` link the builder did not rewrite reaches the browser as a
    # relative href and opens no page (a slug with `_`, `plugin-for_each`,
    # once slipped through).
    test "no link is left as a raw .md href" do
      for page <- UserDocs.all(),
          [href] <-
            Regex.scan(~r{href="([^"/:]+\.md(?:#[^"]*)?)"}, page.html, capture: :all_but_first) do
        flunk("#{page.slug} links to #{href}, which the builder did not rewrite")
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
      assert names == Enum.filter(Builder.section_names(), &(&1 in names))
      assert "Basics" == hd(names)
    end

    test "app_version/0 and stale_pages/1" do
      assert UserDocs.app_version() == to_string(Application.spec(:alternera, :vsn))
      assert UserDocs.stale_pages(UserDocs.app_version()) == []

      stale = UserDocs.stale_pages("999.0.0")

      assert Enum.map(stale, & &1.slug) ==
               UserDocs.all()
               |> Enum.reject(&(&1.generated or &1.external))
               |> Enum.map(& &1.slug)
    end

    test "a page from a package outside this project is external, never stale" do
      by_slug = Map.new(UserDocs.all(), &{&1.slug, &1})

      # Built in this project: docs/user, lib/ and packages/.
      refute by_slug["getting-started"].external
      refute by_slug["plugin-store"].external
      refute by_slug["plugin-throttle"].external

      # Taken from Hex (or a checkout an ALTERNERA_*_PATH names).
      assert by_slug["plugin-javascript"].external
      assert by_slug["resource-finance"].external

      refute Enum.any?(UserDocs.stale_pages("999.0.0"), & &1.external)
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
