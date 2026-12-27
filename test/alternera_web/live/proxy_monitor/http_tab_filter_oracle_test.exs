defmodule AlterneraWeb.ProxyMonitor.HttpTabFilterOracleTest do
  @moduledoc """
  Every HTTP monitor filter is written twice: once as an Ash query
  (`apply_exchange_filters/2`) for the rows loaded from the database, and once
  as a hand-written Elixir predicate (`exchange_passes_filters?/3`) for rows
  that arrive live over `StreamBuffer`. Nothing makes the two agree, and when
  they drift the table shows one set of rows until the next reload and a
  different set afterwards.

  This is an oracle test: for a randomly drawn filter and a randomly drawn set
  of rows it derives the visible ids three independent ways and asserts all
  three agree.

    1. **Query** — a cold `live/2` on `/monitor?<filter>`, which exercises
       `FilterHelpers` param loading and the Ash query.
    2. **Predicate** — `exchange_passes_filters?/3` called directly.
    3. **Live** — the same rows pushed at a mounted LiveView as a
       `StreamBuffer` batch, read back out of the rendered table.

  The generated filters include `id`, `connection_id` and the custom date
  range. Those three were applied by the query and not by the predicate — a
  live row the next reload would drop was shown anyway — which is what this
  property found; see `exchange_id_matches?/2`,
  `exchange_connection_id_matches?/2` and `exchange_within_window?/2`.

  `direction` is the one filter left out, for an unrelated reason: the tab
  blanks it unless the reverse-proxy installation flag is set, and that flag
  is global application config, which would cost this test `async: true`.
  """

  use AlterneraWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures
  import Alternera.FilterGenerators
  import AlterneraWeb.ListHelpers

  alias Alternera.SimulatorFixtures
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.HttpTab

  @table "#http-exchanges-stream"

  setup %{conn: conn} do
    # The Simulation filter is ignored while the tenant's simulator is off.
    tenant = SimulatorFixtures.switch_simulator(create_tenant(), true)

    user =
      create_user(%{
        name: "Filter Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  property "query, predicate and live rows agree for any filter", %{
    conn: conn,
    tenant: tenant
  } do
    check all(
            rows <- list_of(exchange_gen(), min_length: 8, max_length: 15),
            drawn_filters <- http_filters_gen(),
            window <- http_window_gen(),
            max_runs: oracle_max_runs(25)
          ) do
      delete_http_exchanges(tenant)

      # Rows first: an `id` filter can only be written once the database has
      # assigned the ids it is meant to select.
      records = Enum.map(rows, &create_http_exchange(tenant, &1))
      filters = resolve_filters(drawn_filters, records)

      query_string = encode_filters(filters, window)
      loaded = load_filters(filters, window)

      {:ok, query_view, _html} = live(conn, "/monitor?" <> query_string)
      render_async(query_view, 5_000)
      query_set = MapSet.new(visible_row_ids(query_view, @table))

      predicate_set =
        for record <- records,
            HttpTab.exchange_passes_filters?(
              record,
              loaded,
              HttpTab.precompute_lowercase_filters(loaded),
              id_bounds(window)
            ),
            into: MapSet.new(),
            do: record.id

      # The rows go away before the live view mounts, so its table starts
      # empty and every row it ends up showing got there over the stream. The
      # records keep the ids the database gave them, which is what lets the
      # three sets be compared at all. Mounting first and inserting afterwards
      # would not work: the `id` filter has to be resolved against real ids,
      # and re-filtering a mounted view re-runs the database query, which
      # would quietly turn the live set back into the query set.
      delete_http_exchanges(tenant)

      {:ok, live_view, _html} = live(conn, "/monitor?" <> query_string)
      render_async(live_view, 5_000)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :http_exchanges,
        Enum.map(records, fn record -> {:new_exchange, broadcast_shape(record)} end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert query_set == predicate_set,
             difference_message(
               "query",
               query_set,
               "predicate",
               predicate_set,
               filters,
               window,
               records
             )

      assert query_set == live_set,
             difference_message("query", query_set, "live", live_set, filters, window, records)

      record_coverage(query_set, rows)
    end

    # Without this the property could pass vacuously. If the row vocabulary
    # and the filter vocabulary ever drift apart so that nothing a filter asks
    # for is ever generated, every run compares three empty sets and the
    # oracle silently stops testing anything.
    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated row"

    assert dropped > 0,
           "every generated filter matched every generated row; the filters are not narrowing"
  end

  @coverage_key :filter_oracle_coverage

  defp record_coverage(query_set, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(query_set), dropped + length(rows) - MapSet.size(query_set)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  describe "a filter typed into the form" do
    # The oracle above drives filters through the URL, which mounts with the
    # filter already applied. This covers the path a user actually takes, and
    # is the worked example for `settle_filters/2`: the wait is load-bearing,
    # because a text change is held for 300 ms and the rows do not narrow
    # until it fires. `HttpTabFilterDebounceTest` covers that timing directly.
    test "narrows the table to the matching rows", %{conn: conn, tenant: tenant} do
      keep = create_http_exchange(tenant, %{url: "https://api.example.com/metrics/ping"})
      drop = create_http_exchange(tenant, %{url: "https://cdn.example.net/export/v1"})

      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert MapSet.new(visible_row_ids(view, @table)) == MapSet.new([keep.id, drop.id])

      view
      |> form("#filter-form", %{"filters" => %{"url" => "metrics"}})
      |> render_change()

      settle_filters(view)

      assert visible_row_ids(view, @table) == [keep.id]
    end
  end

  # Runs the raw query string through the same param loading the tab uses, so
  # the predicate sees the filter map the tab would actually hold.
  defp load_filters(filters, window) do
    filters
    |> encode_filters(window)
    |> URI.decode_query()
    |> FilterHelpers.load_http_filters_from_params(FilterHelpers.default_http_filters())
  end

  defp difference_message(left_name, left, right_name, right, filters, window, records) do
    only_left = MapSet.difference(left, right)
    only_right = MapSet.difference(right, left)
    by_id = Map.new(records, &{&1.id, &1})

    """
    #{left_name} and #{right_name} row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    time range: #{inspect(window)}
    id bounds:  #{inspect(id_bounds(window))}

    only in #{left_name} (#{MapSet.size(only_left)}):
    #{describe_rows(only_left, by_id)}
    only in #{right_name} (#{MapSet.size(only_right)}):
    #{describe_rows(only_right, by_id)}
    """
  end

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, record} ->
          "  #{id} #{record.method} #{record.url} -> #{record.status_code}" <>
            " req=#{record.request_body_size}b resp=#{record.response_body_size}b" <>
            " #{record.client_protocol}/#{record.upstream_protocol}" <>
            " termination=#{inspect(record.termination)}" <>
            " upstream=#{inspect(record.upstream)} on_error=#{inspect(record.on_error)}" <>
            " simulation_run_id=#{inspect(record.simulation_run_id)}"

        :error ->
          "  #{id} (not one of this run's rows)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
