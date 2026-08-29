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

  alias ReactiveProxy.Proxy.FlowControl.Config, as: FlowControlConfig
  alias ReactiveProxy.Proxy.MemoryPressure
  alias ReactiveProxy.Proxy.StreamBudget
  alias ReactiveProxy.Proxy.Streaming.PoolStats
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Telemetry.PerformanceMetrics
  alias ReactiveProxy.Telemetry.PerformanceMetricSnapshot
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.SafeParams

  @default_per_page 10
  @valid_sort_fields ~w(host port http1_count http1_registered http2_count http2_registered total_pools)a
  @valid_sort_directions ~w(asc desc)a

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:pool_stats, %{pool_count: 0, pools: []})
     |> assign(:memory_pressure, initial_memory_pressure())
     |> assign(:stream_budget, initial_stream_budget())
     |> assign(:pool_config, %{})
     |> assign(:tenant_pools, [])
     |> assign(:host_search, "")
     |> assign(:pools_page, 1)
     |> assign(:pools_per_page, @default_per_page)
     |> assign(:sort_field, :total_pools)
     |> assign(:sort_direction, :desc)
     |> assign(:last_refresh, System.system_time(:second))
     |> assign(:time_now, DateTime.utc_now())
     |> assign(:paused_at, nil)
     # Time range filter
     |> assign(:time_range, 60)
     |> assign(:time_range_minutes, 60)
     |> assign(:custom_range, false)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:filter_errors, %{})
     # Performance metrics
     |> assign(:perf_metrics, empty_perf_metrics())
     |> assign(:perf_metrics_updated_at, nil)
     |> assign(:prev_request_count, 0)
     |> assign(:prev_timestamp, System.monotonic_time(:millisecond))
     |> assign(:requests_per_second, 0.0)
     # Timeline chart state
     |> assign(:timeline_collapsed, false)
     |> assign(:timeline_graph, "response_time")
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
      |> assign(:memory_pressure, Map.get(stats, :memory_pressure, nil))
      |> assign(:stream_budget, Map.get(stats, :stream_budget, nil))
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
  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    socket =
      socket
      |> load_pool_data()
      |> load_timeline_data()

    {:ok, socket}
  end

  @impl true
  # Command palette: clear_filters is a no-op for MetricsTab as it has no filter state,
  # but we must handle it explicitly to avoid the catch-all silently ignoring it.
  def update(%{clear_filters: true}, socket) do
    {:ok, socket}
  end

  def update(%{timeline_zoom: %{"from" => from_iso, "to" => to_iso}}, socket) do
    # Forwarded from parent LiveView (JS hooks pushEvent to parent, not component)
    socket = handle_timeline_zoom(socket, from_iso, to_iso)
    {:ok, socket}
  end

  def update(%{set_time_range: time_range}, socket) when is_integer(time_range) do
    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:custom_range, false)
      |> assign(:time_range_minutes, time_range)
      |> assign(:filter_errors, %{})
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_timeline_data()

    {:ok, socket}
  end

  def update(%{set_time_range: :custom}, socket) do
    filter_errors =
      FilterHelpers.validate_date_range_fields(
        socket.assigns.filter_errors,
        socket.assigns.date_from,
        socket.assigns.date_to
      )

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:custom_range, true)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_timeline_data()
      else
        socket
      end

    {:ok, socket}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> then(fn s ->
        # Only assign these on initial mount (when passed from parent).
        # send_update calls (e.g. set_time_range) won't include them.
        if Map.has_key?(assigns, :tenant_id) do
          s
          |> assign(:tenant_id, assigns.tenant_id)
          |> assign(:current_user, assigns.current_user)
          |> assign(:timezone, assigns[:timezone] || "UTC")
          |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
          |> assign(:paused_at, assigns[:paused_at])
          |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
        else
          s
        end
      end)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    if socket.assigns.initialized do
      socket
    else
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""
      initial_timeline_graph = assigns[:initial_timeline_graph] || "response_time"
      timezone = assigns[:timezone] || "UTC"

      {initial_date_from, initial_date_to} =
        if initial_time_range == :custom do
          FilterHelpers.default_custom_date_range(initial_date_from, initial_date_to, timezone)
        else
          {initial_date_from, initial_date_to}
        end

      initial_filter_errors =
        if initial_time_range == :custom do
          FilterHelpers.validate_date_range_fields(%{}, initial_date_from, initial_date_to)
        else
          %{}
        end

      time_range_minutes =
        effective_minutes(initial_time_range, initial_date_from, initial_date_to, timezone)

      socket
      |> assign(:initialized, true)
      |> assign(:time_range, initial_time_range)
      |> assign(:custom_range, initial_time_range == :custom)
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:time_range_minutes, time_range_minutes)
      |> assign(:timeline_graph, initial_timeline_graph)
      |> load_pool_data()
      |> load_timeline_data()
    end
  end

  defp effective_minutes(:custom, date_from, date_to, timezone) do
    DatetimeHelpers.get_time_range_minutes(:custom, date_from, date_to, timezone, 60)
  end

  defp effective_minutes(minutes, _date_from, _date_to, _timezone) when is_integer(minutes) do
    minutes
  end

  defp effective_minutes(_, _, _, _), do: 60

  defp load_pool_data(socket) do
    tenant_id = socket.assigns.tenant_id

    # Get pool statistics from the streaming substrate.
    pool_stats = PoolStats.get_stats()

    # Get detailed HTTP/2 connection stats (includes live/dead status)
    http2_stats = PoolStats.get_http2_connection_stats()

    # Get tenant pool configuration
    pool_config =
      if tenant_id do
        Settings.get_pool_config(tenant_id)
      else
        Settings.Defaults.pool_defaults()
      end

    # `pool_stats.pools` is already the union of `H1ConnectionPool.list_pools/0`
    # (protocol :http1) and `H2ConnectionHolder.list_holders/0` (protocol :http2)
    # — the same registries the streaming path uses. Since the legacy Mint pools
    # were removed, this is the single source; re-querying the registries
    # separately here would count every live pool/holder twice.
    pools_by_hostport =
      pool_stats.pools
      |> Enum.filter(fn pool -> pool.tenant_id == tenant_id end)
      |> Enum.group_by(&{&1.host, &1.port})

    all_hostports = MapSet.new(Map.keys(pools_by_hostport))

    # Filter pools for current tenant with live connection counts
    tenant_pools =
      all_hostports
      |> Enum.map(fn {host, port} ->
        pools = Map.get(pools_by_hostport, {host, port}, [])
        http1_pools = Enum.filter(pools, &(&1.protocol == :http1))

        # Count live HTTP/1.1 pools (check if process exists)
        http1_live =
          Enum.count(http1_pools, fn pool ->
            case pool.pool_name do
              name when is_atom(name) and not is_nil(name) -> Process.whereis(name) != nil
              pid when is_pid(pid) -> Process.alive?(pid)
              _ -> false
            end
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
    {perf_from, perf_to} = get_timeline_date_range(socket)
    perf_metrics = load_performance_metrics(tenant_id, perf_from, perf_to)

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
    {:noreply, assign(socket, :pools_page, SafeParams.to_page(page))}
  end

  def handle_event("sort_pools", %{"field" => field, "direction" => direction}, socket) do
    with {:ok, field_atom} <- validate_atom(field, @valid_sort_fields),
         {:ok, dir_atom} <- validate_atom(direction, @valid_sort_directions) do
      {:noreply,
       socket
       |> assign(:sort_field, field_atom)
       |> assign(:sort_direction, dir_atom)}
    else
      :error -> {:noreply, socket}
    end
  end

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        timezone
      )

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:custom_range, true)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})

    notify_parent(
      {:url_params_changed,
       %{"time_range" => "custom", "date_from" => date_from, "date_to" => date_to}}
    )

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = SafeParams.to_time_range(time_range_str)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:time_range_minutes, time_range)
      |> assign(:custom_range, false)
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_timeline_data()

    notify_parent({:url_params_changed, %{"time_range" => time_range_str}})

    {:noreply, socket}
  end

  def handle_event("change_metrics_date_range", %{"metrics_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_metrics_date_range", %{"metrics_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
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

  @impl true
  def handle_async(:load_timeline, {:ok, {:ok, result}}, socket) do
    %{graph_type: graph_type, buckets: buckets, from: from, to: to} = result
    total_count = length(buckets)

    socket =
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

    {:noreply, socket}
  end

  @impl true
  def handle_async(:load_timeline, {:ok, {:error, reason}}, socket) do
    Logger.error("Failed to load metric snapshots: #{inspect(reason)}")

    socket =
      socket
      |> assign(:timeline_loading, false)
      |> push_event("timeline:error", %{message: "Failed to load timeline data"})

    {:noreply, socket}
  end

  @impl true
  def handle_async(:load_timeline, {:exit, reason}, socket) do
    Logger.error("Timeline load task crashed: #{inspect(reason)}")
    {:noreply, assign(socket, :timeline_loading, false)}
  end

  defp validate_atom(value, allowlist) do
    atom = String.to_existing_atom(value)
    if atom in allowlist, do: {:ok, atom}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp handle_timeline_zoom(socket, from_iso, to_iso) do
    with {:ok, from, _} <- DateTime.from_iso8601(from_iso),
         {:ok, to, _} <- DateTime.from_iso8601(to_iso) do
      diff_seconds = DateTime.diff(to, from, :second)
      minutes = max(1, div(diff_seconds, 60))

      # Format as datetime-local strings for the date picker inputs
      date_from = FilterHelpers.format_datetime_local(from, socket.assigns.timezone)
      date_to = FilterHelpers.format_datetime_local(to, socket.assigns.timezone)

      socket =
        socket
        |> assign(:time_range, :custom)
        |> assign(:custom_range, true)
        |> assign(:date_from, date_from)
        |> assign(:date_to, date_to)
        |> assign(:time_range_minutes, minutes)
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_timeline_data()

      notify_parent(
        {:url_params_changed,
         %{"time_range" => "custom", "date_from" => date_from, "date_to" => date_to}}
      )

      socket
    else
      _ -> socket
    end
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    if map_size(filter_errors) == 0 do
      timezone = socket.assigns.timezone
      time_range_minutes = effective_minutes(:custom, date_from, date_to, timezone)

      socket =
        socket
        |> assign(:time_range_minutes, time_range_minutes)
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_timeline_data()

      notify_parent({:url_params_changed, %{"date_from" => date_from, "date_to" => date_to}})

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # Converts a UTC DateTime to a datetime-local string in the user's timezone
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
      h2_acquire_latency: empty_stats,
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
      streams_queued: 0,
      streams_dequeued: 0,
      http2_streams_refused: 0,
      stream_budget_exhausted: 0,
      stream_budget_decreases: 0,
      stream_budget_increases: 0,
      stream_budget_reclaimed: 0,
      http2_rst_stream_flow_timeout: 0,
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
      total_overhead: %{avg: 0, p95: 0},
      # Per-protocol overhead
      h1_overhead: %{avg: 0, p95: 0},
      h2_overhead: %{avg: 0, p95: 0},
      h1_response_time: %{avg: 0, p95: 0},
      h2_response_time: %{avg: 0, p95: 0},
      # HTTP/2 hot path metrics
      h2_hot_path: %{
        hpax_decode: %{avg: 0, p95: 0},
        upstream_call: %{avg: 0, p95: 0},
        hpax_encode: %{avg: 0, p95: 0},
        task_schedule: %{avg: 0, p95: 0},
        writer_completion: %{avg: 0, p95: 0}
      }
    }
  end

  defp load_performance_metrics(tenant_id, from_time, to_time) do
    # Load tenant-specific metrics (combines DB + in-memory)
    aggregated =
      if tenant_id do
        PerformanceMetrics.get_metrics_for_tenant(tenant_id, from: from_time, to: to_time)
      else
        PerformanceMetrics.get_global_metrics(from: from_time, to: to_time)
      end

    build_perf_metrics_from_aggregated(aggregated)
  rescue
    e ->
      Logger.error("Failed to load performance metrics: #{inspect(e)}")
      empty_perf_metrics()
  end

  # Format raw perf_metrics from broadcast into the structure expected by the template
  defp format_perf_metrics(aggregated) when is_map(aggregated) do
    build_perf_metrics_from_aggregated(aggregated)
  end

  # Shared builder: converts aggregated metrics map into the template-expected structure.
  # Used by both load_performance_metrics (from DB) and format_perf_metrics (from broadcast).
  defp build_perf_metrics_from_aggregated(nil), do: empty_perf_metrics()

  defp build_perf_metrics_from_aggregated(aggregated) do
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
        h2_acquire_latency: %{
          avg: round(aggregated.h2_acquire_latency_avg),
          p50: 0,
          p95: round(aggregated.h2_acquire_latency_p95),
          p99: 0,
          max: round(aggregated.h2_acquire_latency_max),
          count: aggregated.h2_acquire_latency_samples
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
        streams_queued: Map.get(aggregated, :inbound_http2_streams_queued, 0),
        streams_dequeued: Map.get(aggregated, :inbound_http2_streams_dequeued, 0),
        http2_streams_refused: aggregated.http2_streams_refused,
        stream_budget_exhausted: Map.get(aggregated, :stream_budget_exhausted, 0),
        stream_budget_decreases: Map.get(aggregated, :stream_budget_decreases, 0),
        stream_budget_increases: Map.get(aggregated, :stream_budget_increases, 0),
        stream_budget_reclaimed: Map.get(aggregated, :stream_budget_reclaimed, 0),
        http2_rst_stream_flow_timeout: Map.get(aggregated, :http2_rst_stream_flow_timeout, 0),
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
        },
        # Per-protocol overhead
        h1_overhead: %{
          avg: round(Map.get(aggregated, :h1_overhead_avg, 0.0)),
          p95: round(Map.get(aggregated, :h1_overhead_p95, 0.0))
        },
        h2_overhead: %{
          avg: round(Map.get(aggregated, :h2_overhead_avg, 0.0)),
          p95: round(Map.get(aggregated, :h2_overhead_p95, 0.0))
        },
        h1_response_time: %{
          avg: round(Map.get(aggregated, :h1_response_time_avg, 0.0)),
          p95: round(Map.get(aggregated, :h1_response_time_p95, 0.0))
        },
        h2_response_time: %{
          avg: round(Map.get(aggregated, :h2_response_time_avg, 0.0)),
          p95: round(Map.get(aggregated, :h2_response_time_p95, 0.0))
        },
        # HTTP/2 hot path metrics
        h2_hot_path: %{
          hpax_decode: %{
            avg: round(Map.get(aggregated, :h2_hpax_decode_avg, 0.0)),
            p95: round(Map.get(aggregated, :h2_hpax_decode_p95, 0.0))
          },
          upstream_call: %{
            avg: round(Map.get(aggregated, :h2_upstream_call_avg, 0.0)),
            p95: round(Map.get(aggregated, :h2_upstream_call_p95, 0.0))
          },
          hpax_encode: %{
            avg: round(Map.get(aggregated, :h2_hpax_encode_avg, 0.0)),
            p95: round(Map.get(aggregated, :h2_hpax_encode_p95, 0.0))
          },
          task_schedule: %{
            avg: round(Map.get(aggregated, :h2_task_schedule_avg, 0.0)),
            p95: round(Map.get(aggregated, :h2_task_schedule_p95, 0.0))
          },
          writer_completion: %{
            avg: round(Map.get(aggregated, :h2_writer_completion_avg, 0.0)),
            p95: round(Map.get(aggregated, :h2_writer_completion_p95, 0.0))
          }
        }
      }
    end
  end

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

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824 do
    "#{Float.round(bytes / 1_073_741_824, 1)} GB"
  end

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 1)} MB"
  end

  def format_bytes(bytes) when is_integer(bytes) and bytes >= 1_024 do
    "#{Float.round(bytes / 1_024, 1)} KB"
  end

  def format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  def format_bytes(_), do: "-"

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

  defp load_timeline_data(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id && connected?(socket) do
      graph_type = socket.assigns.timeline_graph
      {from, to} = get_timeline_date_range(socket)

      socket
      |> assign(:timeline_loading, true)
      |> start_async(:load_timeline, fn ->
        case load_metric_snapshots(tenant_id, from, to) do
          {:ok, snapshots} ->
            buckets = format_snapshots_as_buckets(graph_type, snapshots)
            {:ok, %{graph_type: graph_type, buckets: buckets, from: from, to: to}}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      socket
    end
  end

  # While paused the timeline ends at the pause anchor, so reopening the tab
  # redraws the same window instead of scrolling on to fresh snapshots.
  defp get_timeline_date_range(socket) do
    paused_at = socket.assigns[:paused_at]

    case socket.assigns.time_range do
      :custom ->
        DatetimeHelpers.calculate_date_range(
          :custom,
          socket.assigns.date_from,
          socket.assigns.date_to,
          socket.assigns.timezone
        )
        |> case do
          {%DateTime{} = from, %DateTime{} = to} ->
            FrozenWindow.cap_range({from, to}, paused_at)

          _ ->
            FrozenWindow.relative_range(60, paused_at)
        end

      _ ->
        FrozenWindow.relative_range(socket.assigns.time_range_minutes, paused_at)
    end
  end

  defp load_metric_snapshots(tenant_id, from, to) do
    snapshots =
      PerformanceMetricSnapshot.for_tenant_in_range!(
        %{tenant_id: tenant_id, from_time: from, to_time: to},
        actor: ReactiveProxy.SystemActor.new(),
        tenant: tenant_id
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

  defp initial_memory_pressure do
    {available, total} = MemoryPressure.read_system_memory()
    window_bytes = FlowControlConfig.effective_window_bytes()
    %{window_bytes: window_bytes, available_bytes: available, total_bytes: total}
  end

  defp initial_stream_budget do
    initial = StreamBudget.initial_budget()
    stats = StreamBudget.stats()
    total_active = Enum.reduce(stats, 0, fn %{active: a}, acc -> acc + a end)

    current_budget =
      case stats do
        [] -> initial
        tenants -> Enum.min_by(tenants, & &1.budget) |> Map.get(:budget)
      end

    %{
      active_streams: total_active,
      budget: current_budget,
      initial: initial,
      tenant_count: length(stats),
      reclaimed: StreamBudget.total_reclaimed()
    }
  end
end
