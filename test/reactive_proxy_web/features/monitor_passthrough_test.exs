defmodule ReactiveProxyWeb.Features.MonitorPassthroughTest do
  @moduledoc """
  The monitor's Passthrough tab, driven through its filter panel, sortable
  headers and pager the way a user does it, with the rows and the URL read
  back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  The host list is an in-memory aggregate, not recorded rows: hosts are
  seeded through `PassthroughStatsCollector`, with a distinct connection count
  each so the default sort (most connections first) has one right answer.
  """

  use ReactiveProxyWeb.FeatureCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  @page "/monitor?monitor_tab=passthrough"
  @form "#passthrough-hosts-filter-form"
  @table "#passthrough-hosts-table"
  @base_params %{
    "monitor_tab" => "passthrough",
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

  # Most connections first, so the rows read back as `[:api, :cdn, :limited]`.
  # `limited` is plain-HTTP traffic that was rate limited: requests, no
  # connections.
  defp seed(tenant) do
    seed_hosts(tenant, [{"api.example.test", 3}, {"cdn.example.net", 2}])

    PassthroughStatsCollector.record_passthrough_request(tenant.id, %{
      type: :http_passthrough,
      host: "limited.example.org",
      reason: "rate_limited_http"
    })

    PassthroughStatsCollector.get_current_stats(tenant.id)

    %{
      api: "host-api.example.test",
      cdn: "host-cdn.example.net",
      limited: "host-limited.example.org"
    }
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      h = seed(tenant)

      session = visit(conn, @page)
      assert rows(session) == ids(h, [:api, :cdn, :limited])

      session = within(session, @form, &select(&1, "Reason", option: "Rate Limited"))
      assert rows(session) == ids(h, [:limited])

      assert_url(session, "/monitor",
        query_params: Map.put(@base_params, "pt_reason", "rate_limited_http")
      )

      session = within(session, @form, &select(&1, "Reason", option: "Normal"))
      assert rows(session) == ids(h, [:api, :cdn])

      session = within(session, @form, &select(&1, "Type", option: "HTTPS"))
      assert rows(session) == ids(h, [:api, :cdn])

      session = within(session, @form, &fill_in(&1, "Host", with: "cdn"))
      assert rows(session) == ids(h, [:cdn])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "pt_host" => "cdn",
            "pt_type" => "https",
            "pt_reason" => "normal"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant
    } do
      h = seed(tenant)

      session = visit(conn, @page <> "&pt_host=example&pt_type=http")
      assert rows(session) == ids(h, [:limited])

      session
      |> assert_has(~s(#{@form} input[name="host_filter"][value="example"]))
      |> assert_has(~s(#{@form} select[name="protocol_filter"] option[selected]), text: "HTTP")
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tenant: tenant} do
      h = seed(tenant)

      session =
        conn
        |> visit(@page <> "&pt_host=api&pt_type=https&pt_reason=normal")
        |> within(@form, &click_button(&1, "Clear"))

      assert rows(session) == ids(h, [:api, :cdn, :limited])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="host_filter"][value=""]))
    end

    # The button only counted the Host and Type filters, so a Reason on its
    # own left it disabled with the list still filtered.
    test "Clear is offered for a Reason on its own", %{conn: conn, tenant: tenant} do
      h = seed(tenant)

      session = visit(conn, @page <> "&pt_reason=rate_limited_http")
      assert rows(session) == ids(h, [:limited])

      session = within(session, @form, &click_button(&1, "Clear"))
      assert rows(session) == ids(h, [:api, :cdn, :limited])
      assert_url(session, "/monitor", query_params: @base_params)
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a filter change and a reload", %{
      conn: conn,
      tenant: tenant
    } do
      h = seed(tenant)

      session = conn |> visit(@page) |> click_button(~s([data-col-id="host"]), "Host")
      assert rows(session) == ids(h, [:api, :cdn, :limited])

      by_name = Map.merge(@base_params, %{"pt_sort" => "name", "pt_sort_dir" => "asc"})
      assert_url(session, "/monitor", query_params: by_name)

      session = click_button(session, ~s([data-col-id="host"]), "Host")
      assert rows(session) == ids(h, [:limited, :cdn, :api])

      by_name_desc = Map.put(by_name, "pt_sort_dir", "desc")
      assert_url(session, "/monitor", query_params: by_name_desc)

      session = within(session, @form, &select(&1, "Type", option: "HTTPS"))
      assert rows(session) == ids(h, [:cdn, :api])

      assert_url(session, "/monitor", query_params: Map.put(by_name_desc, "pt_type", "https"))

      reloaded = visit(conn, "/monitor?" <> URI.encode_query(by_name_desc))
      assert rows(reloaded) == ids(h, [:limited, :cdn, :api])
    end

    test "the default sort stays out of the URL", %{conn: conn, tenant: tenant} do
      h = seed(tenant)

      session =
        conn
        |> visit(@page)
        |> click_button(~s([data-col-id="connections"]), "Connections")

      assert rows(session) == ids(h, [:limited, :cdn, :api])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{"pt_sort" => "connection_count", "pt_sort_dir" => "asc"})
      )

      session = click_button(session, ~s([data-col-id="connections"]), "Connections")
      assert rows(session) == ids(h, [:api, :cdn, :limited])
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "the sort is read back on returning to the tab", %{conn: conn, tenant: tenant} do
      h = seed(tenant)

      session =
        conn
        |> visit(@page <> "&pt_sort=name&pt_sort_dir=desc")
        |> click_button(~s(#monitor-tabs button[phx-value-tab="http"]), "HTTP")
        |> click_button(~s(#monitor-tabs button[phx-value-tab="passthrough"]), "Passthrough")

      assert rows(session) == ids(h, [:limited, :cdn, :api])
    end
  end

  describe "pagination" do
    # Twenty per page, most connections first: `orders-22` down to `orders-03`
    # on page 1, then `orders-02` and `orders-01`. The billing host has the
    # most connections of all and matches no Host filter below.
    test "page 2 survives a reload, and a filter change drops it", %{
      conn: conn,
      tenant: tenant
    } do
      {page_one, page_two} = seed_orders(tenant)

      session = conn |> visit(@page) |> within(@form, &fill_in(&1, "Host", with: "orders"))
      assert rows(session) == page_one

      session = click_page(session, 2)
      assert rows(session) == page_two

      filtered = Map.put(@base_params, "pt_host", "orders")
      paged = Map.put(filtered, "pt_page", "2")
      assert_url(session, "/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/monitor?" <> URI.encode_query(paged))
      assert rows(reloaded) == page_two

      # Back to page 1 drops the param.
      back = click_page(reloaded, 1)
      assert rows(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A filter change starts over from the top and drops it too.
      session = within(session, @form, &select(&1, "Type", option: "HTTPS"))
      assert rows(session) == page_one
      assert_url(session, "/monitor", query_params: Map.put(filtered, "pt_type", "https"))
    end

    test "a sort change drops the page", %{conn: conn, tenant: tenant} do
      seed_orders(tenant)

      session =
        conn
        |> visit(@page <> "&pt_host=orders&pt_page=2")
        |> click_button(~s([data-col-id="host"]), "Host")

      assert length(rows(session)) == 20
      assert hd(rows(session)) == "host-orders-01.example.test"

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "pt_host" => "orders",
            "pt_sort" => "name",
            "pt_sort_dir" => "asc"
          })
      )
    end

    test "Clear drops the page along with the filters", %{conn: conn, tenant: tenant} do
      seed_orders(tenant)

      session =
        conn
        |> visit(@page <> "&pt_host=orders&pt_page=2")
        |> within(@form, &click_button(&1, "Clear"))

      assert length(rows(session)) == 20
      assert hd(rows(session)) == "host-billing.example.net"
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a time range change keeps the filters and drops the page", %{
      conn: conn,
      tenant: tenant
    } do
      {page_one, page_two} = seed_orders(tenant)

      session = visit(conn, @page <> "&pt_host=orders&pt_page=2")
      assert rows(session) == page_two

      Phoenix.LiveViewTest.render_change(
        Phoenix.LiveViewTest.element(session.view, "#time-range"),
        %{"time_range" => "1440"}
      )

      assert rows(session) == page_one

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"pt_host" => "orders", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      {_page_one, page_two} = seed_orders(tenant)

      session = conn |> visit(@page <> "&pt_host=orders&pt_page=9") |> settle_path()
      assert rows(session) == page_two

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"pt_host" => "orders", "pt_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn, tenant: tenant} do
      {_page_one, page_two} = seed_orders(tenant)

      session = visit(conn, @page <> "&pt_host=orders&pt_page=2")
      assert rows(session) == page_two

      # A live host arriving while on page 2 is counted, not shown, and
      # offers the way back to page 1.
      push_live(session.view, :passthrough_stats, [host_update("orders-new.example.test")])
      assert rows(session) == page_two

      session = click_button(session, "Go to Page 1")
      assert length(rows(session)) == 20
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "pt_host", "orders"))
    end
  end

  describe "live hosts" do
    test "only a live host matching the filter is added", %{conn: conn, tenant: tenant} do
      session = visit(conn, @page <> "&pt_host=orders")
      assert rows(session) == []

      # The update only prompts a reload; the rows come from the collector.
      seed_hosts(tenant, [{"billing.example.net", 1}, {"orders.example.test", 1}])

      push_live(session.view, :passthrough_stats, [
        host_update("billing.example.net"),
        host_update("orders.example.test")
      ])

      assert rows(session) == ["host-orders.example.test"]
    end
  end

  describe "the HTTP tab's filters" do
    # Every monitor tab shares one query string. This tab wrote its Type
    # filter as `protocol` and its host as `host`, and read them back on
    # entry: the HTTP tab's Protocol (Server) filter arrived here as a Type
    # no option matches, and any filter change here wrote `protocol` back
    # empty, so the HTTP tab lost its filter on the way back.
    test "do not follow the user here, and survive a filter change here", %{
      conn: conn,
      tenant: tenant
    } do
      seed_hosts(tenant, [{"api.example.test", 2}, {"cdn.example.net", 1}])

      session =
        conn
        |> visit("/monitor?monitor_tab=http&protocol=http2")
        |> click_button(~s(#monitor-tabs button[phx-value-tab="passthrough"]), "Passthrough")

      assert rows(session) == ["host-api.example.test", "host-cdn.example.net"]

      assert_has(session, ~s(#{@form} select[name="protocol_filter"] option[selected]),
        text: "All"
      )

      session = within(session, @form, &fill_in(&1, "Host", with: "api"))
      assert rows(session) == ["host-api.example.test"]

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"protocol" => "http2", "pt_host" => "api"})
      )
    end

    test "this tab's Type filter does not follow the user to the HTTP tab", %{conn: conn} do
      session =
        conn
        |> visit(@page)
        |> within(@form, &select(&1, "Type", option: "HTTPS"))

      assert_url(session, "/monitor", query_params: Map.put(@base_params, "pt_type", "https"))

      session =
        click_button(session, ~s(#monitor-tabs button[phx-value-tab="http"]), "HTTP")

      assert_has(session, ~s(select[name="filters[protocol]"] option[selected]), text: "All")
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(hosts, keys), do: Enum.map(keys, &Map.fetch!(hosts, &1))

  defp click_page(session, page) do
    click_button(
      session,
      ~s(nav[aria-label="Pagination"] button[phx-value-page="#{page}"]),
      to_string(page)
    )
  end

  # Twenty-two `orders-NN` hosts with NN connections each, and a billing host
  # with more than any of them. Returns the Host filter "orders"'s two pages.
  defp seed_orders(tenant) do
    orders =
      for n <- 1..22, do: {"orders-#{String.pad_leading(to_string(n), 2, "0")}.example.test", n}

    seed_hosts(tenant, [{"billing.example.net", 30} | orders])

    orders
    |> Enum.reverse()
    |> Enum.map(fn {host, _connections} -> "host-" <> host end)
    |> Enum.split(20)
  end

  defp host_update(host) do
    {:passthrough_host_update,
     %{
       host: host,
       stats_type: :https_passthrough,
       timestamp: DateTime.utc_now(),
       metrics: %{connection_count: 1, request_count: 0, bytes_sent: 10, bytes_received: 20}
     }}
  end

  # `{host, connections}` pairs. Each connection is one recorded passthrough
  # request; the call at the end waits for the collector's casts to land.
  defp seed_hosts(tenant, hosts, type \\ :https_passthrough) do
    for {host, connections} <- hosts, _n <- 1..connections do
      PassthroughStatsCollector.record_passthrough_request(tenant.id, %{type: type, host: host})
    end

    PassthroughStatsCollector.get_current_stats(tenant.id)
    :ok
  end
end
