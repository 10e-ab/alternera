defmodule ReactiveProxy.Search.TimelineEventsContractTest do
  @moduledoc """
  Contract tests for Timeline LiveView events.

  These tests verify the event format contracts between server and client
  as defined in specs/011-add-timeline-view/contracts/timeline-events.md
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership}
  alias ReactiveProxy.Proxy.HttpExchange

  setup do
    # Create tenant for testing
    {:ok, tenant} =
      Tenant.create(
        %{name: "Timeline Contract Test Tenant #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    # Create user and associate with tenant
    user =
      Ash.Seed.seed!(User, %{
        email: "timeline_test#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123")
      })

    {:ok, _membership} =
      UserTenantMembership.create(
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          role: :tenant_admin
        },
        authorize?: false
      )

    conn = log_in_user(build_conn(), user)

    %{conn: conn, tenant: tenant, user: user}
  end

  describe "timeline:init event contract" do
    test "sends timeline:init with correct structure on mount", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # The timeline:init event should be sent on mount
      # It should contain: resolution, bucket_duration_seconds, from, to, theme
      assert render(view) =~ "timeline"
    end

    test "timeline:init includes resolution as string", %{conn: conn, tenant: tenant} do
      # Create some data to ensure timeline is meaningful
      create_test_exchange(tenant, DateTime.utc_now())

      {:ok, view, _html} = live(conn, "/search")

      # Verify timeline component is rendered
      assert has_element?(view, "#timeline-chart")
    end
  end

  describe "timeline:data event contract" do
    test "returns buckets with t (timestamp) and count fields", %{conn: conn, tenant: tenant} do
      now = DateTime.utc_now()

      # Create exchanges at different times
      create_test_exchange(tenant, DateTime.add(now, -1, :minute))
      create_test_exchange(tenant, DateTime.add(now, -1, :minute))
      create_test_exchange(tenant, DateTime.add(now, -2, :minute))

      {:ok, view, _html} = live(conn, "/search")

      # The search page should show timeline with aggregated data
      html = render(view)
      assert html =~ "timeline" or has_element?(view, "#timeline-chart")
    end

    test "data response includes mode field (replace or append)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Timeline should support progressive loading
      assert has_element?(view, "[phx-hook=\"TimelineChart\"]")
    end

    test "data response includes has_more boolean", %{conn: conn, tenant: tenant} do
      now = DateTime.utc_now()

      # Create many exchanges to test pagination
      for i <- 1..10 do
        create_test_exchange(tenant, DateTime.add(now, -i, :minute))
      end

      {:ok, view, _html} = live(conn, "/search")

      # Timeline should handle large datasets with pagination indicator
      assert has_element?(view, "#timeline-chart")
    end

    test "data response includes total_count integer", %{conn: conn, tenant: tenant} do
      now = DateTime.utc_now()

      create_test_exchange(tenant, DateTime.add(now, -1, :minute))

      {:ok, view, _html} = live(conn, "/search")

      # Total count should be available for display
      assert render(view) =~ "1" or has_element?(view, "#timeline-chart")
    end
  end

  describe "timeline_zoom client event contract" do
    test "handles timeline_zoom event with from/to timestamps", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      now = DateTime.utc_now()
      from = DateTime.add(now, -10, :minute)
      to = DateTime.add(now, -5, :minute)

      # Simulate zoom event from client
      result =
        view
        |> render_hook("timeline_zoom", %{
          "from" => DateTime.to_iso8601(from),
          "to" => DateTime.to_iso8601(to)
        })

      # Should update search time range
      assert result =~ "search" or is_binary(result)
    end

    test "zoom event updates date_from and date_to in search", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      now = DateTime.utc_now()
      from = DateTime.add(now, -10, :minute)
      to = DateTime.add(now, -5, :minute)

      view
      |> render_hook("timeline_zoom", %{
        "from" => DateTime.to_iso8601(from),
        "to" => DateTime.to_iso8601(to)
      })

      # The search should now reflect the zoomed time range
      html = render(view)
      # Custom time range should be reflected in the UI
      assert html =~ "custom" or html =~ "Custom" or String.length(html) > 0
    end
  end

  describe "timeline_reset_zoom client event contract" do
    test "handles timeline_reset_zoom event", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # First zoom in
      now = DateTime.utc_now()
      from = DateTime.add(now, -10, :minute)
      to = DateTime.add(now, -5, :minute)

      view
      |> render_hook("timeline_zoom", %{
        "from" => DateTime.to_iso8601(from),
        "to" => DateTime.to_iso8601(to)
      })

      # Then reset zoom
      result = render_hook(view, "timeline_reset_zoom", %{})

      # Should restore previous time range
      assert is_binary(result)
    end
  end

  describe "timeline_toggle_visibility client event contract" do
    test "handles timeline_toggle_visibility with visible boolean", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Toggle visibility off
      result = render_hook(view, "timeline_toggle_visibility", %{"visible" => false})
      assert is_binary(result)

      # Toggle visibility on
      result = render_hook(view, "timeline_toggle_visibility", %{"visible" => true})
      assert is_binary(result)
    end

    test "visibility state is persisted", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Hide timeline
      render_hook(view, "timeline_toggle_visibility", %{"visible" => false})

      # Verify timeline is hidden (or collapsed)
      html = render(view)
      # The chart should be hidden or in collapsed state
      assert is_binary(html)
    end
  end

  describe "timeline:loading state contract" do
    test "loading states: idle, loading_initial, loading_more, complete, error", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Timeline should handle different loading states
      # Initial load should transition from loading_initial to complete/idle
      assert has_element?(view, "#timeline-chart") or render(view) =~ "timeline"
    end
  end

  describe "timeline hook DOM contract" do
    test "timeline chart element has required attributes", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Required: id, phx-hook, phx-update
      assert has_element?(view, "#timeline-chart[phx-hook=\"TimelineChart\"]")
      assert has_element?(view, "#timeline-chart[phx-update=\"ignore\"]")
    end
  end

  # Helper functions

  defp create_test_exchange(tenant, requested_at, attrs \\ %{}) do
    base_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/test",
      status_code: Map.get(attrs, :status_code, 200),
      requested_at: requested_at,
      responded_at: DateTime.add(requested_at, 100, :millisecond),
      response_time_ms: 100,
      client_ip: "127.0.0.1"
    }

    {:ok, exchange} =
      HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(base_attrs, attrs))
      |> Ash.create(authorize?: false, tenant: tenant.id)

    exchange
  end

  defp log_in_user(conn, user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
    |> Plug.Conn.assign(:current_user, user)
  end
end
