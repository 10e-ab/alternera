defmodule AlterneraProxyWeb.SearchSaveTest do
  @moduledoc """
  Tests that saving searches works correctly, including tenant assignment.
  Regression test for: SavedSearch.create missing `tenant:` option in
  advanced_search_tab.ex LiveComponent.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Search.SavedSearch

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Search Save Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  describe "save search from advanced tab" do
    test "creates saved search with correct tenant", %{conn: conn, user: user, tenant: tenant} do
      {:ok, view, _html} =
        conn
        |> log_in_user(user)
        |> live(~p"/search?search_tab=advanced")

      # The save button is inside the advanced_search_tab LiveComponent
      # Click show_save_dialog on the component
      view
      |> element("#advanced-search-tab [phx-click=show_save_dialog]")
      |> render_click()

      # Submit the save form
      view
      |> form("#save-search-form", %{
        "name" => "My Test Search",
        "description" => "A test saved search"
      })
      |> render_submit()

      # Verify search was created in the database with correct tenant
      {:ok, searches} =
        SavedSearch
        |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
        |> Ash.read()

      matching = Enum.find(searches, fn s -> s.name == "My Test Search" end)
      assert matching, "Expected to find saved search 'My Test Search'"
      assert matching.tenant_id == tenant.id
      assert matching.user_id == user.id
    end
  end
end
