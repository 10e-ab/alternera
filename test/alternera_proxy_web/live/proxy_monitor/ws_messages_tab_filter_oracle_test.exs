defmodule AlterneraProxyWeb.ProxyMonitor.WsMessagesTabFilterOracleTest do
  @moduledoc """
  The WebSocket messages tab writes every filter twice: as an Ash query
  (`apply_message_filters/4`) for the rows loaded from the database, and as a
  predicate (`message_passes_filters?/2`) for messages arriving live over
  `StreamBuffer`. When the two drift, the table shows one set of rows until
  the next reload and a different set afterwards.

  Same shape as `HttpTabFilterOracleTest`, with one difference: this tab's
  predicate is private, so only two sets are compared — the rows a cold
  `live/2` renders, and the rows left after the same messages are pushed at a
  mounted view. That is the pair the bug class actually shows up in, and it
  needs no change to the tab.

  ## Deliberate divergence, kept out of the generator

  The query searches `payload_text`, the full stored payload; a broadcast
  carries only `payload_preview`. A term past the preview cutoff therefore
  matches on reload and not live, which the tab documents and accepts. The
  fixtures keep preview and text consistent so that runs here measure filter
  agreement rather than re-discovering that decision.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.ListFixtures
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  @table "#ws-messages-stream"
  @tab "/monitor?monitor_tab=websocket_messages"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Message Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # One session per url the generator draws from, created once for the whole
    # property: sessions are not what is being varied, and re-creating them per
    # run would dominate the runtime.
    sessions = Enum.map(ws_session_urls(), &create_ws_session(tenant, %{upstream_url: &1}))

    {:ok, conn: log_in_user(conn, user), tenant: tenant, sessions: sessions}
  end

  property "queried and live rows agree for any filter", %{
    conn: conn,
    tenant: tenant,
    sessions: sessions
  } do
    session_count = length(sessions)

    check all(
            rows <- list_of(ws_message_gen(session_count), min_length: 8, max_length: 15),
            drawn_filters <- ws_message_filters_gen(),
            window <- http_window_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_ws_messages(tenant)

      records =
        Enum.map(rows, fn %{session_index: index, attrs: attrs} ->
          session = Enum.at(sessions, index)
          {create_ws_message(tenant, session, attrs), session}
        end)

      filters = resolve_ws_message_filters(drawn_filters, sessions)
      query_string = encode_ws_message_filters(filters, window)

      {:ok, query_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(query_view, 5_000)
      query_set = MapSet.new(visible_row_ids(query_view, @table))

      # Gone before the live view mounts, so its table starts empty and every
      # row it ends up showing arrived over the stream. The records keep the
      # ids the database gave them, which is what makes the two sets
      # comparable.
      delete_ws_messages(tenant)

      {:ok, live_view, _html} = live(conn, @tab <> "&" <> query_string)
      render_async(live_view, 5_000)
      assert visible_row_ids(live_view, @table) == []

      push_live(
        live_view,
        :websocket_messages,
        Enum.map(records, fn {message, session} ->
          {:websocket_message_created, ws_message_broadcast_shape(message, session)}
        end)
      )

      live_set = MapSet.new(visible_row_ids(live_view, @table))

      assert query_set == live_set,
             difference_message(query_set, live_set, filters, window, records)

      record_coverage(query_set, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated message"

    assert dropped > 0,
           "every generated filter matched every generated message; nothing is narrowing"
  end

  @coverage_key :ws_message_oracle_coverage

  defp record_coverage(query_set, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(query_set), dropped + length(rows) - MapSet.size(query_set)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp difference_message(query_set, live_set, filters, window, records) do
    only_query = MapSet.difference(query_set, live_set)
    only_live = MapSet.difference(live_set, query_set)
    by_id = Map.new(records, fn {message, session} -> {message.id, {message, session}} end)

    """
    queried and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    time range: #{inspect(window)}
    id bounds:  #{inspect(id_bounds(window))}

    only in the query (#{MapSet.size(only_query)}):
    #{describe_rows(only_query, by_id)}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id)}
    """
  end

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, {message, session}} ->
          "  #{id} #{message.direction} #{message.message_type}" <>
            " #{message.payload_size}b #{inspect(message.payload_preview)}" <>
            " session=#{session.upstream_url}"

        :error ->
          "  #{id} (not one of this run's messages)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
