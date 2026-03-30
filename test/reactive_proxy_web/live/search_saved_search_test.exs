defmodule ReactiveProxyWeb.SearchSavedSearchTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Search.SavedSearch

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Search Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "search_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, tenant: tenant, user: user}
  end

  defp create_saved_search(tenant, user, attrs \\ %{}) do
    default_attrs = %{
      name: "Test Search #{System.unique_integer([:positive])}",
      query_structure: %{"comb" => "and", "cond" => [], "enabled" => true, "g" => []},
      search_mode: "advanced",
      tenant_id: tenant.id,
      user_id: user.id,
      shared: false
    }

    attrs = Map.merge(default_attrs, attrs)

    SavedSearch
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "deleting saved search stays in modal" do
    test "load dialog remains open after deleting a saved search", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      search1 = create_saved_search(tenant, user, %{name: "Search Alpha"})
      _search2 = create_saved_search(tenant, user, %{name: "Search Beta"})

      {:ok, view, _html} = live(conn, "/search?search_tab=advanced")

      # Open the load dialog
      view
      |> element(~s(button[phx-click="show_load_dialog"]))
      |> render_click()

      html = render(view)
      assert html =~ "Load Saved Search"
      assert html =~ "Search Alpha"
      assert html =~ "Search Beta"

      # Delete Search Alpha
      view
      |> element(~s(button[phx-click="delete_search"][phx-value-id="#{search1.id}"]))
      |> render_click()

      html = render(view)
      # Modal should still be open
      assert html =~ "Load Saved Search"
      # Search Alpha should be gone
      refute html =~ "Search Alpha"
      # Search Beta should still be there
      assert html =~ "Search Beta"
    end

    test "load dialog shows empty state after deleting last search", %{
      conn: conn,
      tenant: tenant,
      user: user
    } do
      search = create_saved_search(tenant, user, %{name: "Only Search"})

      {:ok, view, _html} = live(conn, "/search?search_tab=advanced")

      # Open the load dialog
      view
      |> element(~s(button[phx-click="show_load_dialog"]))
      |> render_click()

      html = render(view)
      assert html =~ "Only Search"

      # Delete the only search
      view
      |> element(~s(button[phx-click="delete_search"][phx-value-id="#{search.id}"]))
      |> render_click()

      html = render(view)
      # Modal should still be open with empty state
      assert html =~ "Load Saved Search"
      assert html =~ "No saved searches yet"
    end
  end
end
