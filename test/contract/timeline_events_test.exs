defmodule ReactiveProxy.Search.TimelineEventsContractTest do
  @moduledoc """
  Contract tests for Timeline LiveView events.

  These tests verify the event format contracts between server and client
  as defined in specs/011-add-timeline-view/contracts/timeline-events.md
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership}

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

  describe "timeline client events" do
    test "zoom, reset-zoom and visibility hooks do not crash the view", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      now = DateTime.utc_now()

      render_hook(view, "timeline_zoom", %{
        "from" => DateTime.to_iso8601(DateTime.add(now, -10, :minute)),
        "to" => DateTime.to_iso8601(DateTime.add(now, -5, :minute))
      })

      render_hook(view, "timeline_reset_zoom", %{})
      render_hook(view, "timeline_toggle_visibility", %{"visible" => false})
      render_hook(view, "timeline_toggle_visibility", %{"visible" => true})

      assert has_element?(view, "#timeline-chart")
    end
  end

  describe "timeline hook DOM contract" do
    test "timeline chart element has required attributes", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      # Required: id, phx-hook, phx-update
      assert has_element?(view, "#timeline-chart[phx-hook=\"TimelineChart\"]")
      assert has_element?(view, "#timeline-chart[phx-update=\"ignore\"]")
    end

    # ApexCharts appends its canvas to the hook element on render and never
    # clears it first, and LiveView never removes a child of an ignored
    # element. A placeholder rendered inside the container therefore pushed
    # the chart below it, over the search form, whenever no data event
    # followed the init (a search matching nothing).
    test "the chart container has no server-rendered children", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search")

      doc = view |> render() |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query("#timeline-chart") |> LazyHTML.attribute("data-has-data") ==
               ["false"]

      assert doc |> LazyHTML.query("#timeline-chart > *") |> Enum.to_list() == []

      assert has_element?(
               view,
               "[data-timeline-empty]",
               "No data to display. Run a search to see the timeline."
             )

      refute has_element?(view, "#timeline-chart [data-timeline-empty]")
    end
  end

  # Helper functions

  defp log_in_user(conn, user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
    |> Plug.Conn.assign(:current_user, user)
  end
end
