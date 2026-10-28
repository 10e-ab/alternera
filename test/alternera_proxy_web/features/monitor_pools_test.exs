defmodule AlterneraProxyWeb.Features.MonitorPoolsTest do
  @moduledoc """
  The Metrics tab's Pools by Host table, driven through its search box,
  sortable headers and pager the way a user does it, with the rows and the
  URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  The table lists this node's live upstream pools, so the tests open real
  (idle, never dialled) HTTP/1.1 pools for the tenant rather than hand the
  tab a payload: the tab also takes a live `:pool_stats` tick every 5s, read
  from the same registries, and a hand-made payload would be replaced by
  whatever that tick found. Each pool on a host is keyed apart by a client
  identity fingerprint, so a host can hold any number of them.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.H1ConnectionPool

  @page "/monitor?monitor_tab=metrics"
  @search_form "#metrics-host-search-form"
  @table "#pools-by-host-table"
  @base_params %{
    "monitor_tab" => "metrics",
    "time_range" => "60",
    "stats_collapsed" => "false",
    "monitor_filters_collapsed" => "false"
  }
  @by_host %{"pools_sort" => "host", "pools_sort_dir" => "asc"}
  # The sortable headers. The cells under them carry the same `data-col-id`.
  @host_header ~s(#resizable-table-pools-by-host-table [data-col-id="host"][role="button"])
  @total_header ~s(#resizable-table-pools-by-host-table [data-col-id="total"][role="button"])

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{current_tenant_id: tenant.id, timezone: "UTC", auto_pause_on_expand: false})

    on_exit(fn -> H1ConnectionPool.stop_tenant(tenant.id) end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Most pools first, so the rows read back as `[:api, :cdn, :zeta]`.
  defp seed(tenant) do
    open_pools(tenant, "api.example.test", 443, 3)
    open_pools(tenant, "cdn.example.net", 80, 2)
    open_pools(tenant, "zeta.example.org", 8080, 1)

    %{api: "api.example.test:443", cdn: "cdn.example.net:80", zeta: "zeta.example.org:8080"}
  end

  describe "host search" do
    test "narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      p = seed(tenant)

      session = visit(conn, @page)
      assert rows(session) == ids(p, [:api, :cdn, :zeta])

      session = within(session, @search_form, &fill_in(&1, "Search hosts", with: "cdn"))
      assert rows(session) == ids(p, [:cdn])
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "pools_host", "cdn"))

      session = within(session, @search_form, &fill_in(&1, "Search hosts", with: ""))
      assert rows(session) == ids(p, [:api, :cdn, :zeta])
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a deep link shows the same rows and fills the box in", %{conn: conn, tenant: tenant} do
      p = seed(tenant)

      session = visit(conn, @page <> "&pools_host=example.org")
      assert rows(session) == ids(p, [:zeta])
      assert_has(session, ~s(#{@search_form} input[name="host_search"][value="example.org"]))
    end
  end

  describe "sorting" do
    test "a header click sorts, and the sort outlives a search change and a reload", %{
      conn: conn,
      tenant: tenant
    } do
      p = seed(tenant)

      session = conn |> visit(@page) |> click_button(@host_header, "Host")
      assert rows(session) == ids(p, [:api, :cdn, :zeta])

      by_host = Map.merge(@base_params, @by_host)
      assert_url(session, "/monitor", query_params: by_host)

      session = click_button(session, @host_header, "Host")
      assert rows(session) == ids(p, [:zeta, :cdn, :api])

      by_host_desc = Map.put(by_host, "pools_sort_dir", "desc")
      assert_url(session, "/monitor", query_params: by_host_desc)

      session = within(session, @search_form, &fill_in(&1, "Search hosts", with: "example"))
      assert rows(session) == ids(p, [:zeta, :cdn, :api])

      assert_url(session, "/monitor",
        query_params: Map.put(by_host_desc, "pools_host", "example")
      )

      reloaded = visit(conn, "/monitor?" <> URI.encode_query(by_host_desc))
      assert rows(reloaded) == ids(p, [:zeta, :cdn, :api])
    end

    test "the default sort stays out of the URL", %{conn: conn, tenant: tenant} do
      p = seed(tenant)

      session =
        conn |> visit(@page) |> click_button(@total_header, "Total")

      assert rows(session) == ids(p, [:zeta, :cdn, :api])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{"pools_sort" => "total_pools", "pools_sort_dir" => "asc"})
      )

      session = click_button(session, @total_header, "Total")
      assert rows(session) == ids(p, [:api, :cdn, :zeta])
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "the sort is read back on returning to the tab", %{conn: conn, tenant: tenant} do
      p = seed(tenant)

      session =
        conn
        |> visit(@page <> "&pools_sort=host&pools_sort_dir=desc")
        |> click_button(~s(#monitor-tabs button[phx-value-tab="http"]), "HTTP")
        |> http_loaded()
        |> click_button(~s(#monitor-tabs button[phx-value-tab="metrics"]), "Metrics")

      assert rows(session) == ids(p, [:zeta, :cdn, :api])
    end
  end

  describe "pagination" do
    # Ten per page, by host: `pool-01` to `pool-10`, then `pool-11` and
    # `pool-12`. The search keeps the unrelated host off both pages.
    test "page 2 survives a reload, and a search change drops it", %{
      conn: conn,
      tenant: tenant
    } do
      {page_one, page_two} = seed_numbered(tenant)

      session =
        conn
        |> visit(@page <> "&" <> URI.encode_query(@by_host))
        |> within(@search_form, &fill_in(&1, "Search hosts", with: "pool-"))

      assert rows(session) == page_one

      session = click_button(session, "Next")
      assert rows(session) == page_two

      filtered = @base_params |> Map.merge(@by_host) |> Map.put("pools_host", "pool-")
      paged = Map.put(filtered, "pools_page", "2")
      assert_url(session, "/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/monitor?" <> URI.encode_query(paged))
      assert rows(reloaded) == page_two
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1 and drops the param.
      back = click_button(reloaded, "Previous")
      assert rows(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A search change starts over from the top and drops it too. This one
      # still spans two pages, so a page kept past it would show.
      session =
        within(session, @search_form, &fill_in(&1, "Search hosts", with: "example.test"))

      assert rows(session) == page_one

      assert_url(session, "/monitor",
        query_params: Map.put(filtered, "pools_host", "example.test")
      )
    end

    test "a sort change drops the page", %{conn: conn, tenant: tenant} do
      {_page_one, _page_two} = seed_numbered(tenant)

      session =
        conn
        |> visit(@page <> "&pools_host=pool-&pools_page=2&" <> URI.encode_query(@by_host))
        |> click_button(@host_header, "Host")

      assert hd(rows(session)) == "pool-12.example.test:80"
      assert length(rows(session)) == 10

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "pools_host" => "pool-",
            "pools_sort" => "host",
            "pools_sort_dir" => "desc"
          })
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      {_page_one, page_two} = seed_numbered(tenant)

      params = Map.merge(@by_host, %{"pools_host" => "pool-", "pools_page" => "9"})
      session = conn |> visit(@page <> "&" <> URI.encode_query(params)) |> settle_path()

      assert rows(session) == page_two

      assert_url(session, "/monitor",
        query_params:
          @base_params
          |> Map.merge(@by_host)
          |> Map.merge(%{"pools_host" => "pool-", "pools_page" => "2"})
      )
    end
  end

  describe "live pools" do
    # The rows are this node's live registries: Refresh reads them again, and
    # a pool opened since the page loaded joins within the current search.
    test "Refresh picks up a pool opened since, within the search", %{
      conn: conn,
      tenant: tenant
    } do
      p = seed(tenant)

      session = visit(conn, @page <> "&pools_host=example.net")
      assert rows(session) == ids(p, [:cdn])

      open_pools(tenant, "late.example.net", 80, 5)
      open_pools(tenant, "late.example.com", 80, 5)

      session = click_button(session, "Refresh")
      assert rows(session) == ["late.example.net:80", "cdn.example.net:80"]
      # Nothing the URL holds changed, so Refresh does not patch it.
      assert_url(session, "/monitor",
        query_params: %{"monitor_tab" => "metrics", "pools_host" => "example.net"}
      )
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(pools, keys), do: Enum.map(keys, &Map.fetch!(pools, &1))

  # `count` pools for one host and port, keyed apart by a client identity
  # fingerprint. Acquiring spawns the pool without dialling.
  defp open_pools(tenant, host, port, count) do
    for n <- 1..count do
      {:ok, _pid} =
        H1ConnectionPool.acquire(tenant.id, host, port, :http,
          size: 1,
          client_identity_fp: "fp-#{n}"
        )
    end

    :ok
  end

  # Twelve `pool-NN` hosts and one that no search below matches. Returns the
  # "pool-" search's two pages, by host.
  defp seed_numbered(tenant) do
    open_pools(tenant, "other.example.net", 80, 1)

    hosts =
      for n <- 1..12 do
        host = "pool-#{String.pad_leading(to_string(n), 2, "0")}.example.test"
        open_pools(tenant, host, 80, 1)
        host <> ":80"
      end

    Enum.split(hosts, 10)
  end

  # The HTTP tab reads its first page in a task; leaving the tab before it
  # lands kills the task mid-query, which takes the test's sandboxed
  # connection with it. Wait for it before switching away.
  defp http_loaded(%PhoenixTest.Live{view: view} = session) do
    Phoenix.LiveViewTest.render_async(view, 5_000)
    session
  end
end
