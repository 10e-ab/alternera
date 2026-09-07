defmodule ReactiveProxyWeb.DocsLiveTest do
  @moduledoc "The in-app user guide at /docs."

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxyWeb.UserDocs

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "docs-live-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user}
  end

  describe "authentication" do
    test "an anonymous visit redirects to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: path}}} = live(conn, "/docs")
      assert path =~ "/sign-in"
    end
  end

  describe "/docs" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    test "renders the first page with a nav entry for every page", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs")

      assert has_element?(view, "#docs-content")
      assert has_element?(view, "#docs-nav")

      for page <- UserDocs.all() do
        assert has_element?(view, "#docs-nav a#docs-nav-#{page.slug}[href='/docs/#{page.slug}']")
      end

      first = UserDocs.first()
      assert has_element?(view, "#docs-nav-#{first.slug}[aria-current=page]")
      assert page_title(view) =~ first.title
    end

    test "the nav link opens the target page in place", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs")

      view
      |> element("#docs-nav-writing-rules")
      |> render_click()

      assert_redirect(view, "/docs/writing-rules")
    end
  end

  describe "/docs/:slug" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    test "writing-rules carries highlighted code", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/writing-rules")

      assert has_element?(view, "#docs-content pre.highlight")
      assert has_element?(view, "#docs-nav-writing-rules[aria-current=page]")
    end

    test "getting-started carries a mermaid hook and a heading toc", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")

      assert has_element?(view, "#docs-content pre.mermaid[phx-hook=MermaidDiagram]")
      assert has_element?(view, "#docs-content pre.mermaid[phx-update=ignore]")
      assert has_element?(view, "#docs-content[data-docs-js]")
      assert has_element?(view, "#docs-toc a[href='#send-the-first-request']")
      assert has_element?(view, "#docs-content h2#send-the-first-request")
    end

    test "the header shows the release the page was verified against", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")

      assert view |> element("#docs-verified") |> render() =~
               "Verified against release #{UserDocs.app_version()}"

      refute has_element?(view, "#docs-generated")
      refute has_element?(view, "#docs-pro-badge")
    end

    test "a licensed page shows the Pro badge, and the not-enabled note when the feature is off",
         %{conn: conn} do
      ReactiveProxy.Licensing.put_test_override(:features, %{reverse_proxy: true})
      {:ok, view, _html} = live(conn, "/docs/reverse-proxy")
      assert has_element?(view, "#docs-pro-badge")
      refute has_element?(view, "#docs-not-enabled")

      ReactiveProxy.Licensing.put_test_override(:features, %{reverse_proxy: false})
      {:ok, view, _html} = live(conn, "/docs/reverse-proxy")
      assert has_element?(view, "#docs-pro-badge")
      assert has_element?(view, "#docs-not-enabled")
    end

    test "a generated page says so instead of showing a verified marker", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/reference-licensing")
      assert has_element?(view, "#docs-generated")
      refute has_element?(view, "#docs-verified")
    end

    test "only pages with diagrams carry the mermaid hook and the module bundle URL",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")
      assert has_element?(view, "#docs-content pre.mermaid")
      assert has_element?(view, "#docs-content[data-docs-js$='/docs/docs.js']")

      {:ok, view, _html} = live(conn, "/docs/recording")
      refute has_element?(view, "#docs-content pre.mermaid")
    end

    test "an unknown slug goes back to /docs with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/docs", flash: flash}}} =
               live(conn, "/docs/no-such-page")

      assert Phoenix.Flash.get(flash, :error) =~ "no-such-page"
    end
  end

  describe "search" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    test "typing lists results with the Mocks page first for \"mock\"", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs")
      assert has_element?(view, "#docs-search[phx-debounce='150']")

      html =
        view
        |> form("#docs-search-form", %{"q" => "mock"})
        |> render_change()

      doc = LazyHTML.from_document(html)
      links = LazyHTML.query(doc, "#docs-search-results a") |> LazyHTML.attribute("href")
      assert hd(links) =~ ~r"^/docs/mocks"
      assert length(links) > 1
    end

    test "Enter opens the first result", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs")

      view
      |> form("#docs-search-form", %{"q" => "mock"})
      |> render_submit()

      # The best hit is the Mocks page (a title hit), at whichever heading scored highest.
      {path, _flash} = assert_redirect(view)
      assert path =~ ~r"^/docs/mocks"
    end

    test "?q= pre-fills the box and runs the search", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs?q=mock")
      assert has_element?(view, "#docs-search[value='mock']")
      assert has_element?(view, "#docs-search-results a[href^='/docs/mocks']")
    end

    test "a query without hits says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs?q=zzzzqqq")
      assert has_element?(view, "#docs-search-empty")
    end
  end

  describe "command palette" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    # The palette's scanner skips its own element, so the entries are a
    # visually hidden list in the layout, not inside #palette-panel.
    test "the layout lists every docs page for the palette scanner", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      for page <- UserDocs.all() do
        assert has_element?(
                 view,
                 "#docs-palette-entries[data-palette-section=Docs] a[href='/docs/#{page.slug}']",
                 "Docs: #{page.title}"
               )
      end

      refute has_element?(view, "#command-palette #docs-palette-entries")
    end
  end
end
