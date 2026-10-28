defmodule AlterneraProxyWeb.ProxyMonitor.ConnectionsTabFilterOracleTest do
  @moduledoc """
  The connections tab writes every filter twice: as an Ecto query
  (`apply_inbound_filters/2`) for the rows it lists, and as a predicate
  (`connection_passes_filters?/3`) for connections arriving live. When the
  two drift the table shows one set of rows until the next reload and a
  different set afterwards.

  The predicate is private, so this compares the rows a cold `live/2`
  renders against the rows left after the same connections are pushed at a
  mounted view as `:inbound_open` events.

  Covers the inbound subtab. Outbound shares `maybe_filter_host/3`,
  `maybe_filter_status/2`, `maybe_filter_close_reason/2` and
  `maybe_filter_connection_id/3` with it, and differs only in swapping
  `connection_type` for `pool_type`.

  ## Excluded from the generator

    * `proxy_user_id` — needs a real proxy user per value, so every run would
      be inserting accounts to filter on.
    * `connection_id` — the filter matches either the row uuid or the numeric
      per-connection id, and resolving which against generated rows would
      reimplement the branch under test.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  @table "#connections-stream-inbound"
  @tab "/monitor?monitor_tab=connections"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Connections Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  property "listed and live inbound connections agree for any filter", %{
    conn: conn,
    tenant: tenant
  } do
    check all(
            rows <- list_of(inbound_connection_gen(), min_length: 6, max_length: 12),
            filters <- inbound_connection_filters_gen(),
            window <- http_window_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_inbound_connections(tenant)

      records = Enum.map(rows, &create_inbound_connection(tenant, &1))
      query_string = encode_inbound_connection_filters(filters, window)

      {:ok, query_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(query_view, 5_000)
      listed = MapSet.new(visible_row_ids(query_view, @table))

      # Gone before the live view mounts, so its table starts empty and every
      # row it shows arrived over the stream; the records keep their ids.
      delete_inbound_connections(tenant)

      {:ok, live_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(live_view, 5_000)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :inbound_connections,
        Enum.map(records, fn record ->
          {:inbound_open, inbound_connection_broadcast_shape(record)}
        end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert listed == live_set,
             difference_message(listed, live_set, filters, window, records)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated connection"

    assert dropped > 0,
           "every generated filter matched every generated connection; nothing is narrowing"
  end

  # The property compares the two sides against each other, so it cannot see a
  # mistake they share — and a custom range was one: it was collapsed to a
  # duration and re-anchored at now, by the query and by nothing at all on the
  # live side. These pin it as an absolute window.
  describe "a custom time range" do
    defp custom_range(from_offset, to_offset) do
      now = DateTime.utc_now()

      [
        {"connection_subtab", "inbound"},
        {"time_range", "custom"},
        {"date_from", local_minute(now, from_offset)},
        {"date_to", local_minute(now, to_offset)}
      ]
      |> URI.encode_query()
    end

    defp local_minute(now, minutes) do
      now
      |> DateTime.add(minutes, :minute)
      |> DateTime.to_naive()
      |> NaiveDateTime.to_iso8601()
      |> String.slice(0, 16)
    end

    test "excludes a connection outside it, even when the range is an hour long", %{
      conn: conn,
      tenant: tenant
    } do
      create_inbound_connection(tenant, %{target_host: "api.example.test"})

      # Yesterday, and exactly 60 minutes wide: under the old duration
      # behaviour this was indistinguishable from "the last 60 minutes".
      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == []
    end

    test "includes a connection inside it", %{conn: conn, tenant: tenant} do
      record = create_inbound_connection(tenant, %{target_host: "api.example.test"})

      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-60, 60))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == [to_string(record.id)]
    end

    test "keeps a live connection out of a range that has already ended", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))
      render_async(view, 5_000)

      record = create_inbound_connection(tenant, %{target_host: "api.example.test"})

      push_live(view, :inbound_connections, [
        {:inbound_open, inbound_connection_broadcast_shape(record)}
      ])

      assert visible_row_ids(view, @table) == []
    end

    # The lower bound is an OR on purpose: a connection that opened before the
    # window and is still open belongs to it.
    test "includes a still-open connection that predates the range", %{
      conn: conn,
      tenant: tenant
    } do
      record = create_inbound_connection(tenant, %{target_host: "api.example.test"})

      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-5, 60))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == [to_string(record.id)]
    end
  end

  @coverage_key :connections_oracle_coverage

  defp record_coverage(listed, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(listed), dropped + length(rows) - MapSet.size(listed)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp difference_message(listed, live_set, filters, window, records) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)
    by_id = Map.new(records, &{to_string(&1.id), &1})

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    time range: #{inspect(window)}

    only in the list (#{MapSet.size(only_listed)}):
    #{describe_rows(only_listed, by_id)}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id)}
    """
  end

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, conn} ->
          "  #{id} #{conn.connection_type} #{conn.target_host}" <>
            " closed=#{not is_nil(conn.disconnected_at)}" <>
            " reason=#{inspect(conn.close_reason)}"

        :error ->
          "  #{id} (not one of this run's connections)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
