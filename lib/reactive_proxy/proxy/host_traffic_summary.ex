defmodule ReactiveProxy.Proxy.HostTrafficSummary do
  @moduledoc """
  Per-host traffic totals for a tenant over a time window: how many
  connections reached each upstream host, how many bytes went each way, and
  which protocols carried them.

  Three recorded tables hold per-connection byte counts and a host, and the
  three populations are disjoint — a WebSocket relay records no outbound
  connection row, and a passthrough tunnel records neither — so the summary
  is the union of three `GROUP BY host` reads, merged per host in memory:

    * `outbound_connections` — every intercepted HTTP/1.1 or HTTP/2 upstream
      connection. `bytes_sent` is what the proxy sent TO the host.
    * `inbound_connections` with `connection_type = 'passthrough'` — CONNECT
      tunnels the proxy relayed without terminating TLS, keyed by
      `target_host`. The table's byte columns face the client on every
      other row, but the tunnel loop (`Connect.unified_tunnel_loop/5`)
      counts client-to-upstream bytes as `bytes_sent`, so a passthrough row
      already faces the host and is read as it is.
    * `websocket_sessions` — relayed WebSocket sessions, keyed by
      `upstream_host`. `bytes_sent` is server-to-client by the recorder's
      convention (see `WebSocketRecorder.bump_counters/4`), so it is
      swapped.

  Every figure is reported from the proxy's side facing the host: **sent**
  is bytes towards the host, **received** is bytes back from it.

  ## The window

  A connection is in the window when it was ALIVE during it, which is the
  Connections tab's definition: opened inside it (the UUIDv7 `id` carries the
  accept instant), still open, or closed after the window started. A pooled
  or tunnelled connection routinely outlives a one-hour range, and counting
  only the ones opened inside it would drop most of what carried the traffic.
  A row's bytes are its lifetime total. An outbound connection or a
  passthrough tunnel writes them when it closes, so an open one contributes
  its count but no bytes yet; a WebSocket session's are refreshed every
  second while it is open by `WebSocketSessionStatsSweeper`.

  `http_exchanges` is deliberately not read: it has no host column and its
  sizes are body sizes, not bytes on the wire.
  """

  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Repo

  @type row :: %{
          host: String.t(),
          connections: non_neg_integer(),
          bytes_sent: non_neg_integer(),
          bytes_received: non_neg_integer(),
          bytes_total: non_neg_integer(),
          protocols: [protocol()]
        }

  @type protocol :: :http1 | :http2 | :websocket | :passthrough | :tls

  # Render order of the protocol chips: the transports first, TLS last.
  @protocol_order [:http1, :http2, :websocket, :passthrough, :tls]

  @window_sql """
  tenant_id = $1
    AND id <= $3
    AND (id >= $2 OR disconnected_at IS NULL OR disconnected_at >= $4)
  """

  @outbound_sql """
  SELECT host,
         COUNT(*)::bigint,
         COALESCE(SUM(bytes_sent), 0)::bigint,
         COALESCE(SUM(bytes_received), 0)::bigint,
         BOOL_OR(pool_type IN ('http1', 'streaming_h1_pool')),
         BOOL_OR(pool_type IN ('http2', 'streaming_h2_holder')),
         BOOL_OR(connection_type = 'https')
  FROM outbound_connections
  WHERE #{@window_sql}
  GROUP BY host
  """

  # Not swapped: the tunnel loop writes these host-facing (see moduledoc).
  @passthrough_sql """
  SELECT target_host,
         COUNT(*)::bigint,
         COALESCE(SUM(bytes_sent), 0)::bigint,
         COALESCE(SUM(bytes_received), 0)::bigint
  FROM inbound_connections
  WHERE #{@window_sql}
    AND connection_type = 'passthrough'
    AND target_host IS NOT NULL
  GROUP BY target_host
  """

  # `bytes_sent` is server-to-client on a session row, so read swapped.
  @websocket_sql """
  SELECT upstream_host,
         COUNT(*)::bigint,
         COALESCE(SUM(bytes_received), 0)::bigint,
         COALESCE(SUM(bytes_sent), 0)::bigint,
         BOOL_OR(protocol = 'wss')
  FROM websocket_sessions
  WHERE #{@window_sql}
    AND upstream_host IS NOT NULL
  GROUP BY upstream_host
  """

  @doc """
  Per-host totals for `tenant_id` over `from..to`, one row per host, sorted
  by total bytes descending and then by host.

  Returns `{:error, reason}` when any of the three reads fails; a partial
  union would report a host with fewer bytes than it moved.
  """
  @spec for_tenant(binary(), DateTime.t(), DateTime.t()) :: {:ok, [row()]} | {:error, term()}
  def for_tenant(tenant_id, %DateTime{} = from, %DateTime{} = to) do
    params = window_params(tenant_id, from, to)

    with {:ok, outbound} <- query(@outbound_sql, params, "outbound connections"),
         {:ok, passthrough} <- query(@passthrough_sql, params, "passthrough tunnels"),
         {:ok, websocket} <- query(@websocket_sql, params, "websocket sessions") do
      rows =
        %{}
        |> merge_rows(outbound, &outbound_row/1)
        |> merge_rows(passthrough, &passthrough_row/1)
        |> merge_rows(websocket, &websocket_row/1)
        |> Map.values()
        |> Enum.map(&finish_row/1)
        |> Enum.sort_by(&{-&1.bytes_total, &1.host})

      {:ok, rows}
    end
  end

  @doc "Protocol chips in render order."
  @spec protocol_order() :: [protocol()]
  def protocol_order, do: @protocol_order

  defp window_params(tenant_id, from, to) do
    [
      Ecto.UUID.dump!(to_string(tenant_id)),
      Ecto.UUID.dump!(UUIDv7.from_datetime(from)),
      Ecto.UUID.dump!(UUIDv7.upper_bound(to)),
      from
    ]
  end

  defp query(sql, params, what) do
    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok, rows}

      {:error, error} ->
        Logger.error("Failed to summarise #{what} by host: #{inspect(error)}")
        {:error, error}
    end
  end

  defp outbound_row([host, connections, sent, received, http1?, http2?, tls?]) do
    protocols =
      [{:http1, http1?}, {:http2, http2?}, {:tls, tls?}]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    {host, connections, sent, received, protocols}
  end

  defp passthrough_row([host, connections, sent, received]),
    do: {host, connections, sent, received, [:passthrough]}

  defp websocket_row([host, connections, sent, received, wss?]) do
    protocols = if wss?, do: [:websocket, :tls], else: [:websocket]
    {host, connections, sent, received, protocols}
  end

  defp merge_rows(acc, rows, shape) do
    Enum.reduce(rows, acc, fn raw, acc ->
      {host, connections, sent, received, protocols} = shape.(raw)

      Map.update(
        acc,
        host,
        %{
          host: host,
          connections: connections,
          bytes_sent: sent,
          bytes_received: received,
          protocols: MapSet.new(protocols)
        },
        fn row ->
          %{
            row
            | connections: row.connections + connections,
              bytes_sent: row.bytes_sent + sent,
              bytes_received: row.bytes_received + received,
              protocols: MapSet.union(row.protocols, MapSet.new(protocols))
          }
        end
      )
    end)
  end

  defp finish_row(row) do
    row
    |> Map.put(:bytes_total, row.bytes_sent + row.bytes_received)
    |> Map.put(:protocols, Enum.filter(@protocol_order, &MapSet.member?(row.protocols, &1)))
  end
end
