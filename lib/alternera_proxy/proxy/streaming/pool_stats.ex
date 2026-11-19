defmodule AlterneraProxy.Proxy.Streaming.PoolStats do
  @moduledoc """
  Pool / holder statistics surfaced by the streaming substrate, consumed by
  the observability / metrics callers (`PerformanceMetrics`, MCP tools,
  `SystemController.pool_stats`, `MetricsTab`).

  Source of truth:

    * `H1ConnectionPool.list_pools/0` → registered H1 pool pids per
      `{tenant_id, host, port, scheme}`.
    * `H2ConnectionHolder.list_holders/0` → registered H2 holder pids
      per `{tenant_id, host, port, scheme}` with best-effort capacity.

  Configuration defaults come from the `:outbound` / `:proxy_defaults`
  Application env keys.
  """

  require Logger

  alias AlterneraProxy.Proxy.Streaming.{H1ConnectionPool, H2ConnectionHolder}

  @doc """
  Returns aggregate pool/holder counts and per-entry summaries.
  """
  @spec get_stats() :: %{pool_count: non_neg_integer(), pools: [map()]}
  def get_stats do
    h1 =
      H1ConnectionPool.list_pools()
      |> Enum.map(fn p ->
        %{
          tenant_id: p.tenant_id,
          host: p.host,
          port: p.port,
          protocol: :http1,
          pool_name: p.pid
        }
      end)

    h2 =
      H2ConnectionHolder.list_holders()
      |> Enum.with_index()
      |> Enum.map(fn {h, idx} ->
        %{
          tenant_id: h.tenant_id,
          host: h.host,
          port: h.port,
          protocol: :http2,
          index: idx,
          pool_name: h.pid
        }
      end)

    pools = h1 ++ h2
    %{pool_count: length(pools), pools: pools}
  end

  @doc """
  Returns per-host HTTP/2 connection capacity. Shape matches the
  legacy `MintPoolHttpClient.get_http2_connection_stats/0`.
  """
  @spec get_http2_connection_stats() :: %{
          hosts: [map()],
          total_connections: non_neg_integer(),
          max_connections_per_host: pos_integer(),
          busy_threshold: float()
        }
  def get_http2_connection_stats do
    holders = H2ConnectionHolder.list_holders()

    pool_entries =
      Enum.map(holders, fn h ->
        %{
          tenant_id: h.tenant_id,
          host: h.host,
          port: h.port,
          site_id: Map.get(h, :site_id),
          pool_name: h.pid,
          capacity: capacity_entry(h.capacity)
        }
      end)

    # A reverse site's own holders are a group of their own, beside the
    # tenant's for the same host, each with the limit that caps it
    # (`H2ConnectionHolder.max_holders/2`).
    hosts_summary =
      pool_entries
      |> Enum.group_by(fn e -> {e.tenant_id, e.host, e.port, e.site_id} end)
      |> Enum.map(fn {{tenant_id, host, port, site_id}, pools} ->
        total_open =
          pools |> Enum.map(fn p -> Map.get(p.capacity, :open_streams, 0) end) |> Enum.sum()

        # `:max_streams` can be `:infinity` (peer sent no
        # SETTINGS_MAX_CONCURRENT_STREAMS) — skip those in the sum.
        total_max =
          pools
          |> Enum.map(fn p -> Map.get(p.capacity, :max_streams, 0) end)
          |> Enum.filter(&is_integer/1)
          |> Enum.sum()

        avg_utilization =
          if total_max > 0, do: Float.round(total_open / total_max * 100, 1), else: 0.0

        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          site_id: site_id,
          max_connections: group_max_connections(tenant_id, site_id),
          connection_count: length(pools),
          total_open_streams: total_open,
          total_max_streams: total_max,
          avg_utilization: avg_utilization,
          pools: pools
        }
      end)

    config = get_outbound_config()

    %{
      hosts: hosts_summary,
      total_connections: length(pool_entries),
      max_connections_per_host: config.http2_max_connections_per_host,
      busy_threshold: config.http2_busy_threshold
    }
  end

  defp group_max_connections(tenant_id, site_id) do
    opts = if site_id, do: [reverse_trusted?: true, reverse_site_id: site_id], else: []
    H2ConnectionHolder.max_holders(tenant_id, opts)
  rescue
    # A tenant whose settings cannot be read (a stale holder of a deleted
    # tenant) still lists, without a limit.
    error ->
      Logger.warning(
        "[PoolStats] could not read the HTTP/2 connection limit of tenant " <>
          "#{inspect(tenant_id)}: #{Exception.message(error)}"
      )

      nil
  end

  @doc """
  Build the per-holder capacity summary from `H2ConnectionHolder.capacity/1`'s
  reply (`nil` when the holder call failed). W8.2: the reply key is
  `:max_streams` (NOT `:max_concurrent_streams` — reading the wrong key made
  utilization report 0 for every holder), and its value can be `:infinity`
  when the peer sent no `SETTINGS_MAX_CONCURRENT_STREAMS` — guard the
  division.
  """
  @spec capacity_entry(map() | nil) :: map()
  def capacity_entry(%{} = c) do
    max_streams = Map.get(c, :max_streams, 0)
    open_streams = Map.get(c, :open_streams, 0)

    util =
      if is_integer(max_streams) and max_streams > 0,
        do: open_streams / max_streams * 100,
        else: 0.0

    %{
      status: :connected,
      open_streams: open_streams,
      max_streams: max_streams,
      utilization: Float.round(util, 1)
    }
  end

  def capacity_entry(_), do: %{status: :dead}

  @doc """
  Returns the current outbound pool configuration. Shape matches the
  legacy `MintPoolHttpClient.get_outbound_config/0` and reads from the
  same Application env keys (`:outbound` overrides → `:proxy_defaults`).
  """
  @spec get_outbound_config() :: map()
  def get_outbound_config do
    outbound = Application.get_env(:alternera_proxy, :outbound, [])
    proxy_defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    fetch = fn key, default ->
      Keyword.get(outbound, key, Keyword.get(proxy_defaults, :"outbound_#{key}", default))
    end

    %{
      streaming_h1_pool_size: H1ConnectionPool.default_size(),
      http1_idle_timeout_ms: fetch.(:http1_idle_timeout_ms, 10_000),
      http1_pool_timeout_ms: fetch.(:http1_pool_timeout_ms, 5_000),
      http2_max_concurrent_streams_fallback: fetch.(:http2_max_concurrent_streams_fallback, 100),
      http2_max_connections_per_host: fetch.(:http2_max_connections_per_host, 20),
      http2_busy_threshold: fetch.(:http2_busy_threshold, 0.8),
      read_timeout_ms: fetch.(:read_timeout_ms, 60_000)
    }
  end
end
