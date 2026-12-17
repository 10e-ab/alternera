defmodule Alternera.Proxy.HostTrafficSummary do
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

  ## Per host and port

  `for_tenant/4` with `by: :host_port` groups by the port too
  (`outbound_connections.port`, `inbound_connections.target_port`,
  `websocket_sessions.upstream_port`), and every row carries `:port`. The
  system registry (`Landscape.Traffic`) reads it that way, since an endpoint
  may name a port. The default, `by: :host`, is the Metrics tab's, with
  `port: nil` on every row.
  """

  require Logger

  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo

  @type row :: %{
          host: String.t(),
          port: pos_integer() | nil,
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

  @doc """
  The window's `WHERE` clause over a connection table, with `$1` to `$4`
  bound by `window_params/3`: the rows alive during the window. Shared with
  `Landscape.KeyExchangeInventory`, so both count the same connections.
  """
  @spec window_sql() :: String.t()
  def window_sql, do: @window_sql

  defp outbound_sql(group) do
    """
    SELECT host, #{port_column(group, "port")},
           COUNT(*)::bigint,
           COALESCE(SUM(bytes_sent), 0)::bigint,
           COALESCE(SUM(bytes_received), 0)::bigint,
           BOOL_OR(pool_type IN ('http1', 'streaming_h1_pool')),
           BOOL_OR(pool_type IN ('http2', 'streaming_h2_holder')),
           BOOL_OR(connection_type = 'https')
    FROM outbound_connections
    WHERE #{@window_sql}
    GROUP BY 1, 2
    """
  end

  # Not swapped: the tunnel loop writes these host-facing (see moduledoc).
  defp passthrough_sql(group) do
    """
    SELECT target_host, #{port_column(group, "target_port")},
           COUNT(*)::bigint,
           COALESCE(SUM(bytes_sent), 0)::bigint,
           COALESCE(SUM(bytes_received), 0)::bigint
    FROM inbound_connections
    WHERE #{@window_sql}
      AND connection_type = 'passthrough'
      AND target_host IS NOT NULL
    GROUP BY 1, 2
    """
  end

  # `bytes_sent` is server-to-client on a session row, so read swapped.
  defp websocket_sql(group) do
    """
    SELECT upstream_host, #{port_column(group, "upstream_port")},
           COUNT(*)::bigint,
           COALESCE(SUM(bytes_received), 0)::bigint,
           COALESCE(SUM(bytes_sent), 0)::bigint,
           BOOL_OR(protocol = 'wss')
    FROM websocket_sessions
    WHERE #{@window_sql}
      AND upstream_host IS NOT NULL
    GROUP BY 1, 2
    """
  end

  defp port_column(:host, _column), do: "NULL::bigint"
  defp port_column(:host_port, column), do: column <> "::bigint"

  @doc """
  Per-host totals for `tenant_id` over `from..to`, one row per host (per
  host and port with `by: :host_port`), sorted by total bytes descending and
  then by host.

  Returns `{:error, reason}` when any of the three reads fails; a partial
  union would report a host with fewer bytes than it moved.
  """
  @spec for_tenant(binary(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [row()]} | {:error, term()}
  def for_tenant(tenant_id, %DateTime{} = from, %DateTime{} = to, opts \\ []) do
    params = window_params(tenant_id, from, to)
    group = Keyword.get(opts, :by, :host)

    with {:ok, outbound} <- query(outbound_sql(group), params, "outbound connections"),
         {:ok, passthrough} <- query(passthrough_sql(group), params, "passthrough tunnels"),
         {:ok, websocket} <- query(websocket_sql(group), params, "websocket sessions") do
      rows =
        %{}
        |> merge_rows(outbound, &outbound_row/1)
        |> merge_rows(passthrough, &passthrough_row/1)
        |> merge_rows(websocket, &websocket_row/1)
        |> Map.values()
        |> Enum.map(&finish_row/1)
        |> Enum.sort_by(&{-&1.bytes_total, &1.host, &1.port || 0})

      {:ok, rows}
    end
  end

  @doc "The four parameters `window_sql/0` binds, for `tenant_id` over `from..to`."
  @spec window_params(binary(), DateTime.t(), DateTime.t()) :: [term()]
  def window_params(tenant_id, from, to) do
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

  defp outbound_row([host, port, connections, sent, received, http1?, http2?, tls?]) do
    protocols =
      [{:http1, http1?}, {:http2, http2?}, {:tls, tls?}]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    {host, port, connections, sent, received, protocols}
  end

  defp passthrough_row([host, port, connections, sent, received]),
    do: {host, port, connections, sent, received, [:passthrough]}

  defp websocket_row([host, port, connections, sent, received, wss?]) do
    protocols = if wss?, do: [:websocket, :tls], else: [:websocket]
    {host, port, connections, sent, received, protocols}
  end

  defp merge_rows(acc, rows, shape) do
    Enum.reduce(rows, acc, fn raw, acc ->
      {host, port, connections, sent, received, protocols} = shape.(raw)

      Map.update(
        acc,
        {host, port},
        %{
          host: host,
          port: port,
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
