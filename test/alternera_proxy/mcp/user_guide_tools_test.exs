defmodule AlterneraProxy.Mcp.UserGuideToolsTest do
  @moduledoc """
  `list_user_docs`, `get_user_doc` and `search_user_docs`: the in-app user
  guide over MCP, in the edition `/docs` shows.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.UserGuideTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxyWeb.UserDocs

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx) do
    UserGuideTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp gated_page_slug, do: Enum.find(UserDocs.all(), & &1.licensed).slug

  describe "list_user_docs" do
    test "lists every page with its group and summary", ctx do
      assert {:ok, result} = run(:list_user_docs, %{}, ctx)

      assert result.edition == "pro"
      assert Enum.map(result.pages, & &1.slug) == Enum.map(UserDocs.all(), & &1.slug)

      assert %{title: "Getting started", group: "Basics", url: "/docs/getting-started"} =
               Enum.find(result.pages, &(&1.slug == "getting-started"))

      assert Enum.find(result.pages, &(&1.slug == gated_page_slug())).licensed
    end

    test "narrows to one guide group, whatever its case", ctx do
      assert {:ok, %{pages: pages}} = run(:list_user_docs, %{group: "reference"}, ctx)
      assert pages != []
      assert Enum.all?(pages, &(&1.group == "Reference"))
    end

    test "refuses a group the guide does not have", ctx do
      assert {:error, error} = run(:list_user_docs, %{group: "Nonsense"}, ctx)
      assert Exception.message(error) =~ "no group \"Nonsense\""
    end

    test "leaves out what the guide does not document: no Observatory or Scenarios page", ctx do
      assert {:ok, %{pages: pages, groups: groups}} = run(:list_user_docs, %{}, ctx)
      refute "Observatory" in groups

      for page <- pages do
        refute page.slug =~ ~r/observatory|scenario|probe/
      end

      assert {:error, _} = run(:get_user_doc, %{slug: "observatory"}, ctx)
    end

    test "the Free edition lists no gated page", ctx do
      Licensing.put_test_override(:pro_edition, false)

      assert {:ok, result} = run(:list_user_docs, %{}, ctx)
      assert result.edition == "free"
      assert Enum.all?(result.pages, &is_nil(&1.licensed))
      refute gated_page_slug() in Enum.map(result.pages, & &1.slug)
    end
  end

  describe "get_user_doc" do
    test "returns a whole page as Markdown with its headings", ctx do
      assert {:ok, doc} = run(:get_user_doc, %{slug: "getting-started"}, ctx)

      assert doc.title == "Getting started"
      assert doc.section_anchor == nil
      assert doc.markdown =~ "## Send the first request"
      refute doc.markdown =~ "verified:", "front matter is not part of the Markdown"
      refute doc.truncated
      assert doc.clipped == nil

      assert %{anchor: "send-the-first-request", level: 2, gated: false} =
               Enum.find(doc.headings, &(&1.heading == "Send the first request"))

      assert %{gated: true} = Enum.find(doc.headings, &(&1.anchor == "signing-in-by-email"))
    end

    test "returns one section by anchor or heading text; an h2 takes its h3s", ctx do
      assert {:ok, doc} =
               run(:get_user_doc, %{slug: "getting-started", section: "finding-your-way"}, ctx)

      assert doc.section_anchor == "finding-your-way"
      assert doc.markdown =~ ~r/\A## Finding your way/
      assert doc.markdown =~ "### The command palette"
      refute doc.markdown =~ "## Send the first request"
      assert hd(doc.headings).anchor == "finding-your-way"

      assert {:ok, by_text} =
               run(:get_user_doc, %{slug: "getting-started", section: "Finding your way"}, ctx)

      assert by_text.markdown == doc.markdown

      assert {:ok, h3} =
               run(
                 :get_user_doc,
                 %{slug: "getting-started", section: "#the-command-palette"},
                 ctx
               )

      assert h3.markdown =~ ~r/\A### The command palette/
      refute h3.markdown =~ "### Keyboard shortcuts"
    end

    test "cuts a long page at whole sections and names the rest", ctx do
      assert {:ok, doc} = run(:get_user_doc, %{slug: "pipelines"}, ctx)

      assert doc.truncated
      assert doc.omitted_sections != []
      assert String.length(doc.markdown) <= 40_000

      [next | _] = doc.omitted_sections
      assert {:ok, section} = run(:get_user_doc, %{slug: "pipelines", section: next}, ctx)
      assert section.section_anchor == next
    end

    test "fills the tenant placeholder of app: links with the caller's tenant", ctx do
      assert {:ok, doc} = run(:get_user_doc, %{slug: "api"}, ctx)

      assert doc.markdown =~ "(app:/tenants/#{ctx.tenant.id}?tenants_tab=api)"
      refute doc.markdown =~ "{tenant}"
    end

    test "accepts the heading line as written, marker and hashes included", ctx do
      assert {:ok, doc} =
               run(
                 :get_user_doc,
                 %{slug: "getting-started", section: "### Signing in by email [pro]"},
                 ctx
               )

      assert doc.section_anchor == "signing-in-by-email"
    end

    test "a repeated heading has its own anchor", ctx do
      assert {:ok, page} = UserDocs.fetch("reference-json-api")
      anchors = for {_level, id, _text, _gated} <- page.toc, do: id
      assert "test" in anchors and "test-1" in anchors

      assert {:ok, first} = run(:get_user_doc, %{slug: page.slug, section: "test"}, ctx)
      assert {:ok, second} = run(:get_user_doc, %{slug: page.slug, section: "test-1"}, ctx)
      # The generator lists one resource under two domains, so the two
      # sections read the same; each is still reached by its own anchor.
      assert first.section_anchor == "test"
      assert second.section_anchor == "test-1"
    end

    test "refuses an unknown slug or section", ctx do
      assert {:error, error} = run(:get_user_doc, %{slug: "no-such-page"}, ctx)
      assert Exception.message(error) =~ "no page \"no-such-page\""

      assert {:error, error} =
               run(:get_user_doc, %{slug: "getting-started", section: "nowhere"}, ctx)

      assert Exception.message(error) =~ "no section \"nowhere\""
    end

    test "the Free edition answers a gated page or section as unknown", ctx do
      Licensing.put_test_override(:pro_edition, false)

      assert {:error, _} = run(:get_user_doc, %{slug: gated_page_slug()}, ctx)

      assert {:error, _} =
               run(:get_user_doc, %{slug: "getting-started", section: "signing-in-by-email"}, ctx)

      assert {:ok, doc} = run(:get_user_doc, %{slug: "getting-started"}, ctx)
      refute doc.markdown =~ "[pro]"
      refute Enum.any?(doc.headings, & &1.gated)
    end
  end

  describe "get_user_doc's cut" do
    defp chunk(anchor, level, text),
      do: %{anchor: anchor, level: level, heading: anchor, gated?: false, markdown: text}

    test "a first chunk too long on its own is clipped, and offset reads the rest" do
      long = chunk("long", 2, String.duplicate("a", 25))
      next = chunk("next", 2, "next")

      # The clip marker ("\n\n…", 3 characters) counts toward the cap.
      assert {:ok, first} = UserGuideTools.fit([long, next], 0, 10)
      assert [%{markdown: "aaaaaaa\n\n…"}] = first.included
      assert first.clipped == %{anchor: "long", offset: 0, omitted_chars: 18, next_offset: 7}
      assert first.omitted == [next]

      assert {:ok, second} = UserGuideTools.fit([long, next], 14, 10)
      assert second.clipped == %{anchor: "long", offset: 14, omitted_chars: 4, next_offset: 21}

      # The last piece fits, and the chunks after it follow as usual: 4 + the
      # 2-character separator + 4 is exactly the cap.
      assert {:ok, last} = UserGuideTools.fit([long, next], 21, 10)
      assert last.clipped == nil
      assert Enum.map(last.included, & &1.markdown) == ["aaaa", "next"]

      assert {:ok, %{omitted: [_]}} = UserGuideTools.fit([long, next], 20, 10)

      assert {:error, message} = UserGuideTools.fit([long, next], 25, 10)
      assert message =~ "past the end of section \"long\""
    end

    test "an offset over MCP reads on into the page's introduction", ctx do
      assert {:ok, doc} = run(:get_user_doc, %{slug: "getting-started", offset: 5}, ctx)
      {:ok, whole} = run(:get_user_doc, %{slug: "getting-started"}, ctx)
      assert String.slice(whole.markdown, 5, 40) == String.slice(doc.markdown, 0, 40)
    end

    test "a whole long page stays within the cap, joins included", ctx do
      for slug <- ~w(pipelines reference-mcp-tools reference-settings) do
        assert {:ok, doc} = run(:get_user_doc, %{slug: slug}, ctx)
        assert String.length(doc.markdown) <= 40_000, slug
      end
    end

    # No section of the guide is longer than the cap since the pipeline
    # format left create_pipeline's description (get_pipeline_guide returns
    # it), so the clipping itself is fit/3's test below; this one checks
    # that the tool hands a section and an offset through to it.
    test "a section is read from an offset", ctx do
      args = %{slug: "pipelines", section: "previewing-against-the-recorded-exchange"}
      assert {:ok, whole} = run(:get_user_doc, args, ctx)
      assert whole.clipped == nil

      assert {:ok, rest} = run(:get_user_doc, Map.put(args, :offset, 20_000), ctx)
      assert rest.clipped == nil
      assert rest.markdown != ""
      assert String.ends_with?(whole.markdown, rest.markdown)
      assert String.length(rest.markdown) < String.length(whole.markdown)
    end

    test "an empty introduction adds no blank lines", ctx do
      # replay.md opens with a heading: its introduction chunk is empty.
      assert {:ok, page} = UserDocs.fetch("replay")
      assert hd(page.chunks).markdown == ""

      assert {:ok, doc} = run(:get_user_doc, %{slug: "replay"}, ctx)
      assert String.starts_with?(doc.markdown, "## ")
    end
  end

  describe "search_user_docs" do
    test "finds pages and headings, best first, with a snippet", ctx do
      assert {:ok, %{results: [first | _] = results}} =
               run(:search_user_docs, %{query: "auth profile", limit: 5}, ctx)

      assert length(results) <= 5
      assert first.slug == "variables-and-auth-profiles"
      assert is_binary(first.snippet)

      # A hit's anchor is a section get_user_doc accepts.
      hit = Enum.find(results, & &1.section_anchor)

      assert {:ok, _} =
               run(:get_user_doc, %{slug: hit.slug, section: hit.section_anchor}, ctx)
    end

    test "marks gated hits, and the Free edition has none", ctx do
      assert {:ok, %{results: results}} =
               run(:search_user_docs, %{query: "signing in by email", limit: 30}, ctx)

      assert Enum.any?(results, & &1.gated)

      Licensing.put_test_override(:pro_edition, false)

      assert {:ok, %{results: results}} =
               run(:search_user_docs, %{query: "signing in by email", limit: 30}, ctx)

      refute Enum.any?(results, & &1.gated)
    end

    test "a query without a word of two letters finds nothing", ctx do
      assert {:ok, %{results: []}} = run(:search_user_docs, %{query: "x ?"}, ctx)
    end
  end
end
