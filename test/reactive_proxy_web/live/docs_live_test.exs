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

    test "an unknown slug goes back to /docs with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/docs", flash: flash}}} =
               live(conn, "/docs/no-such-page")

      assert Phoenix.Flash.get(flash, :error) =~ "no-such-page"
    end
  end
end
