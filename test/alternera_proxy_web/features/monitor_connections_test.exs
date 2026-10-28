defmodule AlterneraProxyWeb.Features.MonitorConnectionsTest do
  @moduledoc """
  The monitor's Connections tab, both subtabs, driven through its filter
  panel and pager the way a user does it, with the rows and the URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  The tab's filters apply on every change; there is no debounce to wait out.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias Phoenix.LiveViewTest

  @page "/monitor?monitor_tab=connections"
  @form "#conn-filter-form"
  @inbound "#connections-stream-inbound"
  @outbound "#connections-stream-outbound"
  @base_params %{
    "monitor_tab" => "connections",
    "time_range" => "60",
    "stats_collapsed" => "false",
    "monitor_filters_collapsed" => "false"
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{current_tenant_id: tenant.id, timezone: "UTC", auto_pause_on_expand: false})

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed_inbound(tenant) do
    open = create_inbound_connection(tenant, %{target_host: "api.example.test"})

    closed =
      create_inbound_connection(tenant, %{
        target_host: "api.example.test",
        close_reason: "timeout",
        disconnected_at: DateTime.utc_now()
      })

    plain =
      create_inbound_connection(tenant, %{target_host: "cdn.example.net", connection_type: "http"})

    %{open: open, closed: closed, plain: plain}
  end

  describe "inbound filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      c = seed_inbound(tenant)

      session = visit(conn, @page)
      assert inbound(session) == ids(c, [:plain, :closed, :open])

      session = within(session, @form, &fill_in(&1, "Target Host", with: "api"))
      assert inbound(session) == ids(c, [:closed, :open])
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "conn_host", "api"))

      session = within(session, @form, &select(&1, "Status", option: "Closed"))
      assert inbound(session) == ids(c, [:closed])

      session = within(session, @form, &fill_in(&1, "Close Reason", with: "timeout"))
      session = within(session, @form, &select(&1, "Type", option: "HTTPS"))

      session =
        within(session, @form, &fill_in(&1, "Connection ID", with: c.closed.connection_id))

      assert inbound(session) == ids(c, [:closed])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "conn_host" => "api",
            "conn_status" => "closed",
            "close_reason" => "timeout",
            "conn_type" => "https",
            "connection_id" => c.closed.connection_id
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant
    } do
      c = seed_inbound(tenant)

      session = visit(conn, @page <> "&conn_host=api&conn_status=active")
      assert inbound(session) == ids(c, [:open])

      session
      |> assert_has(~s(#{@form} input[name="conn_filters[host]"][value="api"]))
      |> assert_has(~s(#{@form} select[name="conn_filters[status]"] option[selected]),
        text: "Active"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tenant: tenant} do
      c = seed_inbound(tenant)

      session =
        conn
        |> visit(@page <> "&conn_host=api&conn_status=closed&close_reason=timeout")
        |> click_button(~s(#connections-tab [aria-label="Clear Filters"]), "Clear")

      assert inbound(session) == ids(c, [:plain, :closed, :open])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="conn_filters[host]"][value=""]))
    end

    # `host` and `status` are the Passthrough and HTTP tabs' keys, and every
    # tab shares the query string. Read here too, a Passthrough host filter
    # followed the user onto this tab and narrowed its list, and an HTTP status
    # of 500 counted as an active filter.
    test "the HTTP tab's filters do not follow the user here", %{conn: conn, tenant: tenant} do
      c = seed_inbound(tenant)

      session =
        conn
        |> visit("/monitor?monitor_tab=http&status=500&host=cdn")
        |> http_loaded()
        |> click_button(~s(#monitor-tabs button[phx-value-tab="connections"]), "Connections")

      assert inbound(session) == ids(c, [:plain, :closed, :open])

      assert_has(session, ~s(#{@form} select[name="conn_filters[status]"] option[selected]),
        text: "All"
      )
    end
  end

  describe "outbound subtab" do
    test "its filters narrow the rows and the subtab is in the URL", %{
      conn: conn,
      tenant: tenant
    } do
      h1 = create_outbound_connection(tenant, %{host: "api.example.test"})
      h2 = create_outbound_connection(tenant, %{host: "api.example.test", pool_type: :http2})
      cdn = create_outbound_connection(tenant, %{host: "cdn.example.net"})

      session = conn |> visit(@page) |> click_button("Outbound")
      assert outbound(session) == [cdn.id, h2.id, h1.id]

      session = within(session, @form, &fill_in(&1, "Host", with: "api"))
      session = within(session, @form, &select(&1, "Pool Type", option: "HTTP/2"))
      assert outbound(session) == [h2.id]

      filtered =
        Map.merge(@base_params, %{
          "connection_subtab" => "outbound",
          "conn_host" => "api",
          "pool_type" => "http2"
        })

      assert_url(session, "/monitor", query_params: filtered)

      reloaded = visit(conn, "/monitor?" <> URI.encode_query(filtered))
      assert outbound(reloaded) == [h2.id]
    end

    test "a live outbound connection is added only when it matches", %{
      conn: conn,
      tenant: tenant
    } do
      session = visit(conn, @page <> "&connection_subtab=outbound&conn_host=api")
      assert outbound(session) == []

      match = create_outbound_connection(tenant, %{host: "api.example.test"})
      miss = create_outbound_connection(tenant, %{host: "cdn.example.net"})

      push_live(session.view, :outbound_connections, [
        {:outbound_open, outbound_connection_broadcast_shape(miss)},
        {:outbound_open, outbound_connection_broadcast_shape(match)}
      ])

      assert outbound(session) == [match.id]
    end
  end

  describe "pagination" do
    # Twenty per page: 22 matching connections put exactly the two oldest on
    # page 2, with no gap and no overlap at the boundary.
    test "page 2 follows page 1 with no gap, survives a reload, and a filter change drops it",
         %{conn: conn, tenant: tenant} do
      matching = seed_api(tenant, 22)
      create_inbound_connection(tenant, %{target_host: "cdn.example.net"})

      newest_first = matching |> Enum.reverse() |> Enum.map(& &1.id)
      {page_one, page_two} = Enum.split(newest_first, 20)

      session = conn |> visit(@page) |> within(@form, &fill_in(&1, "Target Host", with: "api"))
      assert inbound(session) == page_one

      session = click_button(session, "Next")
      assert inbound(session) == page_two

      filtered = Map.put(@base_params, "conn_host", "api")
      paged = Map.put(filtered, "conn_page", "2")
      assert_url(session, "/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/monitor?" <> URI.encode_query(paged))
      assert inbound(reloaded) == page_two
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1 and drops the param.
      back = click_button(reloaded, "Previous")
      assert inbound(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A filter change re-queries from the top and drops it too.
      session = within(session, @form, &select(&1, "Status", option: "Active"))
      assert inbound(session) == page_one
      assert_url(session, "/monitor", query_params: Map.put(filtered, "conn_status", "active"))
    end

    test "a subtab switch drops the page", %{conn: conn, tenant: tenant} do
      seed_api(tenant, 22)
      outbound = create_outbound_connection(tenant)

      session =
        conn
        |> visit(@page <> "&conn_page=2")
        |> click_button("Outbound")

      assert outbound(session) == [outbound.id]

      assert_url(session, "/monitor",
        query_params: Map.put(@base_params, "connection_subtab", "outbound")
      )
    end

    test "Clear drops the page along with the filters", %{conn: conn, tenant: tenant} do
      seed_api(tenant, 22)

      session =
        conn
        |> visit(@page <> "&conn_host=api&conn_page=2")
        |> click_button(~s(#connections-tab [aria-label="Clear Filters"]), "Clear")

      assert length(inbound(session)) == 20
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a time range change keeps the filters and drops the page", %{
      conn: conn,
      tenant: tenant
    } do
      seed_api(tenant, 22)

      session = visit(conn, @page <> "&conn_host=api&conn_page=2")
      assert length(inbound(session)) == 2

      LiveViewTest.render_change(
        LiveViewTest.element(session.view, "#conn-time-range-filter"),
        %{"time_range" => "1440"}
      )

      assert length(inbound(session)) == 20

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"conn_host" => "api", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      matching = seed_api(tenant, 22)
      page_two = matching |> Enum.take(2) |> Enum.reverse() |> Enum.map(& &1.id)

      session = conn |> visit(@page <> "&conn_host=api&conn_page=9") |> settle_path()

      assert inbound(session) == page_two
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"conn_host" => "api", "conn_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn, tenant: tenant} do
      seed_api(tenant, 22)

      session = visit(conn, @page <> "&conn_host=api&conn_page=2")
      assert length(inbound(session)) == 2

      # A live connection arriving while on page 2 is counted, not shown, and
      # offers the way back to page 1 where it is.
      live = create_inbound_connection(tenant, %{target_host: "api.example.test"})

      push_live(session.view, :inbound_connections, [
        {:inbound_open, inbound_connection_broadcast_shape(live)}
      ])

      assert length(inbound(session)) == 2

      session = click_button(session, "Go to Page 1")

      assert hd(inbound(session)) == to_string(live.id)
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "conn_host", "api"))
    end
  end

  describe "live inbound connections" do
    test "only a live connection matching the filter is added", %{conn: conn, tenant: tenant} do
      session = visit(conn, @page <> "&conn_host=api")
      assert inbound(session) == []

      match = create_inbound_connection(tenant, %{target_host: "api.example.test"})
      miss = create_inbound_connection(tenant, %{target_host: "cdn.example.net"})

      push_live(session.view, :inbound_connections, [
        {:inbound_open, inbound_connection_broadcast_shape(miss)},
        {:inbound_open, inbound_connection_broadcast_shape(match)}
      ])

      assert inbound(session) == [to_string(match.id)]
    end
  end

  defp inbound(session), do: visible_row_ids(session, @inbound)
  defp outbound(session), do: visible_row_ids(session, @outbound)

  defp ids(connections, keys), do: Enum.map(keys, &to_string(Map.fetch!(connections, &1).id))

  # Oldest first.
  defp seed_api(tenant, count) do
    for _n <- 1..count, do: create_inbound_connection(tenant, %{target_host: "api.example.test"})
  end

  # The HTTP tab reads its first page in a task; leaving the tab before it
  # lands kills the task mid-query, which takes the test's sandboxed
  # connection with it. Wait for it before switching away.
  defp http_loaded(%PhoenixTest.Live{view: view} = session) do
    Phoenix.LiveViewTest.render_async(view, 5_000)
    session
  end
end
