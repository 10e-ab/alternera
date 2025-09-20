defmodule ReactiveProxyWeb.ProxyMonitorLiveTabsTest do
  use ReactiveProxyWeb.ConnCase
  import Phoenix.LiveViewTest

  setup %{conn: conn} do
    # Create a test user with tenant
    tenant_id = Ecto.UUID.generate()
    user = create_test_user(tenant_id)
    conn = log_in_user(conn, user)

    {:ok, conn: conn, user: user, tenant_id: tenant_id}
  end

  describe "tab navigation" do
    @tag :skip
    test "renders both tabs for recorded and passthrough traffic", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Check for tab buttons (will fail initially as tabs don't exist)
      assert has_element?(view, "button", "Recorded Traffic")
      assert has_element?(view, "button", "Passthrough Traffic")
    end

    @tag :skip
    test "defaults to recorded traffic tab", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/monitor")

      # Check active tab (will fail initially)
      assert html =~ "data-active-tab=\"recorded\""
      assert has_element?(view, "[data-tab-content='recorded']")
      refute has_element?(view, "[data-tab-content='passthrough']:not(.hidden)")
    end

    @tag :skip
    test "switches to passthrough tab when clicked", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Click passthrough tab (will fail initially)
      view
      |> element("button", "Passthrough Traffic")
      |> render_click()

      # Check tab switched
      assert has_element?(view, "[data-active-tab='passthrough']")
      assert has_element?(view, "[data-tab-content='passthrough']")
      refute has_element?(view, "[data-tab-content='recorded']:not(.hidden)")
    end

    @tag :skip
    test "maintains tab state during updates", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view
      |> element("button", "Passthrough Traffic")
      |> render_click()

      # Simulate data update (will fail initially)
      send(view.pid, {:passthrough_stats_update, %{test: "data"}})

      # Tab should remain on passthrough
      assert has_element?(view, "[data-active-tab='passthrough']")
    end

    @tag :skip
    test "shows correct content for each tab", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Check recorded tab content
      assert has_element?(view, "#http-exchanges-table")

      # Switch to passthrough tab
      view
      |> element("button", "Passthrough Traffic")
      |> render_click()

      # Check passthrough tab content (will fail initially)
      assert has_element?(view, "#passthrough-stats-container")
      assert has_element?(view, "[data-stats-type='intentional']")
      assert has_element?(view, "[data-stats-type='fallback']")
      assert has_element?(view, "[data-stats-type='http']")
    end

    @tag :skip
    test "preserves filters when switching tabs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Apply filter in recorded tab
      view
      |> form("#filter-form", %{filters: %{status: "200"}})
      |> render_change()

      # Switch to passthrough tab
      view
      |> element("button", "Passthrough Traffic")
      |> render_click()

      # Switch back to recorded
      view
      |> element("button", "Recorded Traffic")
      |> render_click()

      # Filter should still be applied (will fail initially)
      assert has_element?(view, "input[name='filters[status]'][value='200']")
    end
  end

  # Helper functions
  defp create_test_user(tenant_id) do
    # This would create a test user with the given tenant_id
    # Will need to be implemented based on your user/auth system
    %{
      id: Ecto.UUID.generate(),
      email: "test@example.com",
      current_tenant_id: tenant_id
    }
  end

  defp log_in_user(conn, user) do
    # This would log in the user
    # Will need to be implemented based on your auth system
    conn
    |> Plug.Test.init_test_session(user_id: user.id)
    |> assign(:current_user, user)
  end
end
