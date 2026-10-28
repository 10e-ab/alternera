defmodule AlterneraProxy.Search.TimelineEventsContractTest do
  @moduledoc """
  Contract tests for Timeline LiveView events.

  These tests verify the event format contracts between server and client
  as defined in specs/011-add-timeline-view/contracts/timeline-events.md
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Accounts.{Tenant, User, UserTenantMembership}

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

  describe "timeline zoom out" do
    defp zoom(view, from_minutes_ago, to_minutes_ago) do
      now = DateTime.utc_now()

      render_hook(view, "timeline_zoom", %{
        "from" => DateTime.to_iso8601(DateTime.add(now, -from_minutes_ago, :minute)),
        "to" => DateTime.to_iso8601(DateTime.add(now, -to_minutes_ago, :minute))
      })

      assert_patch(view)
    end

    defp range_params(path) do
      path
      |> URI.parse()
      |> Map.get(:query)
      |> URI.decode_query()
      |> Map.take(~w[time_range date_from date_to])
    end

    test "there is nothing to zoom out of before a zoom", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      refute has_element?(view, "[data-timeline-unzoom]")
    end

    test "zoom out puts back the range the zoom left", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      zoomed = zoom(view, 30, 20)
      assert %{"time_range" => "custom"} = range_params(zoomed)
      assert has_element?(view, "[data-timeline-unzoom]")

      view |> element("[data-timeline-unzoom]") |> render_click()

      assert range_params(assert_patch(view)) == %{"time_range" => "60"}
      refute has_element?(view, "[data-timeline-unzoom]")
    end

    test "a zoom and a zoom out both run the search", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      zoom(view, 30, 20)
      # A search reloads its timeline for the new window.
      assert_push_event(view, "timeline:init", %{from: zoomed_from})

      view |> element("[data-timeline-unzoom]") |> render_click()
      assert_patch(view)
      assert_push_event(view, "timeline:init", %{from: restored_from})

      {:ok, zoomed, _} = DateTime.from_iso8601(zoomed_from)
      {:ok, restored, _} = DateTime.from_iso8601(restored_from)
      # Back on "last 60 minutes", the window starts well before the zoom did.
      assert DateTime.compare(restored, zoomed) == :lt
    end

    test "zoom outs step back one zoom at a time", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      first = range_params(zoom(view, 50, 10))
      _second = zoom(view, 40, 30)

      view |> element("[data-timeline-unzoom]") |> render_click()
      assert range_params(assert_patch(view)) == first
      assert has_element?(view, "[data-timeline-unzoom]")

      view |> element("[data-timeline-unzoom]") |> render_click()
      assert range_params(assert_patch(view)) == %{"time_range" => "60"}
      refute has_element?(view, "[data-timeline-unzoom]")
    end

    # Clear keeps the range, so the steps back from it still lead somewhere.
    test "Clear keeps the zooms", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      zoom(view, 30, 20)

      # What the search panel's Clear button sends to the page.
      send(view.pid, :clear_simple_filters)
      render(view)

      assert has_element?(view, "[data-timeline-unzoom]")
    end

    test "a range set any other way forgets the zooms", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")

      zoom(view, 30, 20)
      assert has_element?(view, "[data-timeline-unzoom]")

      render_patch(view, "/search?time_range=15")

      refute has_element?(view, "[data-timeline-unzoom]")
    end
  end

  describe "timeline has-data flag" do
    # A batch as the timeline task delivers it; a nil load_ref is accepted as
    # current, and "requests" is the page's default graph.
    defp deliver_batch(view, buckets, is_first) do
      send(
        view.pid,
        {:timeline_batch_result, {:ok, buckets, nil}, %{load_ref: nil}, is_first, "requests"}
      )

      render(view)
    end

    # The overlay and the hook both read this flag, so it has to describe the
    # load on screen. It used to be OR'd across loads: once any load had data,
    # a later one that found none still claimed data, the overlay stayed away
    # and the hook drew an empty chart under it.
    test "a new load starts from its own first batch", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/search?time_range=60")
      bucket = %{bucket_start: DateTime.utc_now() |> DateTime.add(-5, :minute), count: 3}

      deliver_batch(view, [bucket], true)
      assert has_element?(view, "#timeline-chart[data-has-data='true']")

      # Later batches of the same load keep what the first ones found.
      deliver_batch(view, [], false)
      assert has_element?(view, "#timeline-chart[data-has-data='true']")

      # The first batch of the next load does not inherit it.
      deliver_batch(view, [], true)
      assert has_element?(view, "#timeline-chart[data-has-data='false']")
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
