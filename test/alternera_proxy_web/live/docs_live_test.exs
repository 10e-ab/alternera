defmodule AlterneraProxyWeb.DocsLiveTest do
  @moduledoc "The in-app user guide at /docs."

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.DocsLive
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.Builder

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
      render_async(view, 5_000)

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
      render_async(view, 5_000)

      view
      |> element("#docs-nav-pipelines")
      |> render_click()

      assert_redirect(view, "/docs/pipelines")
    end
  end

  describe "/docs/:slug" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    test "connecting-clients carries highlighted code", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/connecting-clients")
      render_async(view, 5_000)

      assert has_element?(view, "#docs-content pre.highlight")
      assert has_element?(view, "#docs-nav-connecting-clients[aria-current=page]")
    end

    test "getting-started carries a mermaid hook and a heading toc", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")
      render_async(view, 5_000)

      assert has_element?(view, "#docs-content pre.mermaid[phx-hook=MermaidDiagram]")
      assert has_element?(view, "#docs-content pre.mermaid[phx-update=ignore]")
      assert has_element?(view, "#docs-content[data-docs-js]")
      assert has_element?(view, "#docs-toc a[href='#send-the-first-request']")
      assert has_element?(view, "#docs-content h2#send-the-first-request")
    end

    test "the header shows the release the page was verified against", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")
      render_async(view, 5_000)

      assert view |> element("#docs-verified") |> render() =~
               "Verified against release #{UserDocs.app_version()}"

      refute has_element?(view, "#docs-generated")
      refute has_element?(view, "#docs-pro-badge")
    end

    test "a licensed page shows the Pro badge, and the not-enabled note when the feature is off",
         %{conn: conn} do
      AlterneraProxy.Licensing.put_test_override(:features, %{reverse_proxy: true})
      {:ok, view, _html} = live(conn, "/docs/reverse-proxy")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-pro-badge")
      refute has_element?(view, "#docs-not-enabled")

      AlterneraProxy.Licensing.put_test_override(:features, %{reverse_proxy: false})
      {:ok, view, _html} = live(conn, "/docs/reverse-proxy")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-pro-badge")
      assert has_element?(view, "#docs-not-enabled")
    end

    test "a generated page says so instead of showing a verified marker", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/reference-licensing")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-generated")
      refute has_element?(view, "#docs-verified")
    end

    test "only pages with diagrams carry the mermaid hook and the module bundle URL",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/getting-started")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-content pre.mermaid")
      assert has_element?(view, "#docs-content[data-docs-js$='/docs/docs.js']")

      {:ok, view, _html} = live(conn, "/docs/recording")
      render_async(view, 5_000)
      refute has_element?(view, "#docs-content pre.mermaid")
    end

    test "an unknown slug goes back to /docs with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/docs", flash: flash}}} =
               live(conn, "/docs/no-such-page")

      assert Phoenix.Flash.get(flash, :error) =~ "no-such-page"
    end
  end

  describe "app links" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    # A page that links to the current tenant's page, whichever it is.
    defp tenant_link_page do
      placeholder = "/tenants/" <> Builder.tenant_placeholder()

      Enum.find(UserDocs.all(), &String.contains?(&1.html, placeholder)) ||
        flunk("no tenant link")
    end

    test "a tenant link carries the reader's current tenant and navigates live",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, "/docs/#{tenant_link_page().slug}")
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#docs-content a.docs-app-link[href^='/tenants/#{user.current_tenant_id}'][data-phx-link=redirect][data-phx-link-state=push]"
             )

      refute view |> element("#docs-content") |> render() =~ "{tenant}"
    end

    test "without a current tenant the tenant links are plain text", %{conn: conn} do
      user =
        create_user(%{email: "docs-no-tenant-#{System.unique_integer([:positive])}@test.com"})

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/docs/#{tenant_link_page().slug}")
      render_async(view, 5_000)

      content = view |> element("#docs-content") |> render()
      refute has_element?(view, "#docs-content a[href^='/tenants/']")
      refute content =~ "{tenant}"
      assert has_element?(view, "#docs-content a[data-phx-link=redirect]")
    end

    test "a tenant chosen for the browser tab follows every app link", %{conn: conn, user: user} do
      other = create_tenant()
      create_membership(user, other)
      {:ok, view, _html} = live(conn, "/docs/#{tenant_link_page().slug}?tenant_id=#{other.id}")
      render_async(view, 5_000)

      assert has_element?(view, "#docs-content a[href^='/tenants/#{other.id}?']")
      refute has_element?(view, "#docs-content a[href^='/tenants/#{user.current_tenant_id}']")

      doc = view |> element("#docs-content") |> render() |> LazyHTML.from_fragment()
      hrefs = doc |> LazyHTML.query("a[data-phx-link=redirect]") |> LazyHTML.attribute("href")
      assert hrefs != []
      assert Enum.all?(hrefs, &String.contains?(&1, "tenant_id=#{other.id}"))
    end

    test "resolve_app_links/3 rewrites only app links" do
      html =
        ~s(<p><a href="/tenants/{tenant}?tenants_tab=proxy" data-phx-link="redirect" data-phx-link-state="push"><strong>Proxy Users</strong></a> ) <>
          ~s(<a href="/monitor?monitor_tab=http&amp;x=1" data-phx-link="redirect" data-phx-link-state="push">HTTP</a> ) <>
          ~s(<a href="/docs/other">other</a></p>)

      assert DocsLive.resolve_app_links(html, "t-1", false) ==
               String.replace(html, "{tenant}", "t-1")

      assert DocsLive.resolve_app_links(html, nil, false) ==
               ~s(<p><strong>Proxy Users</strong> ) <>
                 ~s(<a href="/monitor?monitor_tab=http&amp;x=1" data-phx-link="redirect" data-phx-link-state="push">HTTP</a> ) <>
                 ~s(<a href="/docs/other">other</a></p>)

      assert DocsLive.resolve_app_links(html, "t-1", true) ==
               ~s(<p><a href="/tenants/t-1?tenant_id=t-1&amp;tenants_tab=proxy" data-phx-link="redirect" data-phx-link-state="push"><strong>Proxy Users</strong></a> ) <>
                 ~s(<a href="/monitor?monitor_tab=http&amp;tenant_id=t-1&amp;x=1" data-phx-link="redirect" data-phx-link-state="push">HTTP</a> ) <>
                 ~s(<a href="/docs/other">other</a></p>)
    end
  end

  describe "search" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    test "typing lists results with the Mocks page first for \"mock\"", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs")
      render_async(view, 5_000)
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
      render_async(view, 5_000)

      view
      |> form("#docs-search-form", %{"q" => "mock"})
      |> render_submit()

      # The best hit is the Mocks page (a title hit), at whichever heading scored highest.
      {path, _flash} = assert_redirect(view)
      assert path =~ ~r"^/docs/mocks"
    end

    test "?q= pre-fills the box and runs the search", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs?q=mock")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-search[value='mock']")
      assert has_element?(view, "#docs-search-results a[href^='/docs/mocks']")
    end

    test "a query without hits says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs?q=zzzzqqq")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-search-empty")
    end
  end

  describe "the Free edition" do
    setup %{conn: conn, user: user} do
      AlterneraProxy.Licensing.put_test_override(:pro_edition, false)
      {:ok, conn: log_in_user(conn, user)}
    end

    # The guide's one page gated as a whole, and one gated section that
    # other pages link to; both are checked to exist so the test cannot
    # pass vacuously if the docs are reorganised.
    @gated_page "reverse-proxy"
    @gated_href "/docs/tenant-settings#rate-limits"

    test "the nav and the palette leave out the gated pages", %{conn: conn} do
      assert {:ok, %{licensed: licensed}} = UserDocs.fetch(@gated_page)
      refute is_nil(licensed)

      {:ok, view, _html} = live(conn, "/docs")
      render_async(view, 5_000)
      refute has_element?(view, "#docs-nav-#{@gated_page}")
      assert has_element?(view, "#docs-nav-getting-started")
      refute has_element?(view, "#docs-palette-entries a[href='/docs/#{@gated_page}']")
      assert has_element?(view, "#docs-palette-entries a[href='/docs/getting-started']")
    end

    test "a direct link to a gated page goes back to /docs with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/docs", flash: flash}}} =
               live(conn, "/docs/#{@gated_page}")

      assert Phoenix.Flash.get(flash, :error) =~ "this edition does not include"
    end

    test "a page shows neither its gated sections nor a badge", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs/tenant-settings")
      render_async(view, 5_000)

      refute has_element?(view, "#docs-content h2#rate-limits")
      refute has_element?(view, "#docs-content .docs-pro-badge")
      refute has_element?(view, "#docs-toc a[href='#rate-limits']")
      assert has_element?(view, "#docs-content h2#basic")
      assert has_element?(view, "#docs-toc a[href='#basic']")
    end

    test "a link into a gated section is plain text", %{conn: conn} do
      # The recording page links to the rate-limits section of tenant-settings.
      assert {:ok, recording} = UserDocs.fetch("recording")
      assert recording.html =~ ~s(href="#{@gated_href}")

      {:ok, view, _html} = live(conn, "/docs/recording")
      render_async(view, 5_000)
      refute has_element?(view, "#docs-content a[href='#{@gated_href}']")
      assert view |> element("#docs-content") |> render() =~ "Rate limits"
    end

    test "search leaves out the gated sections and pages", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/docs?q=rate limit")
      render_async(view, 5_000)

      assert has_element?(view, "#docs-search-results a")
      refute has_element?(view, "#docs-search-results a[href='#{@gated_href}']")
      refute has_element?(view, "#docs-search-results a[href^='/docs/#{@gated_page}']")
      refute has_element?(view, "#docs-search-results .docs-pro-badge")

      {:ok, view, _html} = live(conn, "/docs?q=reverse proxy")
      render_async(view, 5_000)
      refute has_element?(view, "#docs-search-results a[href^='/docs/#{@gated_page}']")
    end

    test "the licensable edition shows the same page in full", %{conn: conn} do
      AlterneraProxy.Licensing.put_test_override(:pro_edition, true)
      {:ok, view, _html} = live(conn, "/docs/tenant-settings")
      render_async(view, 5_000)

      assert has_element?(view, "#docs-content h2#rate-limits .docs-pro-badge")
      assert has_element?(view, "#docs-toc a[href='#rate-limits']")
      assert has_element?(view, "#docs-nav-#{@gated_page}")

      {:ok, view, _html} = live(conn, "/docs/recording")
      render_async(view, 5_000)
      assert has_element?(view, "#docs-content a[href='#{@gated_href}']")
    end
  end

  describe "command palette" do
    setup %{conn: conn, user: user}, do: {:ok, conn: log_in_user(conn, user)}

    # The palette's scanner skips its own element, so the entries are a
    # visually hidden list in the layout, not inside #palette-panel.
    test "the layout lists every docs page for the palette scanner", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      for page <- UserDocs.all() do
        assert has_element?(
                 view,
                 "#docs-palette-entries[data-palette-section=Docs] a[href='/docs/#{page.slug}']",
                 "Docs: #{page.title}"
               )
      end

      refute has_element?(view, "#command-palette #docs-palette-entries")
    end

    # The Tenant settings guide and its generated Reference table share a
    # title; each entry says its section, so the two can be told apart.
    test "pages that share a title say their section", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      shared =
        UserDocs.all()
        |> Enum.frequencies_by(& &1.title)
        |> Enum.filter(fn {_title, count} -> count > 1 end)
        |> Enum.map(fn {title, _count} -> title end)

      assert "Tenant settings" in shared

      for page <- UserDocs.all(), page.title in shared do
        assert has_element?(
                 view,
                 "#docs-palette-entries a[href='/docs/#{page.slug}']",
                 "Docs: #{page.title} (#{page.section})"
               )
      end
    end
  end
end
