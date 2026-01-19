defmodule ReactiveProxyWeb.ProxyMonitor.MetricsTab do
  @moduledoc """
  LiveComponent for the Metrics tab in the Proxy Monitor.

  Displays comprehensive performance metrics including:
  - Request throughput and latency
  - HTTP/1.1 pools: pool count, active/idle connections
  - HTTP/2 pools: connection count, stream utilization
  - Connection health and errors
  - Per-tenant pool configuration
  """

  use ReactiveProxyWeb, :live_component
  require Logger

  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Telemetry.PerformanceMetrics

  @default_per_page 10

  # Time range options (same as other tabs)
  @time_range_options [
    {"5 min", 5},
    {"15 min", 15},
    {"30 min", 30},
    {"1 hour", 60},
    {"4 hours", 240},
    {"24 hours", 1440},
    {"7 days", 10_080}
  ]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:pool_stats, %{pool_count: 0, pools: []})
     |> assign(:pool_config, %{})
     |> assign(:tenant_pools, [])
     |> assign(:host_search, "")
     |> assign(:pools_page, 1)
     |> assign(:pools_per_page, @default_per_page)
     |> assign(:sort_field, :total_pools)
     |> assign(:sort_direction, :desc)
     |> assign(:last_refresh, System.system_time(:second))
     |> assign(:time_now, DateTime.utc_now())
     # Time range filter
     |> assign(:time_range_minutes, 60)
     |> assign(:time_range_options, @time_range_options)
     # Performance metrics
     |> assign(:perf_metrics, empty_perf_metrics())
     |> assign(:perf_metrics_updated_at, nil)
     |> assign(:prev_request_count, 0)
     |> assign(:prev_timestamp, System.monotonic_time(:millisecond))
     |> assign(:requests_per_second, 0.0)
     # Timeline chart state
     |> assign(:timeline_collapsed, false)
     |> assign(:timeline_graph, "total_overhead")
     |> assign(:timeline_loading, false)
     |> assign(:timeline_has_data, false)
     |> assign(:timeline_resolution, :minutes)
     |> assign(:timeline_bucket_duration, 60)
     |> assign(:timeline_cache, %{})
     |> assign(:timeline_total_count, 0)}
  end

  # Removed: refresh timer handler - pool stats now come via StreamBuffer
  # def update(%{refresh: true}, socket) - no longer needed

  @impl true
  def update(%{pool_stats_update: stats}, socket) do
    # Update pool-related assigns from broadcast data
    # stats contains: pools, pool_config, summary, tenant_id, timestamp, perf_metrics

    # Always update pool stats (these are always available)
    # Also update time_now to trigger re-render of "Updated X ago" text
    socket =
      socket
      |> assign(:tenant_pools, stats.pools)
      |> assign(:pool_config, stats.pool_config)
      |> assign(:pool_stats, %{
        pool_count: stats.summary.total_http1_pools + stats.summary.total_http2_pools
      })
      |> assign(:last_refresh, System.system_time(:second))
      |> assign(:time_now, DateTime.utc_now())

    # Only update perf_metrics if we have actual data
    # :no_update means keep showing last known values
    socket =
      case stats.perf_metrics do
        :no_update ->
          # Keep existing perf_metrics values
          socket

        perf_data when is_map(perf_data) ->
          formatted_perf_metrics = format_perf_metrics(perf_data)

          # Calculate requests per second
          {rps, prev_count, prev_ts} =
            calculate_rps(
              formatted_perf_metrics,
              socket.assigns.prev_request_count,
              socket.assigns.prev_timestamp
            )

          socket
          |> assign(:perf_metrics, formatted_perf_metrics)
          |> assign(:perf_metrics_updated_at, DateTime.utc_now())
          |> assign(:requests_per_second, rps)
          |> assign(:prev_request_count, prev_count)
          |> assign(:prev_timestamp, prev_ts)

        _ ->
          # Unknown format, keep existing values
          socket
      end

    {:ok, socket}
  end

  @impl true
  def update(%{new_snapshot: snapshot_data}, socket) do
    # Efficiently append new snapshot data to chart instead of reloading everything
    Logger.debug("[MetricsTab] Received new_snapshot, appending to chart")

    graph_type = socket.assigns.timeline_graph

    # Format the snapshot data for the current graph type
    bucket = format_snapshot_for_graph(graph_type, snapshot_data)

    # Push the new data point to the chart
    socket =
      socket
      |> assign(:last_refresh, System.system_time(:second))
      |> push_event("timeline:append", %{
        graph_type: graph_type,
        bucket: bucket
      })

    {:ok, socket}
  end

  @impl true
  def update(%{refresh: true}, socket) do
    # Handle refresh request when tab becomes visible again
    # Reload pool and timeline data
    socket =
      socket
      |> load_pool_data()
      |> load_timeline_data()

    {:ok, socket}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    if socket.assigns.initialized do
      socket
    else
      # Use initial values from URL params (passed from parent)
      # Note: MetricsTab doesn't support custom date ranges, so default to 60 if :custom
      initial_time_range =
        case assigns[:initial_time_range] do
          :custom -> 60
          nil -> 60
          value when is_integer(value) -> value
          _ -> 60
        end

      initial_timeline_graph = assigns[:initial_timeline_graph] || "total_overhead"

      socket
      |> assign(:initialized, true)
      |> assign(:time_range_minutes, initial_time_range)
      |> assign(:timeline_graph, initial_timeline_graph)
      |> load_pool_data()
      |> load_timeline_data()
    end
  end

  defp load_pool_data(socket) do
    tenant_id = socket.assigns.tenant_id

    # Get pool statistics
    pool_stats = MintPoolHttpClient.get_stats()

    # Get detailed HTTP/2 connection stats (includes live/dead status)
    http2_stats = MintPoolHttpClient.get_http2_connection_stats()

    # Get tenant pool configuration
    pool_config =
      if tenant_id do
        Settings.get_pool_config(tenant_id)
      else
        Settings.Defaults.pool_defaults()
      end

    # Filter pools for current tenant with live connection counts
    tenant_pools =
      pool_stats.pools
      |> Enum.filter(fn pool -> pool.tenant_id == tenant_id end)
      |> Enum.group_by(&{&1.host, &1.port})
      |> Enum.map(fn {{host, port}, pools} ->
        http1_pools = Enum.filter(pools, &(&1.protocol == :http1))
        _http2_pools = Enum.filter(pools, &(&1.protocol == :http2))

        # Count live HTTP/1.1 pools (check if process exists)
        http1_live =
          Enum.count(http1_pools, fn pool ->
            pool.pool_name && Process.whereis(pool.pool_name) != nil
          end)

        # Get live HTTP/2 connection count from detailed stats
        http2_host_stats =
          Enum.find(http2_stats.hosts, fn h ->
            h.tenant_id == tenant_id && h.host == host && h.port == port
          end)

        # Get HTTP/2 counts from detailed stats (more accurate than pool_stats)
        {http2_live, http2_total} =
          if http2_host_stats do
            live =
              Enum.count(http2_host_stats.pools, fn p ->
                p.capacity[:status] == :connected
              end)

            {live, length(http2_host_stats.pools)}
          else
            {0, 0}
          end

        %{
          host: host,
          port: port,
          http1_count: http1_live,
          http1_registered: length(http1_pools),
          http2_count: http2_live,
          http2_registered: http2_total,
          total_pools: http1_live + http2_live
        }
      end)
      |> Enum.sort_by(& &1.total_pools, :desc)

    # Get performance metrics for this tenant and time range
    perf_metrics = load_performance_metrics(tenant_id, socket.assigns.time_range_minutes)

    # Calculate requests per second
    {rps, prev_count, prev_ts} =
      calculate_rps(
        perf_metrics,
        socket.assigns.prev_request_count,
        socket.assigns.prev_timestamp
      )

    # Don't update perf_metrics_updated_at here - it should only be set
    # when real-time data arrives via pool_stats_update broadcast.
    # This preserves the "last real update" timestamp when switching tabs.

    socket
    |> assign(:pool_stats, pool_stats)
    |> assign(:pool_config, pool_config)
    |> assign(:tenant_pools, tenant_pools)
    |> assign(:perf_metrics, perf_metrics)
    |> assign(:requests_per_second, rps)
    |> assign(:prev_request_count, prev_count)
    |> assign(:prev_timestamp, prev_ts)
    |> assign(:last_refresh, System.system_time(:second))
  end

  @impl true
  def handle_event("refresh_metrics", _params, socket) do
    # Refresh both pool data and timeline data
    socket =
      socket
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_timeline_data()

    {:noreply, socket}
  end

  def handle_event("toggle_stats", _params, socket) do
    send(self(), {:toggle_stats_collapsed})
    {:noreply, socket}
  end

  def handle_event("search_hosts", %{"host_search" => search}, socket) do
    {:noreply,
     socket
     |> assign(:host_search, search)
     |> assign(:pools_page, 1)}
  end

  def handle_event("change_pools_page", %{"page" => page}, socket) do
    {:noreply, assign(socket, :pools_page, String.to_integer(page))}
  end

  def handle_event("sort_pools", %{"field" => field, "direction" => direction}, socket) do
    {:noreply,
     socket
     |> assign(:sort_field, String.to_existing_atom(field))
     |> assign(:sort_direction, String.to_existing_atom(direction))}
  end

  def handle_event("change_time_range", %{"time_range" => minutes_str}, socket) do
    minutes = String.to_integer(minutes_str)

    socket =
      socket
      |> assign(:time_range_minutes, minutes)
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_timeline_data()

    # Notify parent to update URL params
    notify_parent({:url_params_changed, %{"time_range" => minutes_str}})

    {:noreply, socket}
  end

  # Timeline event handlers

  def handle_event("toggle_timeline", _params, socket) do
    {:noreply, assign(socket, :timeline_collapsed, !socket.assigns.timeline_collapsed)}
  end

  def handle_event("switch_timeline_graph", %{"graph" => graph_type}, socket) do
    # Check cache first
    cache = socket.assigns.timeline_cache

    socket =
      if Map.has_key?(cache, graph_type) do
        # Use cached data
        cached = cache[graph_type]

        socket
        |> assign(:timeline_graph, graph_type)
        |> assign(:timeline_resolution, cached.resolution)
        |> assign(:timeline_bucket_duration, cached.bucket_duration_seconds)
        |> assign(:timeline_total_count, cached.total_count)
        |> push_cached_timeline_data(graph_type, cached)
      else
        # Load new data
        socket
        |> assign(:timeline_graph, graph_type)
        |> load_timeline_data()
      end

    # Notify parent to update URL params
    notify_parent({:url_params_changed, %{"metric_timeline_graph" => graph_type}})

    {:noreply, socket}
  end

  def handle_event("timeline_zoom", %{"from" => from_iso, "to" => to_iso}, socket) do
    # Handle zoom events from the chart - update time range based on selection
    with {:ok, from, _} <- DateTime.from_iso8601(from_iso),
         {:ok, to, _} <- DateTime.from_iso8601(to_iso) do
      # Calculate the time range in minutes
      diff_seconds = DateTime.diff(to, from, :second)
      minutes = max(1, div(diff_seconds, 60))

      # Update time range and reload
      socket =
        socket
        |> assign(:time_range_minutes, minutes)
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_timeline_data()

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  # Helper functions for filtering and pagination

  def filtered_pools(tenant_pools, host_search) do
    if host_search == "" do
      tenant_pools
    else
      search_lower = String.downcase(host_search)

      Enum.filter(tenant_pools, fn pool ->
        String.contains?(String.downcase(pool.host), search_lower)
      end)
    end
  end

  def sorted_pools(pools, sort_field, sort_direction) do
    Enum.sort_by(pools, &Map.get(&1, sort_field), sort_direction)
  end

  def paginated_pools(pools, page, per_page) do
    pools
    |> Enum.drop((page - 1) * per_page)
    |> Enum.take(per_page)
  end

  def total_pages(total_count, per_page) do
    max(1, ceil(total_count / per_page))
  end

  # Performance metrics helpers

  defp empty_perf_metrics do
    empty_stats = %{avg: 0, p50: 0, p95: 0, p99: 0, max: 0, count: 0}

    %{
      # Request counts
      total_requests: 0,
      http1_requests: 0,
      http2_requests: 0,
      # Latency stats (in microseconds)
      latency: empty_stats,
      checkout_latency: empty_stats,
      ssl_handshake: empty_stats,
      # Connection health
      idle_timeouts: 0,
      connections_closed: 0,
      # HTTP/2 specific
      http2_connections_created: 0,
      http2_connections_exhausted: 0,
      http2_stream_contention: 0,
      http2_queue_waits: 0,
      http2_queue_timeouts: 0,
      http2_fallbacks: 0,
      http2_streams_refused: 0,
      http2_goaway: 0,
      # HTTP/2 pool mailbox metrics
      http2_mailbox_depth: %{avg: 0, p95: 0, max: 0},
      http2_mailbox_full_count: 0,
      http2_pool_fallback_found: 0,
      http2_pool_fallback_all_full: 0,
      # Database
      db_queue_time: empty_stats,
      # Proxy overhead metrics
      overhead: %{
        authentication: empty_stats,
        test_matching: empty_stats,
        routing_rules: empty_stats,
        request_prep: empty_stats,
        connect_setup: empty_stats,
        broadcast_total: empty_stats,
        resp_proc_total: empty_stats,
        response_send: empty_stats
      },
      # Calculated total overhead (Total - Outbound)
      total_overhead: %{avg: 0, p95: 0}
    }
  end

  defp load_performance_metrics(tenant_id, time_range_minutes) do
    # Calculate the from_time based on time range
    from_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    # Load tenant-specific metrics (combines DB + in-memory)
    aggregated =
      if tenant_id do
        PerformanceMetrics.get_metrics_for_tenant(tenant_id, from: from_time)
      else
        PerformanceMetrics.get_global_metrics(from: from_time)
      end

    if aggregated.total_requests == 0 do
      empty_perf_metrics()
    else
      %{
        # Request counts
        total_requests: aggregated.total_requests,
        http1_requests: aggregated.http1_requests,
        http2_requests: aggregated.http2_requests,
        # Latency stats (already calculated in aggregated)
        latency: %{
          avg: round(aggregated.latency_avg),
          p50: 0,
          p95: round(aggregated.latency_p95),
          p99: 0,
          max: round(aggregated.latency_max),
          count: aggregated.latency_samples
        },
        checkout_latency: %{
          avg: round(aggregated.checkout_latency_avg),
          p50: 0,
          p95: round(aggregated.checkout_latency_p95),
          p99: 0,
          max: round(aggregated.checkout_latency_max),
          count: aggregated.checkout_latency_samples
        },
        ssl_handshake: %{
          avg: round(aggregated.ssl_handshake_avg),
          p50: 0,
          p95: round(aggregated.ssl_handshake_p95),
          p99: 0,
          max: round(aggregated.ssl_handshake_max),
          count: aggregated.ssl_handshake_samples
        },
        # Connection health
        idle_timeouts: aggregated.idle_timeouts,
        connections_closed: aggregated.connections_closed,
        # HTTP/2 specific
        http2_connections_created: aggregated.http2_connections_created,
        http2_connections_exhausted: aggregated.http2_connections_exhausted,
        http2_stream_contention: aggregated.http2_stream_contention,
        http2_queue_waits: aggregated.http2_queue_waits,
        http2_queue_timeouts: aggregated.http2_queue_timeouts,
        http2_fallbacks: aggregated.http2_fallbacks,
        http2_streams_refused: aggregated.http2_streams_refused,
        http2_goaway: aggregated.http2_goaway,
        # HTTP/2 pool mailbox metrics
        http2_mailbox_depth: %{
          avg: aggregated.http2_mailbox_depth_avg,
          p95: aggregated.http2_mailbox_depth_p95,
          max: aggregated.http2_mailbox_depth_max
        },
        http2_mailbox_full_count: aggregated.http2_mailbox_full_count,
        http2_pool_fallback_found: aggregated.http2_pool_fallback_found,
        http2_pool_fallback_all_full: aggregated.http2_pool_fallback_all_full,
        # Database
        db_queue_time: %{
          avg: round(aggregated.db_queue_time_avg),
          p50: 0,
          p95: round(aggregated.db_queue_time_p95),
          p99: 0,
          max: round(aggregated.db_queue_time_max),
          count: aggregated.db_queue_time_samples
        },
        # Proxy overhead metrics
        overhead: %{
          authentication: %{
            avg: round(aggregated.overhead_auth_avg),
            p95: round(aggregated.overhead_auth_p95)
          },
          test_matching: %{
            avg: round(aggregated.overhead_test_matching_avg),
            p95: round(aggregated.overhead_test_matching_p95)
          },
          routing_rules: %{
            avg: round(aggregated.overhead_routing_avg),
            p95: round(aggregated.overhead_routing_p95)
          },
          request_prep: %{
            avg: round(aggregated.overhead_request_prep_avg),
            p95: round(aggregated.overhead_request_prep_p95)
          },
          connect_setup: %{
            avg: round(aggregated.overhead_connect_setup_avg),
            p95: round(aggregated.overhead_connect_setup_p95)
          },
          broadcast_total: %{
            avg: round(aggregated.overhead_broadcast_avg),
            p95: round(aggregated.overhead_broadcast_p95)
          },
          resp_proc_total: %{
            avg: round(aggregated.overhead_resp_proc_avg),
            p95: round(aggregated.overhead_resp_proc_p95)
          },
          response_send: %{
            avg: round(aggregated.overhead_response_send_avg),
            p95: round(aggregated.overhead_response_send_p95)
          }
        },
        # Calculated total overhead
        total_overhead: %{
          avg: round(aggregated.total_overhead_avg),
          p95: round(aggregated.total_overhead_p95)
        }
      }
    end
  rescue
    e ->
      Logger.debug("Failed to load performance metrics: #{inspect(e)}")
      empty_perf_metrics()
  end

  # Format raw perf_metrics from broadcast into the structure expected by the template
  defp format_perf_metrics(aggregated) when is_map(aggregated) do
    if aggregated.total_requests == 0 do
      empty_perf_metrics()
    else
      %{
        # Request counts
        total_requests: aggregated.total_requests,
        http1_requests: aggregated.http1_requests,
        http2_requests: aggregated.http2_requests,
        # Latency stats
        latency: %{
          avg: round(aggregated.latency_avg),
          p50: 0,
          p95: round(aggregated.latency_p95),
          p99: 0,
          max: round(aggregated.latency_max),
          count: aggregated.latency_samples
        },
        checkout_latency: %{
          avg: round(aggregated.checkout_latency_avg),
          p50: 0,
          p95: round(aggregated.checkout_latency_p95),
          p99: 0,
          max: round(aggregated.checkout_latency_max),
          count: aggregated.checkout_latency_samples
        },
        ssl_handshake: %{
          avg: round(aggregated.ssl_handshake_avg),
          p50: 0,
          p95: round(aggregated.ssl_handshake_p95),
          p99: 0,
          max: round(aggregated.ssl_handshake_max),
          count: aggregated.ssl_handshake_samples
        },
        # Connection health
        idle_timeouts: aggregated.idle_timeouts,
        connections_closed: aggregated.connections_closed,
        # HTTP/2 specific
        http2_connections_created: aggregated.http2_connections_created,
        http2_connections_exhausted: aggregated.http2_connections_exhausted,
        http2_stream_contention: aggregated.http2_stream_contention,
        http2_queue_waits: aggregated.http2_queue_waits,
        http2_queue_timeouts: aggregated.http2_queue_timeouts,
        http2_fallbacks: aggregated.http2_fallbacks,
        http2_streams_refused: aggregated.http2_streams_refused,
        http2_goaway: aggregated.http2_goaway,
        # HTTP/2 pool mailbox metrics
        http2_mailbox_depth: %{
          avg: aggregated.http2_mailbox_depth_avg,
          p95: aggregated.http2_mailbox_depth_p95,
          max: aggregated.http2_mailbox_depth_max
        },
        http2_mailbox_full_count: aggregated.http2_mailbox_full_count,
        http2_pool_fallback_found: aggregated.http2_pool_fallback_found,
        http2_pool_fallback_all_full: aggregated.http2_pool_fallback_all_full,
        # Database
        db_queue_time: %{
          avg: round(aggregated.db_queue_time_avg),
          p50: 0,
          p95: round(aggregated.db_queue_time_p95),
          p99: 0,
          max: round(aggregated.db_queue_time_max),
          count: aggregated.db_queue_time_samples
        },
        # Proxy overhead metrics
        overhead: %{
          authentication: %{
            avg: round(aggregated.overhead_auth_avg),
            p95: round(aggregated.overhead_auth_p95)
          },
          test_matching: %{
            avg: round(aggregated.overhead_test_matching_avg),
            p95: round(aggregated.overhead_test_matching_p95)
          },
          routing_rules: %{
            avg: round(aggregated.overhead_routing_avg),
            p95: round(aggregated.overhead_routing_p95)
          },
          request_prep: %{
            avg: round(aggregated.overhead_request_prep_avg),
            p95: round(aggregated.overhead_request_prep_p95)
          },
          connect_setup: %{
            avg: round(aggregated.overhead_connect_setup_avg),
            p95: round(aggregated.overhead_connect_setup_p95)
          },
          broadcast_total: %{
            avg: round(aggregated.overhead_broadcast_avg),
            p95: round(aggregated.overhead_broadcast_p95)
          },
          resp_proc_total: %{
            avg: round(aggregated.overhead_resp_proc_avg),
            p95: round(aggregated.overhead_resp_proc_p95)
          },
          response_send: %{
            avg: round(aggregated.overhead_response_send_avg),
            p95: round(aggregated.overhead_response_send_p95)
          }
        },
        # Calculated total overhead
        total_overhead: %{
          avg: round(aggregated.total_overhead_avg),
          p95: round(aggregated.total_overhead_p95)
        }
      }
    end
  end

  defp format_perf_metrics(_), do: empty_perf_metrics()

  defp calculate_rps(metrics, prev_count, prev_timestamp) do
    now = System.monotonic_time(:millisecond)
    current_count = metrics.total_requests
    elapsed_ms = now - prev_timestamp

    rps =
      cond do
        # First load - just initialize, don't calculate RPS
        prev_count == 0 ->
          0.0

        # Need at least 1 second of data for meaningful RPS
        elapsed_ms < 1000 ->
          0.0

        # Normal calculation
        current_count > prev_count ->
          delta = current_count - prev_count
          delta / (elapsed_ms / 1000)

        true ->
          0.0
      end

    {Float.round(rps, 1), current_count, now}
  end

  # Format helpers for templates
  def format_microseconds(us) when is_number(us) and us > 0 do
    cond do
      us >= 1_000_000 -> "#{Float.round(us / 1_000_000, 2)}s"
      us >= 1_000 -> "#{Float.round(us / 1_000, 1)}ms"
      true -> "#{round(us)}μs"
    end
  end

  def format_microseconds(_), do: "-"

  def format_number(n) when is_number(n) do
    cond do
      n >= 1_000_000 -> "#{Float.round(n / 1_000_000, 1)}M"
      n >= 1_000 -> "#{Float.round(n / 1_000, 1)}K"
      true -> "#{n}"
    end
  end

  def format_number(_), do: "0"

  def format_time_ago(nil, _now), do: "never"

  def format_time_ago(%DateTime{} = dt, %DateTime{} = now) do
    diff_seconds = DateTime.diff(now, dt, :second)

    cond do
      diff_seconds < 5 ->
        "just now"

      diff_seconds < 60 ->
        "#{diff_seconds} seconds ago"

      diff_seconds < 3600 ->
        minutes = div(diff_seconds, 60)
        if minutes == 1, do: "1 minute ago", else: "#{minutes} minutes ago"

      diff_seconds < 86_400 ->
        hours = div(diff_seconds, 3600)
        if hours == 1, do: "1 hour ago", else: "#{hours} hours ago"

      true ->
        days = div(diff_seconds, 86_400)
        if days == 1, do: "1 day ago", else: "#{days} days ago"
    end
  end

  def format_time_ago(_, _), do: "unknown"

  def format_rps(rps) when is_number(rps) do
    cond do
      rps >= 1_000_000 -> "#{Float.round(rps / 1_000_000, 2)}M"
      rps >= 1_000 -> "#{Float.round(rps / 1_000, 1)}K"
      rps >= 1 -> "#{Float.round(rps, 1)}"
      rps > 0 -> "#{Float.round(rps, 2)}"
      true -> "0"
    end
  end

  def format_rps(_), do: "0"

  # Timeline data loading functions
  # Uses PerformanceMetricSnapshot data (saved every minute) for timeline visualization

  alias ReactiveProxy.Telemetry.PerformanceMetricSnapshot

  defp load_timeline_data(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id && connected?(socket) do
      time_range_minutes = socket.assigns.time_range_minutes
      to = DateTime.utc_now()
      from = DateTime.add(to, -time_range_minutes, :minute)
      graph_type = socket.assigns.timeline_graph

      # Load snapshots from database
      case load_metric_snapshots(tenant_id, from, to) do
        {:ok, snapshots} ->
          buckets = format_snapshots_as_buckets(graph_type, snapshots)
          total_count = length(snapshots)

          # Push data to chart
          socket
          |> push_event("timeline:init", %{
            graph_type: graph_type,
            resolution: "minutes",
            bucket_duration_seconds: 60,
            from: DateTime.to_iso8601(from),
            to: DateTime.to_iso8601(to),
            theme: "light"
          })
          |> push_event("timeline:data", %{
            graph_type: graph_type,
            buckets: buckets,
            mode: "replace",
            has_more: false,
            total_count: total_count
          })
          |> assign(:timeline_loading, false)
          |> assign(:timeline_has_data, buckets != [])
          |> assign(:timeline_resolution, :minutes)
          |> assign(:timeline_bucket_duration, 60)
          |> assign(:timeline_total_count, total_count)
          |> cache_timeline_data(graph_type, %{
            buckets: buckets,
            from: from,
            to: to,
            total_count: total_count
          })

        {:error, reason} ->
          Logger.error("Failed to load metric snapshots: #{inspect(reason)}")

          socket
          |> assign(:timeline_loading, false)
          |> push_event("timeline:error", %{message: "Failed to load timeline data"})
      end
    else
      socket
    end
  end

  defp load_metric_snapshots(tenant_id, from, to) do
    snapshots =
      PerformanceMetricSnapshot.for_tenant_in_range!(
        %{tenant_id: tenant_id, from_time: from, to_time: to},
        actor: ReactiveProxy.SystemActor.new()
      )

    {:ok, snapshots}
  rescue
    e -> {:error, e}
  end

  defp format_snapshots_as_buckets("total_overhead", snapshots) do
    Enum.map(snapshots, fn snapshot ->
      %{
        t: DateTime.to_iso8601(snapshot.snapshot_at),
        avg: snapshot.total_overhead_avg || 0,
        p95: snapshot.total_overhead_p95 || 0,
        max: snapshot.total_overhead_max || 0
      }
    end)
  end

  defp format_snapshots_as_buckets("response_time", snapshots) do
    Enum.map(snapshots, fn snapshot ->
      %{
        t: DateTime.to_iso8601(snapshot.snapshot_at),
        avg: snapshot.latency_avg || 0,
        p95: snapshot.latency_p95 || 0,
        max: snapshot.latency_max || 0
      }
    end)
  end

  defp format_snapshots_as_buckets("requests_per_sec", snapshots) do
    Enum.map(snapshots, fn snapshot ->
      # Each snapshot covers 60 seconds, so divide by 60 to get avg per-second rate
      requests = snapshot.total_requests || 0
      avg_rate = if requests > 0, do: Float.round(requests / 60.0, 2), else: 0.0
      # Peak is the max requests in any single second during the interval
      peak_rate = snapshot.max_requests_per_second || 0

      %{
        t: DateTime.to_iso8601(snapshot.snapshot_at),
        avg: avg_rate,
        peak: peak_rate
      }
    end)
  end

  defp format_snapshots_as_buckets(_graph_type, snapshots) do
    # Default to requests per second
    format_snapshots_as_buckets("requests_per_sec", snapshots)
  end

  # Format a single snapshot for appending to the chart (used by live updates)
  defp format_snapshot_for_graph("total_overhead", snapshot_data) do
    %{
      t: DateTime.to_iso8601(snapshot_data.snapshot_at),
      avg: snapshot_data.total_overhead_avg || 0,
      p95: snapshot_data.total_overhead_p95 || 0,
      max: snapshot_data.total_overhead_max || 0
    }
  end

  defp format_snapshot_for_graph("response_time", snapshot_data) do
    %{
      t: DateTime.to_iso8601(snapshot_data.snapshot_at),
      avg: snapshot_data.latency_avg || 0,
      p95: snapshot_data.latency_p95 || 0,
      max: snapshot_data.latency_max || 0
    }
  end

  defp format_snapshot_for_graph("requests_per_sec", snapshot_data) do
    # Use both average and peak RPS from the snapshot
    avg_rate = snapshot_data.requests_per_second || 0.0
    peak_rate = snapshot_data.max_requests_per_second || 0

    %{
      t: DateTime.to_iso8601(snapshot_data.snapshot_at),
      avg: Float.round(avg_rate, 2),
      peak: peak_rate
    }
  end

  defp format_snapshot_for_graph(_graph_type, snapshot_data) do
    format_snapshot_for_graph("requests_per_sec", snapshot_data)
  end

  defp cache_timeline_data(socket, graph_type, data) do
    cache_entry = %{
      buckets: data.buckets,
      resolution: :minutes,
      bucket_duration_seconds: 60,
      from: data.from,
      to: data.to,
      total_count: data.total_count
    }

    updated_cache = Map.put(socket.assigns.timeline_cache, graph_type, cache_entry)
    assign(socket, :timeline_cache, updated_cache)
  end

  defp push_cached_timeline_data(socket, graph_type, cached) do
    # Push init event
    socket =
      push_event(socket, "timeline:init", %{
        graph_type: graph_type,
        resolution: "minutes",
        bucket_duration_seconds: 60,
        from: DateTime.to_iso8601(cached.from),
        to: DateTime.to_iso8601(cached.to),
        theme: "light"
      })

    # Push cached data (already formatted)
    push_event(socket, "timeline:data", %{
      graph_type: graph_type,
      buckets: cached.buckets,
      mode: "replace",
      has_more: false,
      total_count: cached.total_count
    })
  end

  defp notify_parent(msg), do: send(self(), {:metrics_tab, msg})
end
