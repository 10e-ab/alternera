defmodule AlterneraProxyWeb.ProxyMonitor.SslErrorsTabFilterOracleTest do
  @moduledoc """
  The SSL errors tab writes every filter twice: as an Ash query
  (`build_error_query/4`) for the rows it loads, and as a predicate
  (`passes_filters?/2`) for errors arriving live over `StreamBuffer`. When
  the two drift the table shows one set of rows until the next reload and a
  different set afterwards.

  The predicate is private, so this compares the rows a cold `live/2`
  renders against the rows left after the same errors are pushed at a
  mounted view — the pair the bug class shows up in.

  Runs draw a time range as well as a filter, including custom ranges that sit
  entirely in the past or entirely in the future, so the window is compared
  along with everything else. Both sides bound on the UUIDv7 primary key.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  @table "#certificate-errors"
  @tab "/monitor?monitor_tab=ssl_errors"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "SSL Error Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  property "listed and live errors agree for any filter", %{conn: conn, tenant: tenant} do
    check all(
            rows <- list_of(certificate_error_gen(), min_length: 6, max_length: 12),
            filters <- certificate_error_filters_gen(),
            window <- http_window_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_certificate_errors(tenant)

      records = Enum.map(rows, &create_certificate_error(tenant, &1))
      query_string = encode_certificate_error_filters(filters, window)

      {:ok, query_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(query_view, 5_000)
      listed = MapSet.new(visible_row_ids(query_view, @table))

      # Gone before the live view mounts, so its table starts empty and every
      # row it shows arrived over the stream; the records keep their ids.
      delete_certificate_errors(tenant)

      {:ok, live_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(live_view, 5_000)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :certificate_errors,
        Enum.map(records, fn record -> {:certificate_error_created, record} end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert listed == live_set,
             difference_message(listed, live_set, filters, window, records)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated error"

    assert dropped > 0,
           "every generated filter matched every generated error; nothing is narrowing"
  end

  # The property above compares the two sides against each other, so it cannot
  # see a mistake they share — and this was one: a custom range was collapsed
  # to a DURATION and re-anchored at now, by both. These pin the range as an
  # absolute window.
  describe "a custom time range" do
    defp custom_range(from_offset, to_offset) do
      now = DateTime.utc_now()

      [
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

    test "excludes an error outside it, even when the range is an hour long", %{
      conn: conn,
      tenant: tenant
    } do
      create_certificate_error(tenant, %{host: "api.example.test"})

      # Yesterday, and exactly 60 minutes wide: under the old duration
      # behaviour this was indistinguishable from "the last 60 minutes" and
      # the error showed up.
      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == []
    end

    test "includes an error inside it", %{conn: conn, tenant: tenant} do
      error = create_certificate_error(tenant, %{host: "api.example.test"})

      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-60, 60))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == [error.id]
    end

    test "excludes an error before it starts", %{conn: conn, tenant: tenant} do
      create_certificate_error(tenant, %{host: "api.example.test"})

      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(60, 120))
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == []
    end

    test "keeps a live error out of a range that has already ended", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _html} = live(conn, @tab <> "&" <> custom_range(-24 * 60 - 60, -24 * 60))
      render_async(view, 5_000)

      error = create_certificate_error(tenant, %{host: "api.example.test"})
      push_live(view, :certificate_errors, [{:certificate_error_created, error}])

      assert visible_row_ids(view, @table) == []
    end
  end

  @coverage_key :ssl_error_oracle_coverage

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
    by_id = Map.new(records, &{&1.id, &1})

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    time range: #{inspect(window)}
    id bounds:  #{inspect(id_bounds(window))}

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
        {:ok, error} ->
          "  #{id} #{error.host} #{error.error_direction}/#{error.error_type}" <>
            " #{inspect(error.error_message)} conn=#{inspect(error.inbound_connection_id)}"

        :error ->
          "  #{id} (not one of this run's errors)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
