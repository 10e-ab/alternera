defmodule ReactiveProxyWeb.ProxyMonitor.SslErrorsTabFilterOracleTest do
  @moduledoc """
  The SSL errors tab writes every filter twice: as an Ash query
  (`build_error_query/4`) for the rows it loads, and as a predicate
  (`passes_filters?/2`) for errors arriving live over `StreamBuffer`. When
  the two drift the table shows one set of rows until the next reload and a
  different set afterwards.

  The predicate is private, so this compares the rows a cold `live/2`
  renders against the rows left after the same errors are pushed at a
  mounted view — the pair the bug class shows up in.

  ## Known difference in the time bound

  The query bounds the window on the UUIDv7 primary key, which encodes
  *insert* time; the predicate compares `occurred_at`, which the caller
  supplies. The recorder sets `occurred_at` immediately before inserting, so
  the two agree in practice, and the fixtures keep them together rather than
  manufacturing a skew that production does not produce.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import ReactiveProxy.FilterGenerators
  import ReactiveProxy.ListFixtures
  import ReactiveProxy.TestHelpers
  import ReactiveProxyWeb.ListHelpers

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
            max_runs: 20
          ) do
      delete_certificate_errors(tenant)

      records = Enum.map(rows, &create_certificate_error(tenant, &1))
      query_string = encode_certificate_error_filters(filters)

      {:ok, query_view, _html} = live(conn, @tab <> "&" <> query_string)
      listed = MapSet.new(visible_row_ids(query_view, @table))

      # Gone before the live view mounts, so its table starts empty and every
      # row it shows arrived over the stream; the records keep their ids.
      delete_certificate_errors(tenant)

      {:ok, live_view, _html} = live(conn, @tab <> "&" <> query_string)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :certificate_errors,
        Enum.map(records, fn record -> {:certificate_error_created, record} end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert listed == live_set, difference_message(listed, live_set, filters, records)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated error"

    assert dropped > 0,
           "every generated filter matched every generated error; nothing is narrowing"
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

  defp difference_message(listed, live_set, filters, records) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)
    by_id = Map.new(records, &{&1.id, &1})

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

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
