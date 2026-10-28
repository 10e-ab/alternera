defmodule AlterneraProxyWeb.ProxyMonitor.WsSessionsTabFilterOracleTest do
  @moduledoc """
  The WebSocket sessions tab writes every filter three times, not twice: as
  the Ash list query (`apply_session_filters/2`), as a predicate for sessions
  arriving live (`session_passes_filters?/2`), and again in the raw-Ecto
  query behind the Total Sessions stat. All three have to agree, or the
  header contradicts the rows under it.

  This property seeds sessions and compares:

    1. the row ids a cold `live/2` renders,
    2. the Total Sessions count in the stats panel, which must equal the
       number of rows when they all fit on one page,
    3. the rows left after the same sessions are pushed at a mounted view.

  The predicate is private, so it is exercised through the stream rather than
  called directly — which is the path the bug class actually shows up in.

  ## Shape of a live session

  There are two producers of this event. `WebSocketRecorder` broadcasts the
  session record itself, which is what is pushed here.
  `WebSocketSessionBuffer` broadcasts a plain map built by
  `WebSocketRecorder.new_session_payload/1`; that map used to be written out
  separately and had drifted, losing `inbound_connection_id` and with it the
  inbound-connection filter on live rows.
  `WsSessionsBroadcastPayloadTest` pins that shape against what this tab
  reads, so the map form is covered there rather than duplicated here.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  @table "#websocket-sessions-stream"
  @tab "/monitor?monitor_tab=websocket"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Session Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  property "listed, counted and live sessions agree for any filter", %{
    conn: conn,
    tenant: tenant
  } do
    check all(
            rows <- list_of(ws_session_gen(), min_length: 6, max_length: 12),
            filters <- ws_session_filters_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_ws_sessions(tenant)

      records = Enum.map(rows, &create_ws_session(tenant, &1))
      query_string = encode_ws_session_filters(filters)

      {:ok, query_view, _html} = live(conn, @tab <> "&" <> query_string)
      query_html = render_async(query_view, 5_000)
      listed = MapSet.new(visible_row_ids(query_view, @table))
      counted = total_sessions(query_html)

      # Gone before the live view mounts, so its table starts empty and every
      # row it shows arrived over the stream; the records keep their ids.
      delete_ws_sessions(tenant)

      {:ok, live_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(live_view, 5_000)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :websocket_sessions,
        Enum.map(records, fn record -> {:websocket_session_created, record} end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert MapSet.size(listed) == counted,
             message(
               "the listed rows and the Total Sessions stat",
               listed,
               counted,
               filters,
               records
             )

      assert listed == live_set,
             difference_message(listed, live_set, filters, records)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated session"

    assert dropped > 0,
           "every generated filter matched every generated session; nothing is narrowing"
  end

  defp total_sessions(html) do
    [[_, count]] = Regex.scan(~r/Total Sessions\s*<\/div>\s*<div[^>]*>\s*(\d+)/, html)
    String.to_integer(count)
  end

  @coverage_key :ws_session_oracle_coverage

  defp record_coverage(listed, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(listed), dropped + length(rows) - MapSet.size(listed)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp message(what, listed, counted, filters, records) do
    """
    #{what} disagree: #{MapSet.size(listed)} rows, stat says #{counted}.

    filter:
    #{inspect(filters, pretty: true)}

    rows listed:
    #{describe_rows(listed, by_id(records))}
    """
  end

  defp difference_message(listed, live_set, filters, records) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    only in the list (#{MapSet.size(only_listed)}):
    #{describe_rows(only_listed, by_id(records))}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id(records))}
    """
  end

  defp by_id(records), do: Map.new(records, &{&1.id, &1})

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, session} ->
          "  #{id} #{session.status} #{session.upstream_url}" <>
            " host=#{session.upstream_host} conn=#{inspect(session.inbound_connection_id)}"

        :error ->
          "  #{id} (not one of this run's sessions)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
