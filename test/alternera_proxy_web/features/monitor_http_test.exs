defmodule AlterneraProxyWeb.Features.MonitorHttpTest do
  @moduledoc """
  The monitor's HTTP tab, driven through its filter panel and pager the way a
  user does it, with the rows and the URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  Text filters are debounced server-side for 300 ms; `settle_filters/2`
  waits the reload out before rows are read.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import Phoenix.LiveViewTest, only: [has_element?: 2, render_async: 2]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @page "/monitor?monitor_tab=http"
  @form "#filter-form"
  @table "#http-exchanges-stream"
  @base_params %{
    "monitor_tab" => "http",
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
  defp seed(tenant) do
    v1 = create_http_exchange(tenant, %{url: "https://orders.example.test/v1"})

    v2 =
      create_http_exchange(tenant, %{
        url: "https://orders.example.test/v2",
        upstream_protocol: "HTTP/2"
      })

    billing =
      create_http_exchange(tenant, %{
        url: "https://billing.example.net/invoices",
        upstream_protocol: "HTTP/2"
      })

    %{v1: v1, v2: v2, billing: billing}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      e = seed(tenant)

      session = visit_loaded(conn, @page)
      assert rows(session) == ids(e, [:billing, :v2, :v1])

      session = session |> within(@form, &fill_in(&1, "URL", with: "orders")) |> settle()
      assert rows(session) == ids(e, [:v2, :v1])
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "url", "orders"))

      session = within(session, @form, &select(&1, "Protocol (Server)", option: "HTTP/2"))
      assert rows(session) == ids(e, [:v2])

      session =
        session
        |> within(@form, &fill_in(&1, "Exchange ID", with: e.v1.id))
        |> settle()

      assert rows(session) == []

      session = session |> within(@form, &fill_in(&1, "Exchange ID", with: e.v2.id)) |> settle()
      assert rows(session) == ids(e, [:v2])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{"url" => "orders", "protocol" => "http2", "id" => e.v2.id})
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant
    } do
      e = seed(tenant)

      session = visit_loaded(conn, @page <> "&url=orders&protocol=http2")
      assert rows(session) == ids(e, [:v2])

      session
      |> assert_has(~s(#{@form} input[name="filters[url]"][value="orders"]))
      |> assert_has(~s(#{@form} select[name="filters[protocol]"] option[selected]),
        text: "HTTP/2"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tenant: tenant} do
      e = seed(tenant)

      session =
        conn
        |> visit_loaded(@page <> "&url=orders&protocol=http2")
        |> click_button(~s(#http-tab [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(e, [:billing, :v2, :v1])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="filters[url]"][value=""]))
    end
  end

  describe "pagination" do
    # Twenty per page: 22 matching rows put exactly the two oldest on page 2.
    # The list reads a 21st row to learn whether a next page exists, and once
    # counted that sentinel into the offset, which started page 2 one row late
    # and dropped the 21st-newest row from both pages.
    test "page 2 follows page 1 with no gap, survives a reload, and a filter change drops it",
         %{conn: conn, tenant: tenant} do
      matching = seed_orders(tenant, 22)
      create_http_exchange(tenant, %{url: "https://billing.example.net/late"})

      newest_first = matching |> Enum.reverse() |> Enum.map(& &1.id)
      {page_one, page_two} = Enum.split(newest_first, 20)

      session = conn |> visit_loaded(@page) |> within(@form, &fill_in(&1, "URL", with: "orders"))
      session = settle(session)
      assert rows(session) == page_one

      session = click_button(session, "Next")
      assert rows(session) == page_two

      filtered = Map.put(@base_params, "url", "orders")
      paged = Map.put(filtered, "http_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="filters[url]"][value="orders"]))
      |> assert_url("/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit_loaded(conn, "/monitor?" <> URI.encode_query(paged))
      assert rows(reloaded) == page_two
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1 and drops the param.
      back = click_button(reloaded, "Previous")
      assert rows(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A filter change re-queries from the top and drops it too.
      session = within(session, @form, &select(&1, "Protocol (Server)", option: "HTTP/1.x"))
      assert rows(session) == page_one

      assert_url(session, "/monitor", query_params: Map.put(filtered, "protocol", "http1"))
    end

    test "Clear drops the page along with the filters", %{conn: conn, tenant: tenant} do
      seed_orders(tenant, 22)

      session =
        conn
        |> visit_loaded(@page <> "&url=orders&http_page=2")
        |> click_button(~s(#http-tab [aria-label="Clear Filters"]), "Clear")

      assert length(rows(session)) == 20
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a time range change keeps the filters and drops the page", %{
      conn: conn,
      tenant: tenant
    } do
      seed_orders(tenant, 22)

      session = visit_loaded(conn, @page <> "&url=orders&http_page=2")
      assert length(rows(session)) == 2

      Phoenix.LiveViewTest.render_change(
        Phoenix.LiveViewTest.element(session.view, "#time-range-filter"),
        %{"time_range" => "1440"}
      )

      assert length(rows(session)) == 20

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"url" => "orders", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      matching = seed_orders(tenant, 22)
      page_two = matching |> Enum.take(2) |> Enum.reverse() |> Enum.map(& &1.id)

      session = conn |> visit_loaded(@page <> "&url=orders&http_page=9") |> settle_path()

      assert rows(session) == page_two
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"url" => "orders", "http_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn, tenant: tenant} do
      seed_orders(tenant, 22)

      session = visit_loaded(conn, @page <> "&url=orders&http_page=2")
      assert length(rows(session)) == 2

      # A live row arriving while on page 2 is counted, not shown, and offers
      # the way back to page 1 where it is.
      live = create_http_exchange(tenant, %{url: "https://orders.example.test/live"})
      push_live(session.view, :http_exchanges, [{:new_exchange, broadcast_shape(live)}])
      assert length(rows(session)) == 2

      session = click_button(session, "Go to Page 1")

      assert hd(rows(session)) == live.id
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "url", "orders"))
    end
  end

  describe "arriving from a connection" do
    # "HTTP Traffic" on a connection opens this tab under a new filter, so a
    # page left in the URL from an earlier visit must not carry over.
    test "HTTP Traffic starts on page 1", %{conn: conn, tenant: tenant} do
      connection = create_inbound_connection(tenant)

      for n <- 1..22 do
        create_http_exchange(tenant, %{
          url: "https://orders.example.test/#{n}",
          inbound_connection_id: connection.id
        })
      end

      session =
        conn
        |> visit_loaded(
          "/monitor?monitor_tab=connections&connection_subtab=inbound&http_page=2&connections_expanded=" <>
            connection.id
        )
        |> click_button("HTTP Traffic")
        |> loaded()

      # The connection's expanded row stays in the URL for the way back.
      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "connection_id" => connection.id,
            "connections_expanded" => ExpansionIds.to_param(MapSet.new([connection.id]))
          })
      )

      assert length(rows(session)) == 20
    end
  end

  describe "live exchanges" do
    test "only a live exchange matching the filter is added", %{conn: conn, tenant: tenant} do
      session = visit_loaded(conn, @page <> "&url=orders")
      assert rows(session) == []

      match = create_http_exchange(tenant, %{url: "https://orders.example.test/live"})
      miss = create_http_exchange(tenant, %{url: "https://billing.example.net/live"})

      push_live(session.view, :http_exchanges, [
        {:new_exchange, broadcast_shape(miss)},
        {:new_exchange, broadcast_shape(match)}
      ])

      assert rows(session) == [match.id]
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(exchanges, keys), do: Enum.map(keys, &Map.fetch!(exchanges, &1).id)

  # Oldest first.
  defp seed_orders(tenant, count) do
    for n <- 1..count,
        do: create_http_exchange(tenant, %{url: "https://orders.example.test/#{n}"})
  end

  # The monitor reads its first page in a task on the connected mount
  # (`HttpTab.start_initial_load/1`), so a fresh visit waits for it before
  # reading rows.
  defp visit_loaded(conn, path), do: conn |> visit(path) |> loaded()

  defp loaded(%PhoenixTest.Live{view: view} = session) do
    render_async(view, 5_000)
    session
  end

  # Waits out the text-filter debounce, then settles the URL.
  defp settle(%PhoenixTest.Live{view: view} = session) do
    settle_filters(view)
    refute has_element?(view, "#http-tab[data-loading]")
    settle_path(session)
  end
end
