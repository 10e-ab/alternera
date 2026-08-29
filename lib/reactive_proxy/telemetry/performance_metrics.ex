defmodule ReactiveProxy.Telemetry.PerformanceMetrics do
  @moduledoc """
  Performance telemetry for debugging bottlenecks.

  Metrics collection is **enabled by default** since the performance impact is
  minimal (telemetry events are emitted anyway, we just collect and aggregate them).

  Provides real-time metrics for:
  - Database connection pools (Repo + TrafficRepo)
  - Inbound connections (client acceptor workers)
  - Outbound connection pools (NimblePool/Mint)
  - Hot path timing (request processing phases)
  - Queue pressure monitoring (rolling window sampling)

  ## Usage

      # Print summary report (includes queue pressure analysis)
      ReactiveProxy.Telemetry.PerformanceMetrics.report()

      # Get raw pool stats (useful during load)
      ReactiveProxy.Telemetry.PerformanceMetrics.pool_stats()

      # View detailed queue pressure analysis
      ReactiveProxy.Telemetry.PerformanceMetrics.queue_pressure_summary()

      # Get raw queue history for custom analysis
      ReactiveProxy.Telemetry.PerformanceMetrics.get_queue_history(30_000)  # last 30s

      # Disable collection (rarely needed)
      ReactiveProxy.Telemetry.PerformanceMetrics.disable()

      # Re-enable if previously disabled
      ReactiveProxy.Telemetry.PerformanceMetrics.enable()

  ## Periodic Monitoring

      # Start periodic reporting (every 5 seconds)
      ReactiveProxy.Telemetry.PerformanceMetrics.start_periodic(5000)

      # Stop periodic reporting
      ReactiveProxy.Telemetry.PerformanceMetrics.stop_periodic()

  ## Queue Pressure Monitoring

  Queue sampling is enabled by default. It captures snapshots every 100ms and
  keeps the last 60 seconds of samples. This allows you to see:
  - Maximum queue depth reached during load
  - Average and P95 queue depths
  - Which pools experienced queuing (DB, inbound, outbound)
  - Timeline of high-queue periods
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.AcceptWorkerSupervisor
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.ExchangeBuffer
  alias ReactiveProxy.Proxy.FlowControl.Config, as: FlowControlConfig
  alias ReactiveProxy.Proxy.MemoryPressure
  alias ReactiveProxy.Proxy.StreamBudget
  alias ReactiveProxy.Proxy.Streaming.PoolStats
  alias ReactiveProxy.Settings.Defaults, as: SettingsDefaults
  alias ReactiveProxy.StreamBuffer

  @name __MODULE__

  # Telemetry events to track
  @hot_path_events [
    # Existing pool/SSL events
    [:reactive_proxy, :pool, :checkout],
    # HTTP/2 holder acquire (H2ConnectionHolder.acquire/5 span)
    [:reactive_proxy, :streaming, :h2_holder, :acquire],
    [:reactive_proxy, :pool, :connect],
    [:reactive_proxy, :pool, :request],
    [:reactive_proxy, :pool, :idle_timeout],
    [:reactive_proxy, :pool, :connection_closed],
    [:reactive_proxy, :pool, :goaway],
    [:reactive_proxy, :ssl, :client_handshake],
    [:reactive_proxy, :ssl, :cert_lookup],
    # Hot path events
    [:reactive_proxy, :hot_path, :authentication],
    [:reactive_proxy, :hot_path, :test_matching],
    [:reactive_proxy, :hot_path, :request_prep],
    [:reactive_proxy, :hot_path, :request_prep_breakdown],
    [:reactive_proxy, :hot_path, :broadcast_request],
    [:reactive_proxy, :hot_path, :total_request],
    [:reactive_proxy, :hot_path, :response_processing],
    [:reactive_proxy, :hot_path, :response_send],
    [:reactive_proxy, :hot_path, :request_complete],
    [:reactive_proxy, :hot_path, :connect_setup],
    # HTTP/2 streaming response events
    [:reactive_proxy, :hot_path, :streaming_headers_send],
    [:reactive_proxy, :hot_path, :streaming_data_send],
    [:reactive_proxy, :hot_path, :streaming_complete],
    [:reactive_proxy, :hot_path, :h2_task_schedule_delay],
    [:reactive_proxy, :hot_path, :h2_message_queue_delay],
    [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
    # HPAX encode/decode and upstream call timing
    [:reactive_proxy, :hot_path, :hpax_direct_headers],
    [:reactive_proxy, :hot_path, :hpax_decode],
    [:reactive_proxy, :hot_path, :upstream_call],
    # HTTP/2 request build and writer metrics
    [:reactive_proxy, :hot_path, :h2_request_build],
    [:reactive_proxy, :hot_path, :h2_writer_completion],
    # Routing rules events (already exist in RoutingRuleEngine)
    [:reactive_proxy, :routing_rules, :apply, :stop],
    # Detailed routing rules evaluation events
    [:reactive_proxy, :routing_rules, :evaluate, :compiled],
    [:reactive_proxy, :routing_rules, :evaluate, :interpreted],
    # HTTP/2 connection management events
    [:reactive_proxy, :outbound, :http2, :connection_created],
    [:reactive_proxy, :outbound, :http2, :connections_exhausted],
    [:reactive_proxy, :outbound, :http2, :fallback_to_http1],
    # HTTP/2 queue waiting events
    [:reactive_proxy, :outbound, :http2, :queue_wait_start],
    [:reactive_proxy, :outbound, :http2, :queue_wait_success],
    [:reactive_proxy, :outbound, :http2, :queue_wait_timeout],
    # HTTP/2 stream contention and retry events
    [:reactive_proxy, :outbound, :http2, :stream_contention],
    [:reactive_proxy, :outbound, :http2, :immediate_retry_success],
    [:reactive_proxy, :outbound, :http2, :post_queue_retry_success],
    # HTTP/2 pool mailbox depth tracking
    [:reactive_proxy, :outbound, :http2, :pool_mailbox],
    [:reactive_proxy, :outbound, :http2, :mailbox_full],
    [:reactive_proxy, :outbound, :http2, :pool_fallback],
    [:reactive_proxy, :outbound, :http2, :pool_cleanup],
    # ExchangeBuffer adaptive bulk insert events
    [:reactive_proxy, :exchange_buffer, :insert],
    [:reactive_proxy, :exchange_buffer, :flush],
    [:reactive_proxy, :exchange_buffer, :mode_change],
    [:reactive_proxy, :exchange_buffer, :error],
    # Inbound HTTP/2 pending stream queue
    [:reactive_proxy, :inbound, :http2, :stream_queued],
    [:reactive_proxy, :inbound, :http2, :stream_dequeued],
    # Inbound HTTP/2 max_concurrent_streams enforcement
    [:reactive_proxy, :inbound, :http2, :stream_refused],
    # Inbound HTTP/2 max_concurrent_streams SETTINGS update from StreamBudget
    [:reactive_proxy, :inbound, :http2, :max_streams_update],
    # StreamBudget adaptive concurrency events
    [:reactive_proxy, :stream_budget, :exhausted],
    [:reactive_proxy, :stream_budget, :decrease],
    [:reactive_proxy, :stream_budget, :increase],
    # Claimant janitor released claims a dead process never returned —
    # signals something killed handlers holding budget slots mid-request
    [:reactive_proxy, :stream_budget, :reclaimed],
    # H2StreamWriter RST_STREAM on flow control timeout
    [:reactive_proxy, :inbound, :http2, :rst_stream_flow_timeout],
    # HTTP/1.1 pool connection reuse tracking
    [:reactive_proxy, :pool, :connection_decision],
    # HTTP/1.1 pool checkin tracking
    [:reactive_proxy, :pool, :checkin_event],
    # WebSocket events
    [:reactive_proxy, :websocket, :upgrade],
    [:reactive_proxy, :websocket, :upgrade_failed],
    [:reactive_proxy, :websocket, :connection],
    [:reactive_proxy, :websocket, :message],
    [:reactive_proxy, :websocket, :closed],
    [:reactive_proxy, :websocket, :rejected],
    # HTTP/2 outbound flow control events (proxy receiving responses from backend)
    [:reactive_proxy, :flow_control, :window_update],
    [:reactive_proxy, :flow_control, :window_update_failed],
    [:reactive_proxy, :flow_control, :window_update_received],
    [:reactive_proxy, :flow_control, :buffer_alarm],
    [:reactive_proxy, :flow_control, :backpressure],
    # HTTP/2 inbound flow control events (proxy receiving request bodies from clients)
    [:reactive_proxy, :inbound_flow_control, :window_update],
    [:reactive_proxy, :inbound_flow_control, :buffer_alarm],
    # HTTP/2 outbound body streaming events (proxy sending request bodies to backend)
    [:reactive_proxy, :outbound_body, :chunk_sent],
    [:reactive_proxy, :outbound_body, :chunk_buffered],
    [:reactive_proxy, :outbound_body, :chunk_error],
    [:reactive_proxy, :outbound_body, :buffer_flush_start],
    [:reactive_proxy, :outbound_body, :streaming_started],
    [:reactive_proxy, :outbound_body, :streaming_complete],
    [:reactive_proxy, :outbound_body, :streaming_timeout],
    # Inline body sending (small bodies sent directly, not through streaming)
    [:reactive_proxy, :outbound_body, :inline_sent],
    # HTTP/2 time to first byte (status response received)
    [:reactive_proxy, :outbound, :http2, :ttfb],
    # Connection admission control events
    [:reactive_proxy, :connection_admission, :admitted],
    [:reactive_proxy, :connection_admission, :rejected],
    [:reactive_proxy, :accept_worker, :rejected],
    # Connection closed events (for debugging)
    [:reactive_proxy, :connection, :closed],
    # Per-request proxy overhead (computed as total - outbound)
    [:reactive_proxy, :hot_path, :proxy_overhead]
  ]

  # DB Connection telemetry events
  @db_events [
    [:reactive_proxy, :repo, :query],
    [:reactive_proxy, :traffic_repo, :query]
  ]

  # Queue sampling configuration
  # Sample interval: how often to capture queue depths
  @queue_sample_interval_ms 500
  # Window size: keep 60 seconds of samples (120 samples at 500ms interval)
  @queue_window_size 120
  # Flush metrics to database every 60 seconds
  @flush_interval_ms 60_000
  # Broadcast pool stats every 5 seconds
  @pool_stats_broadcast_interval_ms 5_000
  defstruct [
    :enabled,
    :metrics,
    :periodic_timer,
    :start_time,
    # Rolling window of queue samples as an :queue deque of
    # {timestamp_ms, queue_snapshot}. FIFO order: front = oldest.
    :queue_history,
    # Current length of queue_history. Tracked explicitly because :queue.len/1
    # is O(N); we need to check size every tick to enforce @queue_window_size.
    :queue_history_size,
    # Timer for periodic queue sampling
    :queue_sample_timer,
    # Track tenants that have been active (for broadcasting zeros when idle)
    :active_tenants,
    # When true, periodic flush skips reset so metrics accumulate (for load testing)
    hold_metrics: false
    # Note: flush_timer is NOT stored in state - we use fire-and-forget scheduling
    # like other robust schedulers in this codebase (see temp_file_cleanup.ex)
  ]

  # ------------------------------------------------------------------
  # Client API
  # ------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @doc "Enable metrics collection"
  def enable do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :enable)
    end
  end

  @doc "Disable metrics collection and clear data"
  def disable do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :disable)
    end
  end

  @doc """
  Reset metrics without disabling.
  Flushes current metrics to the database before resetting.
  """
  def reset do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :reset, 30_000)
    end
  end

  @doc """
  Hold metrics across periodic flushes (for load testing).
  When enabled, periodic flushes save to DB but don't reset in-memory metrics.
  This allows metrics to accumulate across multiple flush intervals.
  Call release_metrics/0 to return to normal behavior.
  """
  def hold_metrics do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :hold_metrics)
    end
  end

  @doc """
  Release held metrics and return to normal periodic reset behavior.
  """
  def release_metrics do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :release_metrics)
    end
  end

  @doc """
  Flush current metrics to the database without resetting.
  Creates snapshots for each tenant with metrics data.
  Returns {:ok, count} where count is the number of snapshots created.
  """
  def flush_to_db do
    case ensure_started() do
      :disabled -> {:ok, 0}
      :ok -> GenServer.call(@name, :flush_to_db, 30_000)
    end
  end

  @doc "Get current metrics data"
  def get_metrics do
    case ensure_started() do
      :disabled -> reset_metrics()
      :ok -> GenServer.call(@name, :get_metrics)
    end
  end

  @doc """
  Get metrics for a specific tenant combining DB snapshots and current in-memory data.

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional, defaults to now
  - `:include_current` - Include current in-memory buffer, defaults to true

  Returns a map with aggregated statistics for the time range.
  """
  def get_metrics_for_tenant(tenant_id, opts \\ []) do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        to_time = Keyword.get(opts, :to)
        include_current = Keyword.get(opts, :include_current, true)

        # Get historical snapshots from DB
        db_snapshots = load_db_snapshots(tenant_id, from_time, to_time)

        # Get current in-memory metrics if requested
        current_metrics =
          if include_current do
            GenServer.call(@name, {:get_tenant_metrics, tenant_id})
          else
            nil
          end

        # Combine and aggregate
        aggregate_metrics(db_snapshots, current_metrics)
    end
  end

  @doc """
  Get metrics for all tenants within a time range.
  Useful for global monitoring view.

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional
  """
  def get_global_metrics(opts \\ []) do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        to_time = Keyword.get(opts, :to)
        include_current = Keyword.get(opts, :include_current, true)

        # Get all tenants with metrics in the time range
        db_snapshots = load_all_db_snapshots(from_time, to_time)

        # Get current in-memory metrics
        current_metrics =
          if include_current do
            GenServer.call(@name, :get_metrics)
          else
            nil
          end

        # Aggregate globally
        aggregate_global_metrics(db_snapshots, current_metrics)
    end
  end

  @doc "Print a comprehensive performance report"
  def report do
    if enabled?() do
      pool_stats = pool_stats()
      metrics = get_metrics()
      queue_history = get_queue_history()

      IO.puts("\n" <> String.duplicate("=", 70))
      IO.puts("  PERFORMANCE METRICS REPORT")
      IO.puts(String.duplicate("=", 70))

      report_configuration()
      report_pool_stats(pool_stats)
      report_pool_connection_decisions(metrics)
      report_timing_metrics(metrics)
      report_db_queue_metrics(metrics)
      report_flow_control_metrics(metrics)

      # Include queue pressure analysis if samples are available
      if queue_history.samples != [] do
        IO.puts("\n  QUEUE PRESSURE SUMMARY")
        IO.puts("  " <> String.duplicate("-", 40))
        report_queue_pressure_inline(queue_history.analysis)
      end

      # Report proxy overhead from direct per-request samples
      overhead_samples = extract_values(Map.get(metrics, :proxy_overhead, []))
      report_proxy_overhead(overhead_samples)

      # Per-protocol overhead comparison
      h1_overhead = extract_values(Map.get(metrics, :proxy_overhead_h1, []))
      h2_overhead = extract_values(Map.get(metrics, :proxy_overhead_h2, []))
      report_per_protocol_overhead(h1_overhead, h2_overhead)

      IO.puts(String.duplicate("=", 70) <> "\n")
      :ok
    else
      IO.puts("\n" <> String.duplicate("=", 70))
      IO.puts("  PERFORMANCE METRICS DISABLED")
      IO.puts("  Requires PRO license or config :reactive_proxy, :features, %{metrics: true}")
      IO.puts(String.duplicate("=", 70) <> "\n")
      :disabled
    end
  end

  @doc "Get real-time pool statistics (useful during load testing)"
  def pool_stats do
    case ensure_started() do
      :disabled ->
        %{database: %{}, inbound: %{}, outbound: %{}}

      :ok ->
        %{
          database: get_database_pool_stats(),
          inbound: get_inbound_pool_stats(),
          outbound: get_outbound_pool_stats()
        }
    end
  end

  @doc "Start periodic reporting at the given interval (ms)"
  def start_periodic(interval_ms \\ 5000) do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, {:start_periodic, interval_ms})
    end
  end

  @doc "Stop periodic reporting"
  def stop_periodic do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :stop_periodic)
    end
  end

  @doc """
  Get queue history for analysis.
  Returns samples from the last `window_ms` milliseconds (default: 60000ms = 60s).

  Returns a map with:
  - :samples - list of {timestamp_ms, snapshot} tuples
  - :analysis - computed statistics (min, max, avg, p95, etc.)
  """
  def get_queue_history(window_ms \\ 60_000) do
    case ensure_started() do
      :disabled -> %{samples: [], analysis: %{}}
      :ok -> GenServer.call(@name, {:get_queue_history, window_ms})
    end
  end

  @doc """
  Get a summary of queue pressure from the sampling window.
  Useful for understanding if queuing occurred during load.
  """
  def queue_pressure_summary do
    case get_queue_history() do
      %{samples: []} ->
        if enabled?() do
          IO.puts("No queue samples available. Call enable() first.")
        else
          IO.puts(
            "PerformanceMetrics disabled. Requires PRO license or config :reactive_proxy, :features, %{metrics: true}"
          )
        end

        :no_data

      %{samples: samples, analysis: analysis} ->
        print_queue_pressure_report(samples, analysis)
        :ok
    end
  end

  @doc """
  Returns a structured, JSON-serializable summary of the current accumulated metrics.

  Useful for capturing server-side telemetry at the end of a load test run.
  The returned map contains pool lifecycle counters, timing percentiles,
  and database queue time stats.

  Returns `nil` if metrics collection is disabled.
  """
  def get_metrics_summary do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        metrics = GenServer.call(@name, :get_metrics)
        build_metrics_summary(metrics)
    end
  end

  defp build_metrics_summary(metrics) do
    %{
      "pool" => %{
        "http2_connections_created" => metrics.http2_connections_created,
        "http2_connections_exhausted" => metrics.http2_connections_exhausted,
        "http2_pool_cleanups" => metrics.http2_pool_cleanups,
        "http2_pool_sparse_indices" => metrics.http2_pool_sparse_indices,
        "http2_pool_fallback_found" => metrics.http2_pool_fallback_found,
        "http2_pool_fallback_all_full" => metrics.http2_pool_fallback_all_full,
        "http2_mailbox_full_count" => metrics.http2_mailbox_full_count,
        "http2_stream_contention" => metrics.http2_stream_contention_count,
        "http2_queue_wait_success" => metrics.http2_queue_wait_success,
        "http2_queue_wait_timeout" => metrics.http2_queue_wait_timeout,
        "http2_immediate_retry_success" => metrics.http2_immediate_retry_success,
        "idle_timeout_count" => metrics.idle_timeout_count,
        "connection_closed_count" => metrics.connection_closed_count,
        "http2_goaway_count" => metrics.http2_goaway_count,
        "http2_fallback_reasons" =>
          Map.new(metrics.http2_fallback_reasons, fn {k, v} -> {to_string(k), v} end)
      },
      "timing" => %{
        "total_request" => summarize_timing(metrics.total_request),
        "total_request_h1" => summarize_timing(metrics.total_request_h1),
        "total_request_h2" => summarize_timing(metrics.total_request_h2),
        "connect_http1" => summarize_timing(metrics.connect_http1),
        "connect_http2" => summarize_timing(metrics.connect_http2),
        "h2_acquire" => summarize_timing(Map.get(metrics, :h2_acquire, [])),
        "request_http1" => summarize_timing(metrics.request_http1),
        "request_http2" => summarize_timing(metrics.request_http2),
        "authentication" => summarize_timing(metrics.authentication),
        "cert_lookup_ets" => summarize_timing(metrics.cert_lookup_ets),
        "h2_hpax_decode" => summarize_timing(Map.get(metrics, :hpax_decode, [])),
        "h2_hpax_encode" => summarize_timing(Map.get(metrics, :hpax_direct_headers, [])),
        "h2_upstream_call" => summarize_timing(Map.get(metrics, :upstream_call, [])),
        "h2_task_schedule" => summarize_timing(Map.get(metrics, :h2_task_schedule_delay, [])),
        "h2_writer_completion" => summarize_timing(Map.get(metrics, :h2_writer_completion, [])),
        "h2_message_queue_delay" =>
          summarize_timing(Map.get(metrics, :h2_message_queue_delay, []))
      },
      "db" => %{
        "main_queue_time" => summarize_timing(metrics.db_main_queue_time),
        "main_query_time" => summarize_timing(metrics.db_main_query_time),
        "traffic_queue_time" => summarize_timing(metrics.db_traffic_queue_time),
        "traffic_query_time" => summarize_timing(metrics.db_traffic_query_time)
      }
    }
  end

  defp summarize_timing([]), do: nil

  defp summarize_timing(samples) when is_list(samples) do
    values = extract_values(samples)

    if values == [] do
      nil
    else
      sorted = Enum.sort(values)
      count = length(sorted)
      sum = Enum.sum(sorted)
      avg = sum / count
      p50 = Enum.at(sorted, div(count, 2)) || 0
      p95 = Enum.at(sorted, max(round(count * 0.95) - 1, 0)) || 0
      p99 = Enum.at(sorted, max(round(count * 0.99) - 1, 0)) || 0
      max_val = List.last(sorted)

      %{
        "avg" => Float.round(avg / 1.0, 2),
        "p50" => p50 / 1.0,
        "p95" => p95 / 1.0,
        "p99" => p99 / 1.0,
        "max" => max_val / 1.0,
        "count" => count
      }
    end
  end

  # ------------------------------------------------------------------
  # GenServer Implementation
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    # Respect the operator's persisted enable/disable across restarts: this
    # process lives in a one_for_one supervisor, so a crash-restart is
    # invisible (no listener blip) and must not silently re-enable metrics
    # an operator explicitly turned off. Defaults to enabled.
    enabled = persisted_enabled?()

    # Attach telemetry handlers (enabled by default — the performance impact
    # is minimal since telemetry events are emitted anyway)
    if enabled, do: attach_handlers()

    # Lower fullsweep_after so this process reclaims binary references more often.
    # Default is 65535 minor GCs before a fullsweep — too high for a process that
    # accumulates millions of binary references (tenant_id UUIDs) between flushes.
    Process.flag(:fullsweep_after, 20)

    # Start queue sampling
    queue_timer =
      if enabled, do: Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

    # Start periodic DB flush timer (fire-and-forget, not stored in state)
    schedule_flush()

    # Start pool stats broadcast timer (fire-and-forget)
    schedule_pool_stats_broadcast()

    state = %__MODULE__{
      enabled: enabled,
      metrics: reset_metrics(),
      periodic_timer: nil,
      start_time: System.monotonic_time(:millisecond),
      queue_history: :queue.new(),
      queue_history_size: 0,
      queue_sample_timer: queue_timer,
      active_tenants: MapSet.new()
    }

    Logger.info("PerformanceMetrics started - flush every #{div(@flush_interval_ms, 1000)}s")

    {:ok, state}
  end

  @impl true
  def handle_call(:enable, _from, state) do
    persist_enabled(true)

    # Detach first to prevent duplicate handlers
    detach_handlers()
    attach_handlers()

    # Start queue sampling
    queue_timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

    new_state = %{
      state
      | enabled: true,
        metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond),
        queue_history: :queue.new(),
        queue_history_size: 0,
        queue_sample_timer: queue_timer
    }

    Logger.info("PerformanceMetrics enabled (with queue sampling)")
    {:reply, :ok, new_state}
  end

  def handle_call(:disable, _from, state) do
    persist_enabled(false)

    detach_handlers()

    if state.periodic_timer do
      Process.cancel_timer(state.periodic_timer)
    end

    if state.queue_sample_timer do
      Process.cancel_timer(state.queue_sample_timer)
    end

    # Note: We don't cancel flush_timer since we use fire-and-forget scheduling.
    # The periodic flush will continue to fire but will be a no-op with empty metrics.

    # Flush to DB before clearing metrics
    {count, snapshots, _updated_active_tenants} =
      do_flush_to_db(state.metrics, state.start_time, state.active_tenants)

    if count > 0 do
      Logger.info("PerformanceMetrics disabled: flushed #{count} tenant snapshots to DB")
      broadcast_metrics_snapshot(snapshots)
    else
      Logger.info("PerformanceMetrics disabled")
    end

    new_state = %{
      state
      | enabled: false,
        metrics: reset_metrics(),
        periodic_timer: nil,
        queue_sample_timer: nil,
        active_tenants: MapSet.new()
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:reset, _from, state) do
    # Flush to DB before resetting
    {count, snapshots, updated_active_tenants} =
      do_flush_to_db(state.metrics, state.start_time, state.active_tenants)

    Logger.debug("PerformanceMetrics reset: flushed #{count} tenant snapshots to DB")

    # Broadcast to notify views
    if snapshots != [] do
      broadcast_metrics_snapshot(snapshots)
    end

    new_state = %{
      state
      | metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond),
        active_tenants: updated_active_tenants
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:hold_metrics, _from, state) do
    Logger.info("PerformanceMetrics: holding metrics (periodic flush will not reset)")
    {:reply, :ok, %{state | hold_metrics: true}}
  end

  def handle_call(:release_metrics, _from, state) do
    Logger.info("PerformanceMetrics: releasing metrics (periodic flush will reset)")
    {:reply, :ok, %{state | hold_metrics: false}}
  end

  def handle_call(:flush_to_db, _from, state) do
    # Manual flush: flush and reset metrics (same as periodic flush)
    # This prevents duplicates if periodic flush runs shortly after manual flush
    {count, snapshots, updated_active_tenants} =
      do_flush_to_db(state.metrics, state.start_time, state.active_tenants)

    # Broadcast to notify views (includes zeros for idle tenants)
    if snapshots != [] do
      broadcast_metrics_snapshot(snapshots)
    end

    # Reset metrics after manual flush (same as periodic flush)
    new_state = %{
      state
      | metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond),
        active_tenants: updated_active_tenants
    }

    {:reply, {:ok, count}, new_state}
  end

  def handle_call(:get_metrics, _from, state) do
    {:reply, state.metrics, state}
  end

  def handle_call({:get_tenant_metrics, tenant_id}, _from, state) do
    # Build a metrics map with only this tenant's data
    tenant_metrics = filter_metrics_for_tenant(state.metrics, tenant_id)
    {:reply, tenant_metrics, state}
  end

  def handle_call({:start_periodic, interval_ms}, _from, state) do
    if state.periodic_timer do
      Process.cancel_timer(state.periodic_timer)
    end

    timer = Process.send_after(self(), :periodic_report, interval_ms)
    {:reply, :ok, %{state | periodic_timer: timer}}
  end

  def handle_call(:stop_periodic, _from, state) do
    if state.periodic_timer do
      Process.cancel_timer(state.periodic_timer)
    end

    {:reply, :ok, %{state | periodic_timer: nil}}
  end

  def handle_call({:get_queue_history, window_ms}, _from, state) do
    now = System.monotonic_time(:millisecond)
    cutoff = now - window_ms

    # Filter to samples within the window. :queue.to_list/1 yields samples in
    # FIFO (chronological) order, matching what the analyzer expects.
    samples =
      state.queue_history
      |> :queue.to_list()
      |> Enum.filter(fn {ts, _} -> ts >= cutoff end)

    analysis = analyze_queue_samples(samples)

    {:reply, %{samples: samples, analysis: analysis}, state}
  end

  @impl true
  def handle_info(:periodic_report, state) do
    if state.enabled do
      print_periodic_stats()
      timer = Process.send_after(self(), :periodic_report, 5000)
      {:noreply, %{state | periodic_timer: timer}}
    else
      {:noreply, %{state | periodic_timer: nil}}
    end
  end

  def handle_info(:sample_queues, state) do
    if state.queue_sample_timer do
      now = System.monotonic_time(:millisecond)
      snapshot = capture_queue_snapshot()

      # Enqueue newest at rear; drop oldest from front once we exceed the
      # window. Using :queue (two-list deque) + explicit size counter avoids
      # the O(N) list copy the prior Enum.take/2 did on every tick.
      queued = :queue.in({now, snapshot}, state.queue_history)

      {new_history, new_size} =
        if state.queue_history_size + 1 > @queue_window_size do
          {:queue.drop(queued), state.queue_history_size}
        else
          {queued, state.queue_history_size + 1}
        end

      timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

      {:noreply,
       %{
         state
         | queue_history: new_history,
           queue_history_size: new_size,
           queue_sample_timer: timer
       }}
    else
      {:noreply, state}
    end
  end

  def handle_info(:flush_to_db_periodic, state) do
    # Flush metrics to database and optionally reset counters
    # Use try/rescue to ensure we ALWAYS reschedule, even if flush fails
    new_state =
      try do
        {count, snapshots, updated_active_tenants} =
          do_flush_to_db(state.metrics, state.start_time, state.active_tenants)

        # Always broadcast if we have active tenants (includes zeros for idle tenants)
        if snapshots != [] do
          Logger.debug(
            "PerformanceMetrics periodic flush: saved #{count} snapshots, broadcasting #{Enum.count(snapshots)} updates"
          )

          broadcast_metrics_snapshot(snapshots)
        end

        # When hold_metrics is true (for load testing), skip reset to accumulate data
        if state.hold_metrics do
          %{state | active_tenants: updated_active_tenants}
        else
          # Reset metrics and start time for next interval
          %{
            state
            | metrics: reset_metrics(),
              start_time: System.monotonic_time(:millisecond),
              active_tenants: updated_active_tenants
          }
        end
      rescue
        error ->
          Logger.error("PerformanceMetrics periodic flush failed: #{inspect(error)}")
          # Always reset metrics even on failure to prevent unbounded memory growth.
          # Lost metrics are acceptable; an OOM crash is not.
          %{
            state
            | metrics: reset_metrics(),
              start_time: System.monotonic_time(:millisecond)
          }
      end

    # ALWAYS schedule next flush, regardless of success or failure
    # This is the robust pattern used by other schedulers (temp_file_cleanup, passthrough_stats)
    schedule_flush()

    # Force a fullsweep garbage collection after reset. The metrics lists contain
    # millions of {tenant_id, duration} tuples where tenant_id is a binary UUID.
    # Minor GC doesn't reclaim shared-heap binaries — only fullsweep does.
    # Without this, binary memory grows continuously over days of uptime.
    unless state.hold_metrics do
      :erlang.garbage_collect(self(), [{:type, :major}])
    end

    {:noreply, new_state}
  end

  def handle_info(:broadcast_pool_stats, state) do
    # Broadcast pool stats for all active tenants
    # Use try/catch (not just try/rescue) to handle both exceptions AND exits.
    # GenServer.call timeouts raise an :exit signal, not an Elixir exception,
    # so rescue alone would not catch them — causing PerformanceMetrics to crash.
    try do
      # Pass state.metrics so we can calculate tenant perf_metrics without GenServer.call
      broadcast_pool_stats_for_active_tenants(state.metrics)
    rescue
      error ->
        Logger.error("PerformanceMetrics pool stats broadcast failed: #{inspect(error)}")
    catch
      :exit, reason ->
        Logger.warning(
          "PerformanceMetrics pool stats broadcast exited (StreamBuffer overloaded?): #{inspect(reason)}"
        )
    end

    # ALWAYS schedule next broadcast, regardless of success or failure
    schedule_pool_stats_broadcast()

    {:noreply, state}
  end

  def handle_info({:telemetry_event, event_name, measurements, metadata}, state) do
    if state.enabled do
      new_metrics = record_metric(state.metrics, event_name, measurements, metadata)
      {:noreply, %{state | metrics: new_metrics}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ------------------------------------------------------------------
  # Pool Stats Functions
  # ------------------------------------------------------------------

  defp get_database_pool_stats do
    repos = [
      {:main, ReactiveProxy.Repo},
      {:traffic, ReactiveProxy.TrafficRepo}
    ]

    Enum.map(repos, fn {name, repo} ->
      stats = get_repo_stats(repo)
      {name, stats}
    end)
    |> Map.new()
  end

  defp get_repo_stats(repo) do
    # Get pool pid from repo's supervisor children
    [{_, pool_pid, _, _}] = Supervisor.which_children(repo)

    # Get connection metrics from DBConnection
    metrics = DBConnection.get_connection_metrics(pool_pid)

    # Aggregate the metrics
    Enum.reduce(metrics, %{ready: 0, queue: 0}, fn m, acc ->
      %{
        ready: acc.ready + Map.get(m, :ready_conn_count, 0),
        queue: acc.queue + Map.get(m, :checkout_queue_length, 0)
      }
    end)
  rescue
    e ->
      Logger.debug("Failed to get repo stats: #{inspect(e)}")
      %{ready: :error, queue: :error}
  end

  defp get_inbound_pool_stats do
    workers = AcceptWorkerSupervisor.worker_info()

    total_queue =
      workers
      |> Enum.filter(&(&1.status == :running))
      |> Enum.map(& &1.message_queue_len)
      |> Enum.sum()

    active_connections = ConnectionTracker.count()

    %{
      worker_count: length(workers),
      active_workers: Enum.count(workers, &(&1.status == :running)),
      total_message_queue: total_queue,
      active_connections: active_connections
    }
  rescue
    e ->
      Logger.debug("Failed to get inbound stats: #{inspect(e)}")
      %{worker_count: :error}
  end

  # Pool registries differ by path: the legacy pools register under an
  # atom name (resolved via `Process.whereis/1`), while the streaming
  # H1/H2 pools report their PID directly as `pool_name`
  # (`Streaming.PoolStats` sets `pool_name: p.pid`). `Process.whereis/1`
  # raises `ArgumentError` on a non-atom, which crashed the 5s pool-stats
  # broadcast for every streaming pool. Normalize both to a live pid (or
  # nil) so the collectors below can call `Process.info` / `:sys.get_state`.
  defp pool_pid(name) when is_atom(name) and not is_nil(name), do: Process.whereis(name)
  defp pool_pid(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid, else: nil)
  defp pool_pid(_), do: nil

  defp get_outbound_pool_stats do
    pool_stats = PoolStats.get_stats()

    # Get NimblePool stats for each pool if possible
    pools_with_stats =
      Enum.map(pool_stats.pools, fn pool ->
        pool_name = pool.pool_name

        # Try to get NimblePool process info
        case pool_pid(pool_name) do
          nil ->
            Map.put(pool, :status, :dead)

          pid ->
            case Process.info(pid, [:message_queue_len, :memory]) do
              nil ->
                Map.put(pool, :status, :dead)

              info ->
                pool
                |> Map.put(:status, :alive)
                |> Map.put(:message_queue_len, Keyword.get(info, :message_queue_len, 0))
                |> Map.put(:memory, Keyword.get(info, :memory, 0))
            end
        end
      end)

    total_queue =
      pools_with_stats
      |> Enum.filter(&(&1.status == :alive))
      |> Enum.map(&Map.get(&1, :message_queue_len, 0))
      |> Enum.sum()

    %{
      pool_count: pool_stats.pool_count,
      total_message_queue: total_queue,
      pools: pools_with_stats
    }
  rescue
    e ->
      Logger.debug("Failed to get outbound pool stats: #{inspect(e)}")
      %{pool_count: :error}
  end

  # ------------------------------------------------------------------
  # Metrics Recording
  # ------------------------------------------------------------------

  defp reset_metrics do
    %{
      # Timing samples (microseconds)
      # HTTP/1.1 outbound
      checkout_http1: [],
      connect_http1: [],
      request_http1: [],
      # HTTP/2 outbound
      h2_acquire: [],
      connect_http2: [],
      request_http2: [],
      # Inbound
      client_handshake: [],
      cert_lookup_ets: [],
      cert_lookup_genserver: [],
      authentication: [],
      test_matching: [],
      request_prep: [],
      # Request prep breakdown (HTTP/2 specific detailed timing)
      request_prep_routing_rules: [],
      request_prep_should_record: [],
      request_prep_broadcast: [],
      # Broadcast request breakdown
      broadcast_url_parse: [],
      broadcast_header_redact: [],
      broadcast_query_redact: [],
      broadcast_stream_buffer: [],
      broadcast_total: [],
      total_request: [],
      total_request_h1: [],
      total_request_h2: [],
      # Response processing breakdown
      resp_proc_total: [],
      resp_proc_body_capture: [],
      resp_proc_spy_eval: [],
      resp_proc_record_async: [],
      response_send: [],
      request_complete: [],
      proxy_overhead: [],
      proxy_overhead_h1: [],
      proxy_overhead_h2: [],
      connect_setup: [],
      routing_rules: [],
      # Detailed routing rules evaluation breakdown
      routing_rules_compiled: [],
      routing_rules_compiled_module_eval: [],
      routing_rules_compiled_transform: [],
      routing_rules_interpreted: [],
      routing_rules_interpreted_fetch: [],
      routing_rules_interpreted_match: [],
      routing_rules_interpreted_transform: [],
      # Detailed test matching breakdown
      test_matching_lookup: [],
      test_matching_match: [],
      test_matching_execute: [],
      test_matching_matched_count: 0,
      test_matching_not_matched_count: 0,
      # DB metrics per repo (microseconds, converted from Ecto native units)
      db_main_queue_time: [],
      db_main_query_time: [],
      db_traffic_queue_time: [],
      db_traffic_query_time: [],
      # Counters
      idle_timeout_count: 0,
      connection_closed_count: 0,
      http2_goaway_count: 0,
      # HTTP/1.1 pool connection decision counters
      pool_conn_fresh_worker: 0,
      pool_conn_scheme_mismatch: 0,
      pool_conn_host_mismatch: 0,
      pool_conn_port_mismatch: 0,
      pool_conn_mint_nil: 0,
      pool_conn_closed: 0,
      pool_conn_reused: 0,
      # HTTP/1.1 pool checkin counters
      pool_checkin_attempt: 0,
      pool_checkin_success: 0,
      pool_checkin_transfer_failed: 0,
      pool_checkin_invalid: 0,
      pool_checkin_closed: 0,
      # HTTP/2 streaming response metrics
      streaming_headers_total: [],
      streaming_headers_encode: [],
      streaming_headers_send: [],
      streaming_data_duration: [],
      streaming_data_bytes: [],
      streaming_data_chunks: 0,
      streaming_complete_total: [],
      streaming_complete_send: [],
      streaming_complete_record: [],
      streaming_complete_bytes: [],
      # HTTP/2 task scheduling and message queue delay
      h2_task_schedule_delay: [],
      h2_message_queue_delay: [],
      # HTTP/2 streaming message queue delays (status, headers, data)
      h2_stream_queue_status: [],
      h2_stream_queue_headers: [],
      h2_stream_queue_data: [],
      # HPAX encode/decode and upstream call timing
      hpax_direct_headers: [],
      hpax_decode: [],
      upstream_call: [],
      # HTTP/2 request build and writer metrics
      h2_request_build: [],
      h2_writer_completion: [],
      # HTTP/2 connection management counters
      http2_connections_created: 0,
      http2_connections_exhausted: 0,
      # HTTP/2 to HTTP/1.1 fallback reasons (map of reason => count)
      http2_fallback_reasons: %{},
      # HTTP/2 queue waiting metrics
      http2_queue_wait_count: 0,
      http2_queue_wait_success: 0,
      http2_queue_wait_timeout: 0,
      http2_queue_wait_times: [],
      # HTTP/2 stream contention and retry metrics
      http2_stream_contention_count: 0,
      http2_immediate_retry_success: 0,
      http2_immediate_retry_reasons: %{},
      http2_post_queue_retry_success: 0,
      # HTTP/2 pool mailbox depth tracking
      http2_pool_mailbox_depths: [],
      http2_mailbox_full_count: 0,
      http2_pool_fallback_found: 0,
      http2_pool_fallback_all_full: 0,
      # HTTP/2 pool lifecycle
      http2_pool_cleanups: 0,
      http2_pool_sparse_indices: 0,
      # ExchangeBuffer adaptive bulk insert metrics
      exchange_buffer_direct_inserts: 0,
      exchange_buffer_bulk_inserts: 0,
      exchange_buffer_direct_duration: [],
      exchange_buffer_bulk_duration: [],
      exchange_buffer_flush_count: 0,
      exchange_buffer_flush_sizes: [],
      exchange_buffer_flush_latencies: [],
      exchange_buffer_mode_changes: [],
      exchange_buffer_errors: %{},
      # Inbound HTTP/2 pending stream queue
      inbound_http2_streams_queued: 0,
      inbound_http2_streams_dequeued: 0,
      inbound_http2_pending_wait_times: [],
      # Inbound HTTP/2 max_concurrent_streams enforcement
      inbound_http2_streams_refused: 0,
      # StreamBudget adaptive concurrency
      stream_budget_exhausted: 0,
      stream_budget_decreases: 0,
      stream_budget_increases: 0,
      stream_budget_reclaimed: 0,
      # H2StreamWriter RST_STREAM on flow control timeout
      inbound_http2_rst_stream_flow_timeout: 0,
      # max_concurrent_streams updates from StreamBudget broadcasts
      inbound_http2_max_streams_updates: [],
      # Per-second request counts for peak RPS calculation
      # Map of {tenant_id, unix_second} => count
      rps_buckets: %{},
      # WebSocket metrics
      ws_upgrade_times: [],
      ws_upgrade_db_times: [],
      ws_upgrade_connect_times: [],
      ws_connections_opened: 0,
      ws_connections_closed: 0,
      ws_upgrade_failed: 0,
      ws_rejected: 0,
      ws_messages_client_to_server: 0,
      ws_messages_server_to_client: 0,
      ws_bytes_client_to_server: 0,
      ws_bytes_server_to_client: 0,
      # WebSocket forward latency (proxy processing overhead per message)
      ws_forward_latency_client_to_server: [],
      ws_forward_latency_server_to_client: [],
      # HTTP/2 flow control metrics (per-stream backpressure design)
      flow_control_window_updates: 0,
      flow_control_window_update_bytes: 0,
      flow_control_connection_only_updates: 0,
      # Per-stream design metrics
      flow_control_connection_immediate_updates: 0,
      flow_control_connection_immediate_bytes: 0,
      flow_control_stream_only_updates: 0,
      flow_control_stream_only_bytes: 0,
      flow_control_update_failures: 0,
      flow_control_buffer_alarms_triggered: 0,
      flow_control_buffer_alarms_cleared: 0,
      flow_control_backpressure_pause: 0,
      flow_control_backpressure_resume: 0,
      # Legacy metrics (for backwards compatibility)
      flow_control_mint_pending_bytes: 0,
      flow_control_actual_sent_bytes: 0,
      # WINDOW_UPDATE notification metrics (notify_window_update: true mode)
      flow_control_window_update_received: 0,
      flow_control_window_update_received_connection: 0,
      flow_control_window_update_received_stream: 0,
      flow_control_window_update_received_bytes: 0,
      # Inbound HTTP/2 flow control metrics (request bodies from clients)
      inbound_fc_window_updates: 0,
      inbound_fc_window_update_bytes: 0,
      inbound_fc_connection_updates: 0,
      inbound_fc_connection_bytes: 0,
      inbound_fc_stream_updates: 0,
      inbound_fc_stream_bytes: 0,
      inbound_fc_flush_updates: 0,
      inbound_fc_flush_bytes: 0,
      inbound_fc_buffer_alarms_triggered: 0,
      inbound_fc_buffer_alarms_cleared: 0,
      # Outbound HTTP/2 body streaming metrics (request bodies to backend)
      outbound_body_chunks_sent_direct: 0,
      outbound_body_chunks_sent_flushed: 0,
      outbound_body_bytes_sent_direct: 0,
      outbound_body_bytes_sent_flushed: 0,
      outbound_body_chunks_buffered: 0,
      outbound_body_bytes_buffered: 0,
      outbound_body_max_queue_depth: 0,
      outbound_body_chunk_errors: 0,
      outbound_body_buffer_flushes: 0,
      outbound_body_buffer_flush_bytes: 0,
      # Body streaming lifecycle
      outbound_body_streams_started: 0,
      outbound_body_streams_completed: 0,
      outbound_body_streams_errored: 0,
      outbound_body_streams_timeout: 0,
      outbound_body_streaming_durations: [],
      # Inline body sending (small bodies sent directly without streaming)
      outbound_body_inline_count: 0,
      outbound_body_inline_bytes: 0,
      outbound_body_inline_errors: 0,
      outbound_body_inline_durations: [],
      # HTTP/2 time to first byte (TTFB)
      http2_ttfb: [],
      # Connection admission control metrics
      connection_admission_admitted: 0,
      connection_admission_rejected_handshake_limit: 0,
      connection_admission_rejected_total_limit: 0,
      connection_admission_rejected_accept_worker: 0,
      connection_admission_max_pending: 0,
      # Connection close tracking (for debugging)
      connection_closed_protocol_detection: 0,
      connection_closed_direct_tls: 0,
      connection_closed_other: 0
    }
  end

  # HTTP/1.1 pool checkout (only HTTP/1.1 uses NimblePool checkout)
  defp record_metric(metrics, [:reactive_proxy, :pool, :checkout], %{duration: d}, meta) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:checkout_http1], &[{tenant_id, d} | &1])
  end

  # HTTP/2 holder acquire — the H2 counterpart of the pool checkout above.
  # Only successful acquires are sampled (parity with the H1 tile, which
  # times `acquire/5` on its `:ok` branch); a failed acquire that sat out
  # the whole connect timeout would otherwise dominate the max.
  #
  # `Map.update/4`, not `update_in`: a hot code reload (`r/1` on a dev server)
  # keeps the GenServer's pre-reload state map, which lacks this key, and
  # `update_in` would build the improper list `[sample | nil]` that crashes
  # the next aggregation. Every reader tolerates the missing key the same way.
  defp record_metric(
         metrics,
         [:reactive_proxy, :streaming, :h2_holder, :acquire],
         %{duration: d},
         %{result: :ok} = meta
       ) do
    sample = {meta[:tenant_id], d}
    Map.update(metrics, :h2_acquire, [sample], &[sample | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :streaming, :h2_holder, :acquire], _m, _meta) do
    metrics
  end

  # Outbound connection - split by protocol
  defp record_metric(
         metrics,
         [:reactive_proxy, :pool, :connect],
         %{duration: d},
         %{
           protocol: :http2
         } = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:connect_http2], &[{tenant_id, d} | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :pool, :connect],
         %{duration: d},
         %{
           protocol: "HTTP/2"
         } = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:connect_http2], &[{tenant_id, d} | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connect], %{duration: d}, meta) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:connect_http1], &[{tenant_id, d} | &1])
  end

  # Outbound request - split by protocol
  defp record_metric(
         metrics,
         [:reactive_proxy, :pool, :request],
         %{duration: d},
         %{
           protocol: :http2
         } = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:request_http2], &[{tenant_id, d} | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :request], %{duration: d}, meta) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:request_http1], &[{tenant_id, d} | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :idle_timeout], %{count: c}, _meta) do
    update_in(metrics, [:idle_timeout_count], &(&1 + c))
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connection_closed], %{count: c}, _meta) do
    update_in(metrics, [:connection_closed_count], &(&1 + c))
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :goaway], %{count: c}, _meta) do
    update_in(metrics, [:http2_goaway_count], &(&1 + c))
  end

  # HTTP/1.1 pool connection decision tracking
  defp record_metric(metrics, [:reactive_proxy, :pool, :connection_decision], %{count: 1}, meta) do
    case meta[:reason] do
      :fresh_worker -> update_in(metrics, [:pool_conn_fresh_worker], &(&1 + 1))
      :scheme_mismatch -> update_in(metrics, [:pool_conn_scheme_mismatch], &(&1 + 1))
      :host_mismatch -> update_in(metrics, [:pool_conn_host_mismatch], &(&1 + 1))
      :port_mismatch -> update_in(metrics, [:pool_conn_port_mismatch], &(&1 + 1))
      :mint_nil -> update_in(metrics, [:pool_conn_mint_nil], &(&1 + 1))
      :connection_closed -> update_in(metrics, [:pool_conn_closed], &(&1 + 1))
      :reused -> update_in(metrics, [:pool_conn_reused], &(&1 + 1))
      _ -> metrics
    end
  end

  # HTTP/1.1 pool checkin tracking
  defp record_metric(metrics, [:reactive_proxy, :pool, :checkin_event], %{count: 1}, meta) do
    case meta[:reason] do
      :checkin_attempt -> update_in(metrics, [:pool_checkin_attempt], &(&1 + 1))
      :checkin_success -> update_in(metrics, [:pool_checkin_success], &(&1 + 1))
      :checkin_transfer_failed -> update_in(metrics, [:pool_checkin_transfer_failed], &(&1 + 1))
      :checkin_invalid -> update_in(metrics, [:pool_checkin_invalid], &(&1 + 1))
      :checkin_closed -> update_in(metrics, [:pool_checkin_closed], &(&1 + 1))
      _ -> metrics
    end
  end

  defp record_metric(metrics, [:reactive_proxy, :ssl, :client_handshake], %{duration: d}, meta) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:client_handshake], &[{tenant_id, d} | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :ssl, :cert_lookup], %{duration: d}, meta) do
    tenant_id = meta[:tenant_id]

    if meta[:ets_hit] do
      update_in(metrics, [:cert_lookup_ets], &[{tenant_id, d} | &1])
    else
      update_in(metrics, [:cert_lookup_genserver], &[{tenant_id, d} | &1])
    end
  end

  # Handle broadcast_request with multiple measurements
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :broadcast_request],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in(
      [:broadcast_url_parse],
      &[{tenant_id, Map.get(measurements, :url_parse, 0)} | &1]
    )
    |> update_in(
      [:broadcast_header_redact],
      &[{tenant_id, Map.get(measurements, :header_redact, 0)} | &1]
    )
    |> update_in(
      [:broadcast_query_redact],
      &[{tenant_id, Map.get(measurements, :query_redact, 0)} | &1]
    )
    |> update_in(
      [:broadcast_stream_buffer],
      &[{tenant_id, Map.get(measurements, :stream_buffer, 0)} | &1]
    )
    |> update_in([:broadcast_total], &[{tenant_id, Map.get(measurements, :total, 0)} | &1])
  end

  # Handle response_processing with multiple measurements
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :response_processing],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:resp_proc_total], &[{tenant_id, Map.get(measurements, :total, 0)} | &1])
    |> update_in(
      [:resp_proc_body_capture],
      &[{tenant_id, Map.get(measurements, :body_capture, 0)} | &1]
    )
    |> update_in([:resp_proc_spy_eval], &[{tenant_id, Map.get(measurements, :spy_eval, 0)} | &1])
    |> update_in(
      [:resp_proc_record_async],
      &[{tenant_id, Map.get(measurements, :record_async, 0)} | &1]
    )
  end

  # HTTP/2 total_request (protocol: :http2 in metadata) - must come before generic clause
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :total_request],
         %{duration: d},
         %{protocol: :http2} = meta
       ) do
    tenant_id = meta[:tenant_id]
    # Use arrival time (now - duration) so RPS reflects when requests arrived,
    # not when they completed. Prevents artificial spikes from batched completions.
    # Note: mixes wall clock (system_time) with monotonic duration — may drift
    # slightly during NTP adjustments, but acceptable for RPS approximation.
    arrival_second = System.system_time(:second) - div(round(d), 1_000_000)

    metrics
    |> update_in([:total_request], &[{tenant_id, d} | &1])
    |> update_in([:total_request_h2], &[{tenant_id, d} | &1])
    |> update_in([:rps_buckets], fn buckets ->
      key = {tenant_id, arrival_second}
      Map.update(buckets, key, 1, &(&1 + 1))
    end)
  end

  # HTTP/1.1 total_request (no :protocol key or protocol: :http1 in metadata)
  defp record_metric(metrics, [:reactive_proxy, :hot_path, :total_request], %{duration: d}, meta)
       when not is_map_key(meta, :protocol) or meta.protocol != :http2 do
    tenant_id = meta[:tenant_id]
    # See H2 handler comment above re: wall clock + monotonic approximation
    arrival_second = System.system_time(:second) - div(round(d), 1_000_000)

    metrics
    |> update_in([:total_request], &[{tenant_id, d} | &1])
    |> update_in([:total_request_h1], &[{tenant_id, d} | &1])
    |> update_in([:rps_buckets], fn buckets ->
      key = {tenant_id, arrival_second}
      Map.update(buckets, key, 1, &(&1 + 1))
    end)
  end

  # HTTP/2 proxy_overhead (protocol: :http2 in metadata) - must come before generic clause
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :proxy_overhead],
         %{duration: d},
         %{protocol: :http2} = meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:proxy_overhead], &[{tenant_id, d} | &1])
    |> update_in([:proxy_overhead_h2], &[{tenant_id, d} | &1])
  end

  # HTTP/1.1 proxy_overhead (no :protocol key or protocol: :http1 in metadata)
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :proxy_overhead],
         %{duration: d},
         meta
       )
       when not is_map_key(meta, :protocol) or meta.protocol != :http2 do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:proxy_overhead], &[{tenant_id, d} | &1])
    |> update_in([:proxy_overhead_h1], &[{tenant_id, d} | &1])
  end

  # Special handler for test_matching with detailed metrics
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :test_matching],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]
    matched = meta[:matched] || false

    metrics
    |> update_in([:test_matching], &[{tenant_id, measurements.duration} | &1])
    |> update_in([:test_matching_lookup], &[{tenant_id, measurements[:lookup_us] || 0} | &1])
    |> update_in([:test_matching_match], &[{tenant_id, measurements[:match_us] || 0} | &1])
    |> update_in([:test_matching_execute], &[{tenant_id, measurements[:execute_us] || 0} | &1])
    |> then(fn m ->
      if matched do
        update_in(m, [:test_matching_matched_count], &(&1 + 1))
      else
        update_in(m, [:test_matching_not_matched_count], &(&1 + 1))
      end
    end)
  end

  # Request prep detailed breakdown (HTTP/2 specific) - MUST be before generic hot_path handler
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :request_prep_breakdown],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:request_prep_routing_rules], &[{tenant_id, measurements.routing_rules} | &1])
    |> update_in([:request_prep_should_record], &[{tenant_id, measurements.should_record} | &1])
    |> update_in([:request_prep_broadcast], &[{tenant_id, measurements.broadcast} | &1])
  end

  # Generic hot_path handler for phases with duration
  defp record_metric(metrics, [:reactive_proxy, :hot_path, phase], %{duration: d}, meta) do
    key = phase
    tenant_id = meta[:tenant_id]

    if Map.has_key?(metrics, key) do
      update_in(metrics, [key], &[{tenant_id, d} | &1])
    else
      metrics
    end
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :routing_rules, :apply, :stop],
         %{duration: d},
         meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:routing_rules], &[{tenant_id, d} | &1])
  end

  # Detailed routing rules evaluation - compiled mode
  defp record_metric(
         metrics,
         [:reactive_proxy, :routing_rules, :evaluate, :compiled],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:routing_rules_compiled], &[{tenant_id, measurements.duration} | &1])
    |> update_in(
      [:routing_rules_compiled_module_eval],
      &[{tenant_id, measurements[:module_eval_us] || 0} | &1]
    )
    |> update_in(
      [:routing_rules_compiled_transform],
      &[{tenant_id, measurements[:transform_us] || 0} | &1]
    )
  end

  # Detailed routing rules evaluation - interpreted mode
  defp record_metric(
         metrics,
         [:reactive_proxy, :routing_rules, :evaluate, :interpreted],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:routing_rules_interpreted], &[{tenant_id, measurements.duration} | &1])
    |> update_in(
      [:routing_rules_interpreted_fetch],
      &[{tenant_id, measurements[:rules_fetch_us] || 0} | &1]
    )
    |> update_in(
      [:routing_rules_interpreted_match],
      &[{tenant_id, measurements[:match_us] || 0} | &1]
    )
    |> update_in(
      [:routing_rules_interpreted_transform],
      &[{tenant_id, measurements[:transform_us] || 0} | &1]
    )
  end

  defp record_metric(metrics, [:reactive_proxy, :repo, :query], measurements, _meta) do
    record_db_metric(metrics, measurements, :main)
  end

  defp record_metric(metrics, [:reactive_proxy, :traffic_repo, :query], measurements, _meta) do
    record_db_metric(metrics, measurements, :traffic)
  end

  # HTTP/2 streaming headers send
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :streaming_headers_send],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in(
      [:streaming_headers_total],
      &[{tenant_id, Map.get(measurements, :total, 0)} | &1]
    )
    |> update_in(
      [:streaming_headers_encode],
      &[{tenant_id, Map.get(measurements, :encode, 0)} | &1]
    )
    |> update_in([:streaming_headers_send], &[{tenant_id, Map.get(measurements, :send, 0)} | &1])
  end

  # HTTP/2 streaming data send
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :streaming_data_send],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in(
      [:streaming_data_duration],
      &[{tenant_id, Map.get(measurements, :duration, 0)} | &1]
    )
    |> update_in(
      [:streaming_data_bytes],
      &[{tenant_id, Map.get(measurements, :chunk_size, 0)} | &1]
    )
    |> update_in([:streaming_data_chunks], &(&1 + 1))
  end

  # HTTP/2 streaming complete
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :streaming_complete],
         measurements,
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in(
      [:streaming_complete_total],
      &[{tenant_id, Map.get(measurements, :total, 0)} | &1]
    )
    |> update_in([:streaming_complete_send], &[{tenant_id, Map.get(measurements, :send, 0)} | &1])
    |> update_in(
      [:streaming_complete_record],
      &[{tenant_id, Map.get(measurements, :record, 0)} | &1]
    )
    |> update_in(
      [:streaming_complete_bytes],
      &[{tenant_id, Map.get(measurements, :bytes_sent, 0)} | &1]
    )
  end

  # HTTP/2 task schedule delay
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_task_schedule_delay],
         %{delay: delay},
         meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:h2_task_schedule_delay], &[{tenant_id, delay} | &1])
  end

  # HTTP/2 message queue delay
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_message_queue_delay],
         %{delay: delay},
         meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:h2_message_queue_delay], &[{tenant_id, delay} | &1])
  end

  # HTTP/2 streaming message queue delays (per message type)
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :status} = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:h2_stream_queue_status], &[{tenant_id, delay} | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :headers} = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:h2_stream_queue_headers], &[{tenant_id, delay} | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :data} = meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:h2_stream_queue_data], &[{tenant_id, delay} | &1])
  end

  # HTTP/2 connection management events
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :connection_created],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:http2_connections_created], &(&1 + 1))
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :connections_exhausted],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:http2_connections_exhausted], &(&1 + 1))
  end

  # HTTP/2 to HTTP/1.1 fallback tracking
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :fallback_to_http1],
         _measurements,
         %{reason: reason}
       ) do
    update_in(metrics, [:http2_fallback_reasons], fn reasons ->
      Map.update(reasons, reason, 1, &(&1 + 1))
    end)
  end

  # HTTP/2 queue waiting events
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :queue_wait_start],
         _measurements,
         _meta
       ) do
    # Counter - remains global
    update_in(metrics, [:http2_queue_wait_count], &(&1 + 1))
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :queue_wait_success],
         %{wait_time_ms: wait_time},
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:http2_queue_wait_success], &(&1 + 1))
    |> update_in([:http2_queue_wait_times], &[{tenant_id, wait_time} | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :queue_wait_timeout],
         %{wait_time_ms: wait_time},
         meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:http2_queue_wait_timeout], &(&1 + 1))
    |> update_in([:http2_queue_wait_times], &[{tenant_id, wait_time} | &1])
  end

  # HTTP/2 stream contention (race condition when getting stream slot)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :stream_contention],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:http2_stream_contention_count], &(&1 + 1))
  end

  # HTTP/2 immediate retry success (found capacity without waiting)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :immediate_retry_success],
         _measurements,
         %{reason: reason}
       ) do
    metrics
    |> update_in([:http2_immediate_retry_success], &(&1 + 1))
    |> update_in([:http2_immediate_retry_reasons], fn reasons ->
      Map.update(reasons, reason, 1, &(&1 + 1))
    end)
  end

  # HTTP/2 post-queue retry success (retry succeeded after waiting in queue)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :post_queue_retry_success],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:http2_post_queue_retry_success], &(&1 + 1))
  end

  # HTTP/2 pool mailbox depth tracking (emitted on every request attempt)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :pool_mailbox],
         %{depth: depth},
         _meta
       ) do
    # Sample mailbox depths (keep last 1000 for percentile calculation)
    update_in(metrics, [:http2_pool_mailbox_depths], fn depths ->
      [depth | Enum.take(depths, 999)]
    end)
  end

  # HTTP/2 mailbox full rejection
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :mailbox_full],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:http2_mailbox_full_count], &(&1 + 1))
  end

  # HTTP/2 pool fallback (when initial pool is full)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :pool_fallback],
         _measurements,
         %{outcome: :found_alternative}
       ) do
    update_in(metrics, [:http2_pool_fallback_found], &(&1 + 1))
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :pool_fallback],
         _measurements,
         %{outcome: :all_pools_full}
       ) do
    update_in(metrics, [:http2_pool_fallback_all_full], &(&1 + 1))
  end

  # HTTP/2 pool cleanup (dead pool removed)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :pool_cleanup],
         _measurements,
         %{has_gaps: true}
       ) do
    metrics
    |> update_in([:http2_pool_cleanups], &(&1 + 1))
    |> update_in([:http2_pool_sparse_indices], &(&1 + 1))
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :pool_cleanup],
         _measurements,
         _metadata
       ) do
    update_in(metrics, [:http2_pool_cleanups], &(&1 + 1))
  end

  # ExchangeBuffer insert events (direct or bulk)
  # Note: ExchangeBuffer is global infrastructure, tenant_id may not be available
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :insert],
         %{count: count, duration_us: duration},
         %{mode: :direct} = meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:exchange_buffer_direct_inserts], &(&1 + count))
    |> update_in([:exchange_buffer_direct_duration], &[{tenant_id, duration} | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :insert],
         %{count: count, duration_us: duration},
         %{mode: :bulk} = meta
       ) do
    tenant_id = meta[:tenant_id]

    metrics
    |> update_in([:exchange_buffer_bulk_inserts], &(&1 + count))
    |> update_in([:exchange_buffer_bulk_duration], &[{tenant_id, duration} | &1])
  end

  # ExchangeBuffer flush events
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :flush],
         %{count: count, avg_buffer_latency_ms: avg_latency},
         _meta
       ) do
    # Flush is global (aggregates multiple tenants), no tenant_id
    metrics
    |> update_in([:exchange_buffer_flush_count], &(&1 + 1))
    |> update_in([:exchange_buffer_flush_sizes], &[{nil, count} | &1])
    |> update_in([:exchange_buffer_flush_latencies], &[{nil, avg_latency} | &1])
  end

  # ExchangeBuffer mode change events
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :mode_change],
         %{rate: rate},
         %{mode: mode}
       ) do
    update_in(metrics, [:exchange_buffer_mode_changes], &[{mode, rate} | &1])
  end

  # ExchangeBuffer error events
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :error],
         _measurements,
         %{error_type: error_type}
       ) do
    update_in(metrics, [:exchange_buffer_errors], fn errors ->
      Map.update(errors, error_type, 1, &(&1 + 1))
    end)
  end

  # Inbound HTTP/2 stream queued (pending stream queue)
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :stream_queued],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:inbound_http2_streams_queued], &(&1 + count))
  end

  # Inbound HTTP/2 stream dequeued (pending stream promoted to active)
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :stream_dequeued],
         %{count: _count, wait_ms: wait_ms},
         _meta
       ) do
    metrics
    |> update_in([:inbound_http2_streams_dequeued], &(&1 + 1))
    |> update_in([:inbound_http2_pending_wait_times], &[wait_ms | &1])
  end

  # Inbound HTTP/2 stream refused (max_concurrent_streams enforcement)
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :stream_refused],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:inbound_http2_streams_refused], &(&1 + count))
  end

  # StreamBudget exhausted (ETS counter hit budget limit)
  defp record_metric(
         metrics,
         [:reactive_proxy, :stream_budget, :exhausted],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:stream_budget_exhausted], &(&1 + count))
  end

  # StreamBudget AIMD decrease
  defp record_metric(
         metrics,
         [:reactive_proxy, :stream_budget, :decrease],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:stream_budget_decreases], &(&1 + 1))
  end

  # StreamBudget additive increase
  defp record_metric(
         metrics,
         [:reactive_proxy, :stream_budget, :increase],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:stream_budget_increases], &(&1 + 1))
  end

  # StreamBudget claimant janitor reclaimed claims from a dead process
  defp record_metric(
         metrics,
         [:reactive_proxy, :stream_budget, :reclaimed],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:stream_budget_reclaimed], &(&1 + count))
  end

  # max_concurrent_streams update pushed to handler from StreamBudget broadcast
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :max_streams_update],
         %{old_value: old_value, new_value: new_value},
         _meta
       ) do
    update_in(metrics, [:inbound_http2_max_streams_updates], &[{old_value, new_value} | &1])
  end

  # H2StreamWriter RST_STREAM sent on flow control timeout
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :rst_stream_flow_timeout],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:inbound_http2_rst_stream_flow_timeout], &(&1 + count))
  end

  # WebSocket upgrade (with detailed timing breakdown)
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :upgrade],
         %{duration: duration, db_duration: db_duration, connect_duration: connect_duration},
         _meta
       ) do
    metrics
    |> update_in([:ws_upgrade_times], &[duration | &1])
    |> update_in([:ws_upgrade_db_times], &[db_duration | &1])
    |> update_in([:ws_upgrade_connect_times], &[connect_duration | &1])
  end

  # WebSocket upgrade (legacy - without breakdown)
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :upgrade],
         %{duration: duration},
         _meta
       ) do
    update_in(metrics, [:ws_upgrade_times], &[duration | &1])
  end

  # WebSocket upgrade failed
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :upgrade_failed],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:ws_upgrade_failed], &(&1 + count))
  end

  # WebSocket connection opened
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :connection],
         %{count: count},
         %{status: :connected}
       ) do
    update_in(metrics, [:ws_connections_opened], &(&1 + count))
  end

  # WebSocket connection (other status - ignore)
  defp record_metric(metrics, [:reactive_proxy, :websocket, :connection], _measurements, _meta) do
    metrics
  end

  # WebSocket message (with forward latency)
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :message],
         %{count: count, bytes: bytes, forward_latency: latency},
         %{direction: direction}
       ) do
    case direction do
      :client_to_server ->
        metrics
        |> update_in([:ws_messages_client_to_server], &(&1 + count))
        |> update_in([:ws_bytes_client_to_server], &(&1 + bytes))
        |> update_in([:ws_forward_latency_client_to_server], &[latency | &1])

      :server_to_client ->
        metrics
        |> update_in([:ws_messages_server_to_client], &(&1 + count))
        |> update_in([:ws_bytes_server_to_client], &(&1 + bytes))
        |> update_in([:ws_forward_latency_server_to_client], &[latency | &1])
    end
  end

  # WebSocket message (legacy - without forward latency)
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :message],
         %{count: count, bytes: bytes},
         %{direction: direction}
       ) do
    case direction do
      :client_to_server ->
        metrics
        |> update_in([:ws_messages_client_to_server], &(&1 + count))
        |> update_in([:ws_bytes_client_to_server], &(&1 + bytes))

      :server_to_client ->
        metrics
        |> update_in([:ws_messages_server_to_client], &(&1 + count))
        |> update_in([:ws_bytes_server_to_client], &(&1 + bytes))
    end
  end

  # WebSocket closed
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :closed],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:ws_connections_closed], &(&1 + count))
  end

  # WebSocket rejected (disabled for tenant)
  defp record_metric(
         metrics,
         [:reactive_proxy, :websocket, :rejected],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:ws_rejected], &(&1 + count))
  end

  # HTTP/2 flow control - WINDOW_UPDATE sent
  defp record_metric(
         metrics,
         [:reactive_proxy, :flow_control, :window_update],
         measurements,
         %{level: level}
       ) do
    bytes = Map.get(measurements, :bytes, 0)
    mint_pending = Map.get(measurements, :mint_pending, 0)
    actual_sent = Map.get(measurements, :actual_sent, 0)

    metrics
    |> update_in([:flow_control_window_updates], &(&1 + 1))
    |> update_in([:flow_control_window_update_bytes], &(&1 + bytes))
    |> update_in([:flow_control_mint_pending_bytes], &(&1 + mint_pending))
    |> update_in([:flow_control_actual_sent_bytes], &(&1 + actual_sent))
    |> then(fn m ->
      case level do
        :connection_only ->
          update_in(m, [:flow_control_connection_only_updates], &(&1 + 1))

        :connection_immediate ->
          m
          |> update_in([:flow_control_connection_immediate_updates], &(&1 + 1))
          |> update_in([:flow_control_connection_immediate_bytes], &(&1 + bytes))

        :stream_only ->
          m
          |> update_in([:flow_control_stream_only_updates], &(&1 + 1))
          |> update_in([:flow_control_stream_only_bytes], &(&1 + bytes))

        _ ->
          m
      end
    end)
  end

  # HTTP/2 flow control - WINDOW_UPDATE failed
  defp record_metric(
         metrics,
         [:reactive_proxy, :flow_control, :window_update_failed],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:flow_control_update_failures], &(&1 + 1))
  end

  # HTTP/2 flow control - buffer alarm
  defp record_metric(
         metrics,
         [:reactive_proxy, :flow_control, :buffer_alarm],
         _measurements,
         %{status: status}
       ) do
    case status do
      :triggered -> update_in(metrics, [:flow_control_buffer_alarms_triggered], &(&1 + 1))
      :cleared -> update_in(metrics, [:flow_control_buffer_alarms_cleared], &(&1 + 1))
    end
  end

  # HTTP/2 flow control - backpressure signal
  defp record_metric(
         metrics,
         [:reactive_proxy, :flow_control, :backpressure],
         _measurements,
         %{signal: signal}
       ) do
    case signal do
      :pause -> update_in(metrics, [:flow_control_backpressure_pause], &(&1 + 1))
      :resume -> update_in(metrics, [:flow_control_backpressure_resume], &(&1 + 1))
    end
  end

  # HTTP/2 flow control - WINDOW_UPDATE received from upstream (notify_window_update mode)
  defp record_metric(
         metrics,
         [:reactive_proxy, :flow_control, :window_update_received],
         %{increment: increment},
         %{type: type}
       ) do
    metrics
    |> update_in([:flow_control_window_update_received], &(&1 + 1))
    |> update_in([:flow_control_window_update_received_bytes], &(&1 + increment))
    |> then(fn m ->
      case type do
        :connection ->
          update_in(m, [:flow_control_window_update_received_connection], &(&1 + 1))

        {:stream, _ref} ->
          update_in(m, [:flow_control_window_update_received_stream], &(&1 + 1))

        _ ->
          m
      end
    end)
  end

  # Inbound HTTP/2 flow control - WINDOW_UPDATE sent (for request bodies)
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound_flow_control, :window_update],
         %{bytes: bytes},
         %{level: level}
       ) do
    metrics
    |> update_in([:inbound_fc_window_updates], &(&1 + 1))
    |> update_in([:inbound_fc_window_update_bytes], &(&1 + bytes))
    |> then(fn m ->
      case level do
        :connection ->
          m
          |> update_in([:inbound_fc_connection_updates], &(&1 + 1))
          |> update_in([:inbound_fc_connection_bytes], &(&1 + bytes))

        :stream ->
          m
          |> update_in([:inbound_fc_stream_updates], &(&1 + 1))
          |> update_in([:inbound_fc_stream_bytes], &(&1 + bytes))

        :stream_flush ->
          m
          |> update_in([:inbound_fc_flush_updates], &(&1 + 1))
          |> update_in([:inbound_fc_flush_bytes], &(&1 + bytes))

        :connection_flush ->
          m
          |> update_in([:inbound_fc_flush_updates], &(&1 + 1))
          |> update_in([:inbound_fc_flush_bytes], &(&1 + bytes))

        _ ->
          m
      end
    end)
  end

  # Inbound HTTP/2 flow control - buffer alarm
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound_flow_control, :buffer_alarm],
         _measurements,
         %{status: status}
       ) do
    case status do
      :triggered -> update_in(metrics, [:inbound_fc_buffer_alarms_triggered], &(&1 + 1))
      :cleared -> update_in(metrics, [:inbound_fc_buffer_alarms_cleared], &(&1 + 1))
    end
  end

  # Outbound HTTP/2 body streaming - chunk sent (direct or flushed from buffer)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :chunk_sent],
         %{chunk_size: chunk_size},
         %{result: result}
       ) do
    case result do
      :direct ->
        metrics
        |> update_in([:outbound_body_chunks_sent_direct], &(&1 + 1))
        |> update_in([:outbound_body_bytes_sent_direct], &(&1 + chunk_size))

      :flushed ->
        metrics
        |> update_in([:outbound_body_chunks_sent_flushed], &(&1 + 1))
        |> update_in([:outbound_body_bytes_sent_flushed], &(&1 + chunk_size))
    end
  end

  # Outbound HTTP/2 body streaming - chunk buffered (flow control blocked)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :chunk_buffered],
         %{chunk_size: chunk_size, queue_depth: queue_depth},
         _meta
       ) do
    metrics
    |> update_in([:outbound_body_chunks_buffered], &(&1 + 1))
    |> update_in([:outbound_body_bytes_buffered], &(&1 + chunk_size))
    |> update_in([:outbound_body_max_queue_depth], &max(&1, queue_depth))
  end

  # Outbound HTTP/2 body streaming - chunk send error
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :chunk_error],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:outbound_body_chunk_errors], &(&1 + 1))
  end

  # Outbound HTTP/2 body streaming - buffer flush started
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :buffer_flush_start],
         %{buffer_count: _count, total_bytes: total_bytes},
         _meta
       ) do
    metrics
    |> update_in([:outbound_body_buffer_flushes], &(&1 + 1))
    |> update_in([:outbound_body_buffer_flush_bytes], &(&1 + total_bytes))
  end

  # Outbound HTTP/2 body streaming - stream started
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :streaming_started],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:outbound_body_streams_started], &(&1 + 1))
  end

  # Outbound HTTP/2 body streaming - stream completed
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :streaming_complete],
         %{duration_us: duration},
         %{result: result}
       ) do
    metrics
    |> update_in([:outbound_body_streaming_durations], &[duration | &1])
    |> then(fn m ->
      case result do
        :ok -> update_in(m, [:outbound_body_streams_completed], &(&1 + 1))
        :error -> update_in(m, [:outbound_body_streams_errored], &(&1 + 1))
        :timeout -> update_in(m, [:outbound_body_streams_timeout], &(&1 + 1))
        _ -> update_in(m, [:outbound_body_streams_errored], &(&1 + 1))
      end
    end)
  end

  # Outbound HTTP/2 body streaming - timeout
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :streaming_timeout],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:outbound_body_streams_timeout], &(&1 + 1))
  end

  # Outbound HTTP/2 body - inline sending (small bodies sent directly)
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound_body, :inline_sent],
         %{body_size: body_size, duration_us: duration},
         %{result: result}
       ) do
    metrics
    |> update_in([:outbound_body_inline_count], &(&1 + 1))
    |> update_in([:outbound_body_inline_bytes], &(&1 + body_size))
    |> update_in([:outbound_body_inline_durations], &[duration | &1])
    |> then(fn m ->
      if result == :error do
        update_in(m, [:outbound_body_inline_errors], &(&1 + 1))
      else
        m
      end
    end)
  end

  # HTTP/2 time to first byte
  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :ttfb],
         %{duration_us: duration},
         meta
       ) do
    tenant_id = meta[:tenant_id]
    update_in(metrics, [:http2_ttfb], &[{tenant_id, duration} | &1])
  end

  # Connection admission - admitted
  defp record_metric(
         metrics,
         [:reactive_proxy, :connection_admission, :admitted],
         %{pending: pending},
         %{max_pending: max_pending}
       ) do
    metrics
    |> update_in([:connection_admission_admitted], &(&1 + 1))
    |> update_in([:connection_admission_max_pending], &max(&1, pending))
    |> Map.put(:connection_admission_limit, max_pending)
  end

  # Connection admission - rejected
  defp record_metric(
         metrics,
         [:reactive_proxy, :connection_admission, :rejected],
         _measurements,
         %{reason: reason}
       ) do
    case reason do
      :handshake_limit ->
        update_in(metrics, [:connection_admission_rejected_handshake_limit], &(&1 + 1))

      :total_limit ->
        update_in(metrics, [:connection_admission_rejected_total_limit], &(&1 + 1))

      _ ->
        metrics
    end
  end

  # Accept worker rejected (overloaded)
  defp record_metric(
         metrics,
         [:reactive_proxy, :accept_worker, :rejected],
         _measurements,
         _meta
       ) do
    update_in(metrics, [:connection_admission_rejected_accept_worker], &(&1 + 1))
  end

  # Connection closed tracking
  defp record_metric(
         metrics,
         [:reactive_proxy, :connection, :closed],
         _measurements,
         %{reason: reason}
       ) do
    case reason do
      :protocol_detection_failed ->
        update_in(metrics, [:connection_closed_protocol_detection], &(&1 + 1))

      :direct_tls_not_supported ->
        update_in(metrics, [:connection_closed_direct_tls], &(&1 + 1))

      _ ->
        update_in(metrics, [:connection_closed_other], &(&1 + 1))
    end
  end

  defp record_metric(metrics, _event, _measurements, _meta), do: metrics

  defp record_db_metric(metrics, measurements, repo) do
    # Ecto reports times in native units, convert to microseconds for consistency
    queue_time = Map.get(measurements, :queue_time, 0)
    query_time = Map.get(measurements, :query_time, 0)

    queue_us = System.convert_time_unit(queue_time, :native, :microsecond)
    query_us = System.convert_time_unit(query_time, :native, :microsecond)

    queue_key = :"db_#{repo}_queue_time"
    query_key = :"db_#{repo}_query_time"

    metrics
    |> update_in([queue_key], &[queue_us | &1])
    |> update_in([query_key], &[query_us | &1])
  end

  # ------------------------------------------------------------------
  # Telemetry Handlers
  # ------------------------------------------------------------------

  defp attach_handlers do
    # Hot path and pool events
    :telemetry.attach_many(
      "perf-metrics-hot-path",
      @hot_path_events,
      &__MODULE__.handle_telemetry_event/4,
      nil
    )

    # DB events
    :telemetry.attach_many(
      "perf-metrics-db",
      @db_events,
      &__MODULE__.handle_telemetry_event/4,
      nil
    )
  end

  @doc false
  # Public handler for telemetry events (must be public for telemetry to call it)
  def handle_telemetry_event(event, measurements, metadata, _config) do
    # Safely send to the GenServer if it's running
    case Process.whereis(@name) do
      nil ->
        :ok

      pid ->
        send(pid, {:telemetry_event, event, measurements, metadata})
    end
  end

  # Operator enable/disable toggle, persisted across process restarts (the
  # process state alone would silently revert to enabled on a crash-restart).
  @enabled_key {__MODULE__, :operator_enabled}

  defp persist_enabled(enabled?) when is_boolean(enabled?) do
    :persistent_term.put(@enabled_key, enabled?)
  end

  defp persisted_enabled? do
    :persistent_term.get(@enabled_key, true)
  end

  defp detach_handlers do
    :telemetry.detach("perf-metrics-hot-path")
    :telemetry.detach("perf-metrics-db")
  rescue
    _ -> :ok
  end

  # Schedule next periodic flush (fire-and-forget, not stored in state)
  # This pattern ensures the timer ALWAYS gets scheduled, even if flush fails
  defp schedule_flush do
    Process.send_after(self(), :flush_to_db_periodic, @flush_interval_ms)
  end

  # Schedule next pool stats broadcast (fire-and-forget, not stored in state)
  defp schedule_pool_stats_broadcast do
    Process.send_after(self(), :broadcast_pool_stats, @pool_stats_broadcast_interval_ms)
  end

  # ------------------------------------------------------------------
  # Reporting
  # ------------------------------------------------------------------

  defp report_pool_stats(stats) do
    IO.puts("\n  DATABASE POOLS")
    IO.puts("  " <> String.duplicate("-", 40))

    Enum.each(stats.database, fn {name, s} ->
      ready = format_value(s.ready)
      queue = format_value(s.queue)
      IO.puts("  #{name}: ready=#{ready}, queue=#{queue}")
    end)

    IO.puts("\n  INBOUND (Client Connections)")
    IO.puts("  " <> String.duplicate("-", 40))
    a = stats.inbound

    IO.puts(
      "  Workers: #{format_value(a[:worker_count])} (active: #{format_value(a[:active_workers])})"
    )

    IO.puts("  Active connections: #{format_value(a[:active_connections])}")
    IO.puts("  Message queue total: #{format_value(a[:total_message_queue])}")

    IO.puts("\n  OUTBOUND CONNECTION POOLS (Mint)")
    IO.puts("  " <> String.duplicate("-", 40))
    u = stats.outbound
    IO.puts("  Pool count: #{format_value(u[:pool_count])}")
    IO.puts("  Message queue total: #{format_value(u[:total_message_queue])}")

    if u[:pools] && u[:pools] != [] do
      # Show top 5 pools by message queue
      top_pools =
        u[:pools]
        |> Enum.filter(&(&1.status == :alive))
        |> Enum.sort_by(&(&1[:message_queue_len] || 0), :desc)
        |> Enum.take(5)

      if top_pools != [] do
        IO.puts("  Top pools by queue:")

        Enum.each(top_pools, fn p ->
          IO.puts("    #{p.host}:#{p.port} (#{p.protocol}) - queue: #{p[:message_queue_len]}")
        end)
      end
    end
  end

  defp report_pool_connection_decisions(metrics) do
    total_new = calculate_new_connections_total(metrics)
    total = total_new + metrics.pool_conn_reused

    if total > 0 do
      report_connection_reuse_header()
      report_connection_reuse_stats(metrics, total_new, total)
      report_new_connection_reasons(metrics, total_new)
      report_checkin_stats(metrics)
    end
  end

  defp calculate_new_connections_total(metrics) do
    metrics.pool_conn_fresh_worker + metrics.pool_conn_scheme_mismatch +
      metrics.pool_conn_host_mismatch + metrics.pool_conn_port_mismatch +
      metrics.pool_conn_mint_nil + metrics.pool_conn_closed
  end

  defp report_connection_reuse_header do
    IO.puts("\n  HTTP/1.1 POOL CONNECTION DECISIONS")
    IO.puts("  " <> String.duplicate("-", 40))
  end

  defp report_connection_reuse_stats(metrics, total_new, total) do
    reuse_rate = Float.round(metrics.pool_conn_reused / total * 100, 1)
    IO.puts("  Reused: #{metrics.pool_conn_reused} (#{reuse_rate}%)")
    IO.puts("  New connections: #{total_new}")
  end

  defp report_new_connection_reasons(metrics, total_new) when total_new > 0 do
    IO.puts("    - Fresh worker: #{metrics.pool_conn_fresh_worker}")
    IO.puts("    - Connection closed: #{metrics.pool_conn_closed}")
    IO.puts("    - Mint nil: #{metrics.pool_conn_mint_nil}")
    maybe_report_mismatch("Scheme", metrics.pool_conn_scheme_mismatch)
    maybe_report_mismatch("Host", metrics.pool_conn_host_mismatch)
    maybe_report_mismatch("Port", metrics.pool_conn_port_mismatch)
  end

  defp report_new_connection_reasons(_metrics, _total_new), do: :ok

  defp maybe_report_mismatch(_label, 0), do: :ok
  defp maybe_report_mismatch(label, count), do: IO.puts("    - #{label} mismatch: #{count}")

  defp report_checkin_stats(metrics) do
    checkin_total = metrics.pool_checkin_attempt

    if checkin_total > 0 do
      IO.puts("\n  HTTP/1.1 POOL CHECKIN RESULTS")
      IO.puts("  " <> String.duplicate("-", 40))

      success_rate = Float.round(metrics.pool_checkin_success / checkin_total * 100, 1)
      IO.puts("  Total checkin attempts: #{checkin_total}")
      IO.puts("  Successful checkins: #{metrics.pool_checkin_success} (#{success_rate}%)")

      report_checkin_failures(metrics)
    end
  end

  defp report_checkin_failures(metrics) do
    failed =
      metrics.pool_checkin_transfer_failed + metrics.pool_checkin_invalid +
        metrics.pool_checkin_closed

    if failed > 0 do
      IO.puts("  Failed checkins: #{failed}")
      maybe_report_failure("Transfer failed", metrics.pool_checkin_transfer_failed)
      maybe_report_failure("Invalid connection", metrics.pool_checkin_invalid)
      maybe_report_failure("Closed status", metrics.pool_checkin_closed)
    end
  end

  defp maybe_report_failure(_label, 0), do: :ok
  defp maybe_report_failure(label, count), do: IO.puts("    - #{label}: #{count}")

  defp report_configuration do
    # Precedence: :proxy/:inbound (env var overrides) -> :proxy_defaults (config.exs)
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    inbound_workers =
      Keyword.get(
        proxy_config,
        :accept_workers,
        Keyword.get(proxy_defaults, :accept_workers, 10)
      )

    inbound_config = Application.get_env(:reactive_proxy, :inbound, [])

    inbound_h2_max_streams =
      Keyword.get(
        inbound_config,
        :http2_max_concurrent_streams,
        Keyword.get(proxy_defaults, :inbound_http2_max_concurrent_streams, 128)
      )

    IO.puts("\n  CONFIGURATION")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  Inbound:")
    IO.puts("    accept_worker_count: #{inbound_workers}")
    IO.puts("    http2_max_concurrent_streams: #{inbound_h2_max_streams}")

    # Show per-tenant pool settings for active tenants
    report_tenant_pool_settings()
  rescue
    _ ->
      IO.puts("\n  CONFIGURATION: Unable to retrieve")
  end

  defp report_tenant_pool_settings do
    # Get tenants with active traffic (outbound pools)
    active_tenant_ids = get_active_tenant_ids()

    # Get cached settings only for active tenants
    tenant_settings =
      get_all_cached_tenant_settings()
      |> Enum.filter(fn {tenant_id, _} -> tenant_id in active_tenant_ids end)

    global_defaults = PoolStats.get_outbound_config()

    if tenant_settings != [] do
      Enum.each(tenant_settings, fn {tenant_id, settings} ->
        # Get tenant name if available
        tenant_name = get_tenant_name(tenant_id)

        IO.puts("  Tenant: #{tenant_name} (#{String.slice(tenant_id, 0, 8)}...)")

        # Get effective pool config (with fallbacks to defaults)
        pool_config = ReactiveProxy.Settings.get_pool_config(tenant_id)

        IO.puts("    Outbound HTTP/1.1:")

        pool_size = pool_config.http1_pool_size
        pool_size_indicator = if settings[:http1_pool_size], do: "", else: " (default)"
        IO.puts("      pool_size: #{pool_size}#{pool_size_indicator}")

        idle_timeout = pool_config.http1_idle_timeout_ms
        idle_indicator = if settings[:http1_idle_timeout_ms], do: "", else: " (default)"
        IO.puts("      idle_timeout: #{idle_timeout}ms#{idle_indicator}")

        pool_timeout = pool_config.http1_pool_timeout_ms
        pool_timeout_indicator = if settings[:http1_pool_timeout_ms], do: "", else: " (default)"
        IO.puts("      pool_timeout: #{pool_timeout}ms#{pool_timeout_indicator}")

        IO.puts("    Outbound HTTP/2:")

        IO.puts(
          "      max_concurrent_streams_fallback: #{global_defaults.http2_max_concurrent_streams_fallback}"
        )

        max_conns = pool_config.http2_max_connections_per_host

        max_conns_indicator =
          if settings[:http2_max_connections_per_host], do: "", else: " (default)"

        IO.puts("      max_connections_per_host: #{max_conns}#{max_conns_indicator}")

        busy_threshold = pool_config.http2_busy_threshold
        busy_indicator = if settings[:http2_busy_threshold], do: "", else: " (default)"
        IO.puts("      busy_threshold: #{busy_threshold}#{busy_indicator}")

        IO.puts("    Shared:")

        read_timeout = pool_config.read_timeout_ms
        read_indicator = if settings[:read_timeout_ms], do: "", else: " (default)"
        IO.puts("      read_timeout: #{read_timeout}ms#{read_indicator}")

        # Also show protocol and rate limit settings
        protocol_pref = Map.get(settings, :outbound_protocol_preference, :http1)
        inbound_pref = Map.get(settings, :inbound_protocol_preference, :http1)
        rate_limit_enabled = Map.get(settings, :rate_limit_enabled, false)

        rate_limit_str =
          if rate_limit_enabled do
            limits = format_rate_limits(settings)
            "rate_limit=#{limits}"
          else
            "rate_limit=off"
          end

        IO.puts(
          "    Protocol: outbound=#{protocol_pref}, inbound=#{inbound_pref}, #{rate_limit_str}"
        )
      end)
    else
      # No active tenants - show global defaults
      IO.puts("  No active tenants - showing global defaults:")
      IO.puts("  Outbound HTTP/1.1:")
      IO.puts("    pool_size: #{global_defaults.http1_pool_size}")
      IO.puts("    idle_timeout: #{global_defaults.http1_idle_timeout_ms}ms")
      IO.puts("    pool_timeout: #{global_defaults.http1_pool_timeout_ms}ms")
      IO.puts("  Outbound HTTP/2:")

      IO.puts(
        "    max_concurrent_streams_fallback: #{global_defaults.http2_max_concurrent_streams_fallback}"
      )

      IO.puts("    max_connections_per_host: #{global_defaults.http2_max_connections_per_host}")
      IO.puts("    busy_threshold: #{global_defaults.http2_busy_threshold}")
      IO.puts("  Shared:")
      IO.puts("    read_timeout: #{global_defaults.read_timeout_ms}ms")
    end
  rescue
    _ ->
      IO.puts("  Tenant Pool Settings: Unable to retrieve")
  end

  defp get_tenant_name(tenant_id) do
    case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenant} -> tenant.name
      _ -> "Unknown"
    end
  rescue
    _ -> "Unknown"
  end

  defp format_rate_limits(settings) do
    limits = []

    limits =
      if settings[:rate_limit_http_per_second],
        do: limits ++ ["#{settings[:rate_limit_http_per_second]}/s"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_minute],
        do: limits ++ ["#{settings[:rate_limit_http_per_minute]}/m"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_hour],
        do: limits ++ ["#{settings[:rate_limit_http_per_hour]}/h"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_day],
        do: limits ++ ["#{settings[:rate_limit_http_per_day]}/d"],
        else: limits

    if limits == [], do: "on", else: Enum.join(limits, ",")
  end

  defp get_all_cached_tenant_settings do
    # Query ETS for all {:settings, tenant_id} entries
    :ets.match_object(:settings_cache_ets, {{:settings, :_}, :_})
    |> Enum.map(fn {{:settings, tenant_id}, settings} -> {tenant_id, settings} end)
  rescue
    _ -> []
  end

  defp get_active_tenant_ids do
    # Get unique tenant IDs from active outbound pools
    pool_stats = PoolStats.get_stats()

    pool_stats.pools
    |> Enum.map(& &1.tenant_id)
    |> Enum.uniq()
  rescue
    _ -> []
  end

  defp report_timing_metrics(metrics) do
    IO.puts("\n  TIMING METRICS (microseconds)")
    IO.puts("  " <> String.duplicate("-", 40))

    report_base_timing_metrics(metrics)
    report_request_prep_breakdown(metrics)
    report_broadcast_metrics(metrics)
    report_response_processing_metrics(metrics)
    report_routing_rules_detailed(metrics)
    report_test_matching_detailed(metrics)
    report_connection_lifecycle_counters(metrics)
    report_inbound_http2_stream_limiting(metrics)
    report_http2_connection_management(metrics)
    report_http2_streaming_metrics(metrics)
    report_exchange_buffer_metrics(metrics)
    report_websocket_metrics(metrics)
  end

  defp report_base_timing_metrics(metrics) do
    timing_metrics = [
      {"Inbound: CONNECT Setup", metrics.connect_setup},
      {"Inbound: Authentication", metrics.authentication},
      {"Inbound: Test Matching", metrics.test_matching},
      {"Inbound: Request Prep", metrics.request_prep},
      {"Inbound: Routing Rules", metrics.routing_rules},
      {"Inbound: Cert Lookup (ETS)", metrics.cert_lookup_ets},
      {"Inbound: Cert Lookup (GenServer)", metrics.cert_lookup_genserver},
      {"Inbound: SSL Handshake", metrics.client_handshake},
      {"Outbound HTTP/1.1: Pool Checkout", metrics.checkout_http1},
      {"Outbound HTTP/1.1: New Connection (TCP+TLS)", metrics.connect_http1},
      {"Outbound HTTP/1.1: Request/Response", metrics.request_http1},
      {"Outbound HTTP/2: Holder Acquire", Map.get(metrics, :h2_acquire, [])},
      {"Outbound HTTP/2: New Connection (TCP+TLS)", metrics.connect_http2},
      {"Outbound HTTP/2: Request/Response", metrics.request_http2},
      {"Total Request Time", metrics.total_request},
      {"Inbound: Response Processing", metrics.resp_proc_total},
      {"Inbound: Response Send (SSL)", metrics.response_send},
      {"Request Complete (full cycle)", metrics.request_complete}
    ]

    Enum.each(timing_metrics, fn {name, samples} ->
      report_timing_metric(name, samples)
    end)
  end

  defp report_request_prep_breakdown(metrics) do
    if metrics.request_prep_routing_rules != [] do
      IO.puts("\n  REQUEST PREP BREAKDOWN (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      prep_metrics = [
        {"  Routing Rules", metrics.request_prep_routing_rules},
        {"  Should Record Check", metrics.request_prep_should_record},
        {"  Broadcast Request", metrics.request_prep_broadcast}
      ]

      Enum.each(prep_metrics, fn {name, samples} ->
        report_timing_metric(name, samples)
      end)
    end
  end

  defp report_broadcast_metrics(metrics) do
    if metrics.broadcast_total != [] do
      IO.puts("\n  BROADCAST REQUEST BREAKDOWN (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      broadcast_metrics = [
        {"  URL Parse", metrics.broadcast_url_parse},
        {"  Header Redaction", metrics.broadcast_header_redact},
        {"  Query Redaction", metrics.broadcast_query_redact},
        {"  StreamBuffer.add_message", metrics.broadcast_stream_buffer},
        {"  Total", metrics.broadcast_total}
      ]

      Enum.each(broadcast_metrics, fn {name, samples} ->
        report_timing_metric(name, samples)
      end)
    end
  end

  defp report_response_processing_metrics(metrics) do
    if metrics.resp_proc_total != [] do
      IO.puts("\n  RESPONSE PROCESSING BREAKDOWN (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      resp_proc_metrics = [
        {"  Body Capture Resolution", metrics.resp_proc_body_capture},
        {"  Spy Assertion Evaluation", metrics.resp_proc_spy_eval},
        {"  Record Async (Task.start)", metrics.resp_proc_record_async},
        {"  Total", metrics.resp_proc_total}
      ]

      Enum.each(resp_proc_metrics, fn {name, samples} ->
        report_timing_metric(name, samples)
      end)
    end
  end

  defp report_routing_rules_detailed(metrics) do
    has_compiled = metrics.routing_rules_compiled != []
    has_interpreted = metrics.routing_rules_interpreted != []

    if has_compiled or has_interpreted do
      IO.puts("\n  ROUTING RULES EVALUATION BREAKDOWN (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      if has_compiled do
        IO.puts("  Compiled Mode:")

        compiled_metrics = [
          {"    Module Evaluation", metrics.routing_rules_compiled_module_eval},
          {"    Transformation", metrics.routing_rules_compiled_transform},
          {"    Total", metrics.routing_rules_compiled}
        ]

        Enum.each(compiled_metrics, fn {name, samples} ->
          report_timing_metric(name, samples)
        end)
      end

      if has_interpreted do
        IO.puts("  Interpreted Mode:")

        interpreted_metrics = [
          {"    Rules Fetch", metrics.routing_rules_interpreted_fetch},
          {"    Condition Matching", metrics.routing_rules_interpreted_match},
          {"    Transformation", metrics.routing_rules_interpreted_transform},
          {"    Total", metrics.routing_rules_interpreted}
        ]

        Enum.each(interpreted_metrics, fn {name, samples} ->
          report_timing_metric(name, samples)
        end)
      end
    end
  end

  defp report_test_matching_detailed(metrics) do
    has_test_matching = metrics.test_matching != []

    if has_test_matching do
      total_checks = metrics.test_matching_matched_count + metrics.test_matching_not_matched_count

      IO.puts("\n  TEST MATCHING BREAKDOWN (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      test_metrics = [
        {"  Test Lookup", metrics.test_matching_lookup},
        {"  Condition Matching", metrics.test_matching_match},
        {"  Test Execution", metrics.test_matching_execute},
        {"  Total", metrics.test_matching}
      ]

      Enum.each(test_metrics, fn {name, samples} ->
        report_timing_metric(name, samples)
      end)

      if total_checks > 0 do
        IO.puts("")
        IO.puts("  Match Statistics:")
        IO.puts("    Matched: #{metrics.test_matching_matched_count}")
        IO.puts("    Not Matched: #{metrics.test_matching_not_matched_count}")

        match_rate =
          Float.round(metrics.test_matching_matched_count / total_checks * 100, 1)

        IO.puts("    Match Rate: #{match_rate}%")
      end
    end
  end

  defp report_connection_lifecycle_counters(metrics) do
    if metrics.idle_timeout_count > 0 or metrics.connection_closed_count > 0 or
         Map.get(metrics, :http2_goaway_count, 0) > 0 do
      IO.puts("  Outbound: Idle Timeouts: #{metrics.idle_timeout_count}")
      IO.puts("  Outbound: Closed (remote/error): #{metrics.connection_closed_count}")
      IO.puts("  Outbound: HTTP/2 GOAWAY: #{Map.get(metrics, :http2_goaway_count, 0)}")
    end
  end

  defp report_inbound_http2_stream_limiting(metrics) do
    queued = Map.get(metrics, :inbound_http2_streams_queued, 0)
    dequeued = Map.get(metrics, :inbound_http2_streams_dequeued, 0)
    wait_times = Map.get(metrics, :inbound_http2_pending_wait_times, [])
    refused = metrics.inbound_http2_streams_refused
    exhausted = Map.get(metrics, :stream_budget_exhausted, 0)
    decreases = Map.get(metrics, :stream_budget_decreases, 0)
    increases = Map.get(metrics, :stream_budget_increases, 0)
    reclaimed = Map.get(metrics, :stream_budget_reclaimed, 0)
    rst_flow = Map.get(metrics, :inbound_http2_rst_stream_flow_timeout, 0)
    updates = Map.get(metrics, :inbound_http2_max_streams_updates, [])

    has_data =
      queued > 0 or refused > 0 or exhausted > 0 or decreases > 0 or increases > 0 or
        rst_flow > 0 or reclaimed > 0

    if has_data do
      IO.puts("\n  INBOUND HTTP/2 STREAM LIMITING")
      IO.puts("  " <> String.duplicate("-", 40))

      report_pending_queue(queued, dequeued, wait_times)
      report_stream_refusals(refused, exhausted)
      report_rst_flow(rst_flow)
      report_aimd(decreases, increases)
      report_reclaimed(reclaimed)
      report_stream_reductions(updates)
    end
  end

  defp report_reclaimed(0), do: :ok

  defp report_reclaimed(reclaimed) do
    IO.puts("  Budget claims reclaimed from dead handlers: #{reclaimed}")
  end

  defp report_pending_queue(0, _dequeued, _wait_times), do: :ok

  defp report_pending_queue(queued, dequeued, wait_times) do
    timed_out = max(0, queued - dequeued)
    IO.puts("  Streams queued (pending): #{queued}")
    IO.puts("  Streams dequeued (promoted): #{dequeued}")
    if timed_out > 0, do: IO.puts("  Streams timed out or still pending: #{timed_out}")

    if wait_times != [] do
      sorted = Enum.sort(wait_times)
      count = length(sorted)
      avg = Enum.sum(sorted) / count
      p50 = Enum.at(sorted, div(count, 2))
      p95 = Enum.at(sorted, trunc(count * 0.95))
      max_wait = List.last(sorted)

      IO.puts(
        "  Queue wait time: avg=#{round(avg)}ms, p50=#{p50}ms, p95=#{p95}ms, max=#{max_wait}ms"
      )
    end
  end

  defp report_stream_refusals(refused, exhausted) do
    if refused > 0, do: IO.puts("  Streams refused (max_concurrent_streams): #{refused}")
    if exhausted > 0, do: IO.puts("  Streams refused (stream_budget exhausted): #{exhausted}")

    if refused > 0 or exhausted > 0 do
      IO.puts("  Total streams refused: #{refused + exhausted}")
    end
  end

  defp report_rst_flow(0), do: :ok

  defp report_rst_flow(rst_flow) do
    IO.puts("  RST_STREAM sent (flow control timeout): #{rst_flow}")
  end

  defp report_aimd(0, 0), do: :ok

  defp report_aimd(decreases, increases) do
    IO.puts("  StreamBudget AIMD: #{decreases} decrease(s), #{increases} increase(s)")
  end

  defp report_stream_reductions([]), do: :ok

  defp report_stream_reductions(updates) do
    reductions = Enum.filter(updates, fn {old, new} -> new < old end)

    if reductions != [] do
      min_new = reductions |> Enum.map(&elem(&1, 1)) |> Enum.min()
      max_old = reductions |> Enum.map(&elem(&1, 0)) |> Enum.max()

      IO.puts(
        "  max_concurrent_streams reductions: #{length(reductions)} " <>
          "(#{max_old} → #{min_new} min observed)"
      )
    end
  end

  defp report_http2_connection_management(metrics) do
    has_h2_mgmt_data =
      metrics.http2_connections_created > 0 or
        metrics.http2_connections_exhausted > 0 or
        map_size(metrics.http2_fallback_reasons) > 0 or
        metrics.http2_queue_wait_count > 0 or
        metrics.http2_pool_mailbox_depths != []

    if has_h2_mgmt_data do
      IO.puts("\n  HTTP/2 OUTBOUND CONNECTION MANAGEMENT")
      IO.puts("  " <> String.duplicate("-", 40))

      report_http2_connection_counts(metrics)
      report_http2_pool_mailbox(metrics)
      report_http2_stream_contention(metrics)
      report_http2_queue_waiting(metrics)
      report_http2_fallback_reasons(metrics)
      report_http2_per_host_stats()
    end

    # Report HTTP/2 TTFB if we have data
    report_http2_ttfb(metrics)

    # Report connection admission stats if any rejections
    report_connection_admission(metrics)
  end

  defp report_connection_admission(metrics) do
    admitted = metrics.connection_admission_admitted
    rejected_handshake = metrics.connection_admission_rejected_handshake_limit
    rejected_total = metrics.connection_admission_rejected_total_limit
    rejected_worker = metrics.connection_admission_rejected_accept_worker
    max_pending = metrics.connection_admission_max_pending
    limit = Map.get(metrics, :connection_admission_limit, 500)

    total_rejected = rejected_handshake + rejected_total + rejected_worker

    if admitted > 0 or total_rejected > 0 do
      IO.puts("\n  CONNECTION ADMISSION CONTROL")
      IO.puts("  " <> String.duplicate("-", 40))
      IO.puts("  Admitted: #{admitted}")
      IO.puts("  Max concurrent pending: #{max_pending}/#{limit}")

      if total_rejected > 0 do
        IO.puts("  Rejected: #{total_rejected}")
        IO.puts("    Due to handshake limit: #{rejected_handshake}")
        IO.puts("    Due to total conn limit: #{rejected_total}")
        IO.puts("    By accept worker: #{rejected_worker}")

        rejection_rate =
          if admitted + total_rejected > 0 do
            Float.round(total_rejected * 100 / (admitted + total_rejected), 1)
          else
            0.0
          end

        IO.puts("  Rejection rate: #{rejection_rate}%")
      end

      # Connection close breakdown
      proto_detect = metrics.connection_closed_protocol_detection
      direct_tls = metrics.connection_closed_direct_tls
      other_close = metrics.connection_closed_other
      total_closed = proto_detect + direct_tls + other_close

      if total_closed > 0 do
        IO.puts("  Connection close breakdown:")
        IO.puts("    Protocol detection failed: #{proto_detect}")
        IO.puts("    Direct TLS rejected: #{direct_tls}")
        IO.puts("    Other: #{other_close}")
      end
    end
  end

  defp report_http2_ttfb(metrics) do
    ttfb_samples = extract_values(metrics.http2_ttfb)

    if ttfb_samples != [] do
      IO.puts("\n  HTTP/2 TIME TO FIRST BYTE (Backend Latency)")
      IO.puts("  " <> String.duplicate("-", 40))

      sorted = Enum.sort(ttfb_samples)
      count = length(sorted)
      avg = Enum.sum(sorted) / count
      min_v = List.first(sorted)
      max_v = List.last(sorted)
      p50 = Enum.at(sorted, div(count, 2)) || 0
      p95_idx = (round(count * 0.95) - 1) |> max(0)
      p95 = Enum.at(sorted, p95_idx) || max_v
      p99_idx = (round(count * 0.99) - 1) |> max(0)
      p99 = Enum.at(sorted, p99_idx) || max_v

      IO.puts("  Samples: #{count}")

      IO.puts(
        "    min=#{format_duration(min_v)}, avg=#{format_duration(avg)}, " <>
          "p50=#{format_duration(p50)}, p95=#{format_duration(p95)}, " <>
          "p99=#{format_duration(p99)}, max=#{format_duration(max_v)}"
      )

      # Compare TTFB to total request time to show backend vs transfer time
      request_samples = extract_values(metrics.request_http2)

      if request_samples != [] do
        req_avg = Enum.sum(request_samples) / length(request_samples)
        transfer_avg = req_avg - avg

        IO.puts("  Breakdown (avg):")
        IO.puts("    TTFB (backend): #{format_duration(avg)}")
        IO.puts("    Transfer time: #{format_duration(transfer_avg)}")
        IO.puts("    Total request: #{format_duration(req_avg)}")
      end
    end
  end

  defp report_http2_connection_counts(metrics) do
    if metrics.http2_connections_created > 0 do
      IO.puts("  Connections created (on demand): #{metrics.http2_connections_created}")
    end

    if metrics.http2_connections_exhausted > 0 do
      IO.puts("  Connections exhausted (backpressure): #{metrics.http2_connections_exhausted}")
    end
  end

  defp report_http2_pool_mailbox(metrics) do
    depths = metrics.http2_pool_mailbox_depths

    if depths != [] do
      sorted = Enum.sort(depths)
      count = length(sorted)
      avg = Enum.sum(sorted) / count
      max = List.last(sorted)
      p50 = Enum.at(sorted, div(count, 2)) || 0
      p95 = Enum.at(sorted, round(count * 0.95) - 1) || max
      p99 = Enum.at(sorted, round(count * 0.99) - 1) || max

      IO.puts("  Pool mailbox depth: samples=#{count}")
      IO.puts("    avg=#{Float.round(avg, 1)}, p50=#{p50}, p95=#{p95}, p99=#{p99}, max=#{max}")

      if metrics.http2_mailbox_full_count > 0 do
        IO.puts("    Rejections (mailbox full): #{metrics.http2_mailbox_full_count}")
      end

      if metrics.http2_pool_fallback_found > 0 or metrics.http2_pool_fallback_all_full > 0 do
        IO.puts("    Pool fallback attempts:")
        IO.puts("      Found alternative: #{metrics.http2_pool_fallback_found}")
        IO.puts("      All pools full: #{metrics.http2_pool_fallback_all_full}")
      end

      if metrics.http2_pool_cleanups > 0 do
        IO.puts("    Pool lifecycle:")
        IO.puts("      Cleanups: #{metrics.http2_pool_cleanups}")

        if metrics.http2_pool_sparse_indices > 0 do
          IO.puts("      Sparse index events: #{metrics.http2_pool_sparse_indices}")
        end
      end
    end
  end

  defp report_http2_stream_contention(metrics) do
    if metrics.http2_stream_contention_count > 0 do
      IO.puts("  Stream contention (race conditions): #{metrics.http2_stream_contention_count}")

      if metrics.http2_immediate_retry_success > 0 do
        IO.puts("    Immediate retry success: #{metrics.http2_immediate_retry_success}")
        report_sorted_reason_counts(metrics.http2_immediate_retry_reasons, "      - ")
      end
    end
  end

  defp report_http2_queue_waiting(metrics) do
    if metrics.http2_queue_wait_count > 0 do
      IO.puts("  Queue waiting (actual waits):")
      IO.puts("    Requests that waited: #{metrics.http2_queue_wait_count}")
      IO.puts("    Successful (got capacity): #{metrics.http2_queue_wait_success}")
      IO.puts("    Timeouts (fell back): #{metrics.http2_queue_wait_timeout}")

      if metrics.http2_post_queue_retry_success > 0 do
        IO.puts("    Post-queue retry success: #{metrics.http2_post_queue_retry_success}")
      end

      report_wait_time_stats(metrics.http2_queue_wait_times)
    end
  end

  defp report_wait_time_stats(wait_times_data) do
    wait_times = extract_values(wait_times_data)

    if wait_times != [] do
      sorted = Enum.sort(wait_times)
      count = length(sorted)
      avg = Enum.sum(sorted) / count
      max = List.last(sorted)
      p95 = Enum.at(sorted, round(count * 0.95) - 1) || max
      IO.puts("    Wait times: avg=#{Float.round(avg, 1)}ms, p95=#{p95}ms, max=#{max}ms")
    end
  end

  defp report_http2_fallback_reasons(metrics) do
    if map_size(metrics.http2_fallback_reasons) > 0 do
      total_fallbacks = Enum.sum(Map.values(metrics.http2_fallback_reasons))
      IO.puts("  HTTP/1.1 fallbacks: #{total_fallbacks}")
      report_sorted_reason_counts(metrics.http2_fallback_reasons, "    - ")
    end
  end

  defp report_sorted_reason_counts(reasons_map, prefix) do
    if map_size(reasons_map) > 0 do
      reasons_map
      |> Enum.sort_by(fn {_reason, count} -> -count end)
      |> Enum.each(fn {reason, count} ->
        IO.puts("#{prefix}#{reason}: #{count}")
      end)
    end
  end

  defp report_http2_streaming_metrics(metrics) do
    has_h2_data =
      metrics.streaming_headers_total != [] or
        metrics.h2_task_schedule_delay != [] or
        metrics.h2_message_queue_delay != [] or
        metrics.hpax_direct_headers != [] or
        metrics.hpax_decode != [] or
        metrics.upstream_call != [] or
        metrics.h2_request_build != [] or
        metrics.h2_writer_completion != []

    if has_h2_data do
      IO.puts("\n  HTTP/2 STREAMING RESPONSE METRICS (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      report_h2_hot_path_metrics(metrics)
      report_h2_task_delays(metrics)
      report_h2_stream_queue_delays(metrics)
      report_h2_headers_send(metrics)
      report_h2_data_send(metrics)
      report_h2_stream_complete(metrics)
    end
  end

  defp report_h2_hot_path_metrics(metrics) do
    if metrics.hpax_decode != [] do
      IO.puts("  HPAX Decode (inbound header decompression):")
      report_timing_metric("    Decode", metrics.hpax_decode)
    end

    if metrics.h2_request_build != [] do
      IO.puts("  Request Build (URL, headers, auth in task):")
      report_timing_metric("    Duration", metrics.h2_request_build)
    end

    if metrics.upstream_call != [] do
      IO.puts("  Upstream Call (HttpClientAdapter request → response):")
      report_timing_metric("    Duration", metrics.upstream_call)
    end

    if metrics.hpax_direct_headers != [] do
      IO.puts("  HPAX Direct Headers (outbound encode + socket write):")
      report_timing_metric("    Duration", metrics.hpax_direct_headers)
    end

    if metrics.h2_writer_completion != [] do
      IO.puts("  Writer Completion (flush + END_STREAM/RST_STREAM):")
      report_timing_metric("    Duration", metrics.h2_writer_completion)
    end
  end

  defp report_h2_task_delays(metrics) do
    if metrics.h2_task_schedule_delay != [] do
      IO.puts("  Task Schedule Delay (headers recv → task start):")
      report_timing_metric("    Delay", metrics.h2_task_schedule_delay)
    end

    if metrics.h2_message_queue_delay != [] do
      IO.puts("  Message Queue Delay (task send → handler recv):")
      report_timing_metric("    Delay", metrics.h2_message_queue_delay)
    end
  end

  defp report_h2_stream_queue_delays(metrics) do
    has_stream_queue_data =
      metrics.h2_stream_queue_status != [] or
        metrics.h2_stream_queue_headers != [] or
        metrics.h2_stream_queue_data != []

    if has_stream_queue_data do
      IO.puts("  Streaming Message Queue Delays:")

      if metrics.h2_stream_queue_status != [] do
        report_timing_metric("    Status msgs", metrics.h2_stream_queue_status)
      end

      if metrics.h2_stream_queue_headers != [] do
        report_timing_metric("    Headers msgs", metrics.h2_stream_queue_headers)
      end

      if metrics.h2_stream_queue_data != [] do
        report_timing_metric(
          "    Data msgs (#{Enum.count(metrics.h2_stream_queue_data)} chunks)",
          metrics.h2_stream_queue_data
        )
      end
    end
  end

  defp report_h2_headers_send(metrics) do
    IO.puts("  Headers Send:")
    report_timing_metric("    Total", metrics.streaming_headers_total)
    report_timing_metric("    HPACK Encode", metrics.streaming_headers_encode)
    report_timing_metric("    Socket Send", metrics.streaming_headers_send)
  end

  defp report_h2_data_send(metrics) do
    if metrics.streaming_data_duration != [] do
      IO.puts("  Data Send:")
      report_timing_metric("    Per-chunk duration", metrics.streaming_data_duration)
      IO.puts("    Total chunks: #{metrics.streaming_data_chunks}")
      IO.puts("    Total bytes: #{format_bytes(sum_values(metrics.streaming_data_bytes))}")
    end
  end

  defp report_h2_stream_complete(metrics) do
    if metrics.streaming_complete_total != [] do
      IO.puts("  Stream Complete:")
      report_timing_metric("    Total", metrics.streaming_complete_total)
      report_timing_metric("    Final frame send", metrics.streaming_complete_send)
      report_timing_metric("    Record async call", metrics.streaming_complete_record)

      IO.puts(
        "    Total bytes sent: #{format_bytes(sum_values(metrics.streaming_complete_bytes))}"
      )
    end
  end

  defp report_exchange_buffer_metrics(metrics) do
    total_inserts = metrics.exchange_buffer_direct_inserts + metrics.exchange_buffer_bulk_inserts
    has_data = total_inserts > 0 or metrics.exchange_buffer_flush_count > 0

    if has_data do
      IO.puts("\n  EXCHANGE BUFFER (Adaptive Bulk Insert)")
      IO.puts("  " <> String.duplicate("-", 40))

      report_buffer_status()
      report_buffer_live_stats()
      report_buffer_insert_stats(metrics, total_inserts)
      report_buffer_timing(metrics)
      report_buffer_flush_stats(metrics)
      report_buffer_mode_changes(metrics)
      report_buffer_errors(metrics)
    end
  end

  defp report_buffer_status do
    buffer_enabled = Application.get_env(:reactive_proxy, :exchange_buffer_enabled, false)
    IO.puts("  Status: #{if buffer_enabled, do: "ENABLED", else: "DISABLED"}")
  end

  defp report_buffer_live_stats do
    buffer_stats = ExchangeBuffer.stats()
    IO.puts("  Current mode: #{if buffer_stats.buffering, do: "BUFFERING", else: "DIRECT"}")
    IO.puts("  Current rate: #{Float.round(buffer_stats.current_rate, 1)}/sec")
    IO.puts("  Buffer size: #{buffer_stats.buffer_size} pending")
    IO.puts("  Threshold: #{buffer_stats.threshold}/sec")
  catch
    :exit, _ -> :ok
  end

  defp report_buffer_insert_stats(metrics, total_inserts) when total_inserts > 0 do
    IO.puts("\n  Insert Statistics:")
    IO.puts("    Direct inserts: #{metrics.exchange_buffer_direct_inserts}")
    IO.puts("    Bulk inserts: #{metrics.exchange_buffer_bulk_inserts}")

    direct_pct = Float.round(metrics.exchange_buffer_direct_inserts / total_inserts * 100, 1)
    bulk_pct = Float.round(metrics.exchange_buffer_bulk_inserts / total_inserts * 100, 1)
    IO.puts("    Ratio: #{direct_pct}% direct, #{bulk_pct}% bulk")
  end

  defp report_buffer_insert_stats(_metrics, _total_inserts), do: :ok

  defp report_buffer_timing(metrics) do
    if metrics.exchange_buffer_direct_duration != [] do
      IO.puts("\n  Direct Insert Timing:")
      report_timing_metric("    Duration", metrics.exchange_buffer_direct_duration)
    end

    if metrics.exchange_buffer_bulk_duration != [] do
      IO.puts("\n  Bulk Insert Timing:")
      report_timing_metric("    Duration", metrics.exchange_buffer_bulk_duration)
    end
  end

  defp report_buffer_flush_stats(metrics) when metrics.exchange_buffer_flush_count > 0 do
    IO.puts("\n  Flush Statistics:")
    IO.puts("    Flush count: #{metrics.exchange_buffer_flush_count}")

    report_flush_sizes(metrics.exchange_buffer_flush_sizes)
    report_flush_latencies(metrics.exchange_buffer_flush_latencies)
  end

  defp report_buffer_flush_stats(_metrics), do: :ok

  defp report_flush_sizes(flush_sizes_data) do
    sizes = extract_values(flush_sizes_data)

    if sizes != [] do
      avg_size = Enum.sum(sizes) / Enum.count(sizes)
      max_size = Enum.max(sizes)
      IO.puts("    Batch sizes: avg=#{Float.round(avg_size, 1)}, max=#{max_size}")
    end
  end

  defp report_flush_latencies(flush_latencies_data) do
    latencies = extract_values(flush_latencies_data)

    if latencies != [] do
      avg_latency = Enum.sum(latencies) / Enum.count(latencies)
      max_latency = Enum.max(latencies)

      IO.puts(
        "    Buffer latency: avg=#{Float.round(avg_latency, 1)}ms, max=#{Float.round(max_latency, 1)}ms"
      )
    end
  end

  defp report_buffer_mode_changes(metrics) when metrics.exchange_buffer_mode_changes != [] do
    IO.puts("\n  Mode Changes:")
    IO.puts("    Total switches: #{Enum.count(metrics.exchange_buffer_mode_changes)}")

    metrics.exchange_buffer_mode_changes
    |> Enum.take(5)
    |> Enum.reverse()
    |> Enum.each(fn {mode, rate} ->
      IO.puts("    → #{mode} at #{Float.round(rate, 1)}/sec")
    end)
  end

  defp report_buffer_mode_changes(_metrics), do: :ok

  defp report_buffer_errors(metrics) when map_size(metrics.exchange_buffer_errors) > 0 do
    IO.puts("\n  Errors:")

    Enum.each(metrics.exchange_buffer_errors, fn {error_type, count} ->
      IO.puts("    #{error_type}: #{count}")
    end)
  end

  defp report_buffer_errors(_metrics), do: :ok

  defp report_websocket_metrics(metrics) do
    total_connections = metrics.ws_connections_opened + metrics.ws_connections_closed
    total_messages = metrics.ws_messages_client_to_server + metrics.ws_messages_server_to_client
    has_data = total_connections > 0 or total_messages > 0 or metrics.ws_rejected > 0

    if has_data do
      IO.puts("\n  WEBSOCKET METRICS")
      IO.puts("  " <> String.duplicate("-", 40))

      IO.puts("  Connections:")
      IO.puts("    Opened: #{metrics.ws_connections_opened}")
      IO.puts("    Closed: #{metrics.ws_connections_closed}")

      if metrics.ws_upgrade_failed > 0 do
        IO.puts("    Upgrade failed: #{metrics.ws_upgrade_failed}")
      end

      if metrics.ws_rejected > 0 do
        IO.puts("    Rejected (disabled): #{metrics.ws_rejected}")
      end

      if metrics.ws_upgrade_times != [] do
        IO.puts("\n  Upgrade Timing:")
        report_timing_metric("    Total duration", metrics.ws_upgrade_times)

        # Show breakdown if available
        if metrics.ws_upgrade_db_times != [] do
          report_timing_metric("    DB record_session", metrics.ws_upgrade_db_times)
        end

        if metrics.ws_upgrade_connect_times != [] do
          report_timing_metric("    Upstream connect", metrics.ws_upgrade_connect_times)
        end
      end

      if total_messages > 0 do
        IO.puts("\n  Messages:")

        IO.puts(
          "    Client → Server: #{metrics.ws_messages_client_to_server} (#{format_bytes(metrics.ws_bytes_client_to_server)})"
        )

        IO.puts(
          "    Server → Client: #{metrics.ws_messages_server_to_client} (#{format_bytes(metrics.ws_bytes_server_to_client)})"
        )

        IO.puts("    Total: #{total_messages}")
      end

      # Report forward latency (proxy processing overhead per message)
      report_websocket_overhead(metrics)
    end
  end

  defp report_websocket_overhead(metrics) do
    c2s_latencies = metrics.ws_forward_latency_client_to_server
    s2c_latencies = metrics.ws_forward_latency_server_to_client
    all_latencies = c2s_latencies ++ s2c_latencies

    if all_latencies != [] do
      IO.puts("\n  WEBSOCKET PROXY OVERHEAD (forward latency per message)")
      IO.puts("  " <> String.duplicate("-", 40))

      if c2s_latencies != [] do
        report_timing_metric("    Client → Server", c2s_latencies)
      end

      if s2c_latencies != [] do
        report_timing_metric("    Server → Client", s2c_latencies)
      end

      if c2s_latencies != [] and s2c_latencies != [] do
        report_timing_metric("    Combined", all_latencies)
      end
    end
  end

  defp report_proxy_overhead([_ | _] = overhead_samples) do
    stats = calculate_stats(overhead_samples)

    IO.puts("\n  PROXY OVERHEAD (per-request, direct measurement)")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  #{length(overhead_samples)} samples")
    IO.puts("  Average overhead: #{format_us(stats.avg)}")
    IO.puts("  P95 overhead:     #{format_us(stats.p95)}")
    IO.puts("  Max overhead:     #{format_us(stats.max)}")
  end

  defp report_proxy_overhead(_) do
    IO.puts("\n  PROXY OVERHEAD: No per-request overhead samples yet")
  end

  defp report_per_protocol_overhead(h1_overhead, h2_overhead) do
    IO.puts("\n  PER-PROTOCOL OVERHEAD")
    IO.puts("  " <> String.duplicate("-", 40))

    case h1_overhead do
      [_ | _] ->
        h1_stats = calculate_stats(h1_overhead)

        IO.puts(
          "  HTTP/1.1: #{length(h1_overhead)} requests — avg #{format_us(h1_stats.avg)}, p95 #{format_us(h1_stats.p95)}"
        )

      _ ->
        IO.puts("  HTTP/1.1: No data")
    end

    case h2_overhead do
      [_ | _] ->
        h2_stats = calculate_stats(h2_overhead)

        IO.puts(
          "  HTTP/2:   #{length(h2_overhead)} requests — avg #{format_us(h2_stats.avg)}, p95 #{format_us(h2_stats.p95)}"
        )

      _ ->
        IO.puts("  HTTP/2:   No data")
    end
  end

  defp report_timing_metric(name, [_ | _] = raw_samples) do
    # Extract values from {tenant_id, value} tuples
    values = extract_values(raw_samples)

    if values == [] do
      IO.puts("  #{name}: No samples")
    else
      sorted = Enum.sort(values)
      count = length(sorted)
      avg = Enum.sum(sorted) / count
      min = List.first(sorted)
      max = List.last(sorted)
      p50 = Enum.at(sorted, div(count, 2)) || 0
      p95 = Enum.at(sorted, round(count * 0.95) - 1) || max
      p99 = Enum.at(sorted, round(count * 0.99) - 1) || max

      IO.puts("  #{name}:")
      IO.puts("    count=#{count}, min=#{format_us(min)}, avg=#{format_us(avg)}")

      IO.puts(
        "    p50=#{format_us(p50)}, p95=#{format_us(p95)}, p99=#{format_us(p99)}, max=#{format_us(max)}"
      )
    end
  end

  defp report_timing_metric(name, _samples) do
    IO.puts("  #{name}: No samples")
  end

  defp report_http2_per_host_stats do
    stats = PoolStats.get_http2_connection_stats()

    if stats.hosts != [] do
      IO.puts(
        "  Per-host connections (max: #{stats.max_connections_per_host}, busy threshold: #{stats.busy_threshold}):"
      )

      stats.hosts
      |> Enum.sort_by(fn h -> -h.connection_count end)
      |> Enum.take(10)
      |> Enum.each(fn host ->
        IO.puts(
          "    #{host.host}:#{host.port}: #{host.connection_count} conn, " <>
            "#{host.total_open_streams}/#{host.total_max_streams} streams (#{host.avg_utilization}%)"
        )
      end)

      host_count = Enum.count(stats.hosts)

      if host_count > 10 do
        IO.puts("    ... and #{host_count - 10} more hosts")
      end
    end
  rescue
    e ->
      Logger.debug("Failed to get HTTP/2 per-host stats: #{inspect(e)}")
      :ok
  end

  defp report_db_queue_metrics(metrics) do
    main_count = length(metrics.db_main_queue_time)
    traffic_count = length(metrics.db_traffic_queue_time)

    if main_count > 0 or traffic_count > 0 do
      IO.puts("\n  DATABASE QUERY METRICS")
      IO.puts("  " <> String.duplicate("-", 40))

      if main_count > 0 do
        report_repo_metrics("Main Repo", metrics.db_main_queue_time, metrics.db_main_query_time)
      end

      if traffic_count > 0 do
        report_repo_metrics(
          "Traffic Repo",
          metrics.db_traffic_queue_time,
          metrics.db_traffic_query_time
        )
      end
    end
  end

  defp report_repo_metrics(name, queue_samples, query_samples) do
    avg_queue = Enum.sum(queue_samples) / length(queue_samples)
    avg_query = Enum.sum(query_samples) / length(query_samples)
    max_queue = Enum.max(queue_samples)
    max_query = Enum.max(query_samples)

    IO.puts("  #{name}: #{length(queue_samples)} queries")
    IO.puts("    Queue: avg=#{format_us(avg_queue)}, max=#{format_us(max_queue)}")
    IO.puts("    Query: avg=#{format_us(avg_query)}, max=#{format_us(max_query)}")
  end

  defp report_flow_control_metrics(metrics) do
    total_updates = metrics.flow_control_window_updates
    total_bytes = metrics.flow_control_window_update_bytes
    alarms_triggered = metrics.flow_control_buffer_alarms_triggered
    alarms_cleared = metrics.flow_control_buffer_alarms_cleared
    pause_count = metrics.flow_control_backpressure_pause
    resume_count = metrics.flow_control_backpressure_resume
    wu_received = metrics.flow_control_window_update_received
    failures = metrics.flow_control_update_failures

    if total_updates > 0 or alarms_triggered > 0 or pause_count > 0 or wu_received > 0 do
      IO.puts("\n  HTTP/2 FLOW CONTROL")
      IO.puts("  " <> String.duplicate("-", 40))

      IO.puts("  WINDOW_UPDATE sent: #{total_updates}")
      IO.puts("    Total bytes acknowledged: #{format_bytes(total_bytes)}")

      IO.puts("  Flow control mode:")
      report_flow_control_mode(metrics)

      if failures > 0, do: IO.puts("    Failed: #{failures}")

      if alarms_triggered > 0 or alarms_cleared > 0 do
        IO.puts("  Buffer alarms: #{alarms_triggered} triggered, #{alarms_cleared} cleared")
      end

      if pause_count > 0 or resume_count > 0 do
        IO.puts("  Backpressure signals: #{pause_count} pause, #{resume_count} resume")
      end
    end

    report_inbound_flow_control_metrics(metrics)
    report_outbound_body_streaming_metrics(metrics)
  end

  defp report_flow_control_mode(metrics) do
    wu_received = metrics.flow_control_window_update_received
    conn_immediate = metrics.flow_control_connection_immediate_updates
    stream_only = metrics.flow_control_stream_only_updates
    total_bytes = metrics.flow_control_window_update_bytes

    cond do
      wu_received > 0 ->
        report_notify_window_update_mode(metrics)

      conn_immediate > 0 or stream_only > 0 ->
        report_per_stream_backpressure_mode(metrics)

      metrics.flow_control_mint_pending_bytes > 0 ->
        report_manual_mode(metrics)

      total_bytes > 0 ->
        IO.puts("    ✗ AUTO (auto_window_update: true)")
        IO.puts("    Mint sent WINDOW_UPDATE automatically - our acks were no-ops")

      true ->
        IO.puts("    No activity")
    end
  end

  defp report_notify_window_update_mode(metrics) do
    IO.puts("    ✓ NOTIFY_WINDOW_UPDATE (backpressure-aware body streaming)")
    IO.puts("    WINDOW_UPDATE received: #{metrics.flow_control_window_update_received}")
    IO.puts("      Connection-level: #{metrics.flow_control_window_update_received_connection}")
    IO.puts("      Stream-level: #{metrics.flow_control_window_update_received_stream}")

    IO.puts(
      "      Total window increment: #{format_bytes(metrics.flow_control_window_update_received_bytes)}"
    )
  end

  defp report_per_stream_backpressure_mode(metrics) do
    conn_immediate = metrics.flow_control_connection_immediate_updates
    conn_immediate_bytes = metrics.flow_control_connection_immediate_bytes
    stream_only = metrics.flow_control_stream_only_updates
    stream_only_bytes = metrics.flow_control_stream_only_bytes
    conn_only = metrics.flow_control_connection_only_updates

    IO.puts("    ✓ PER-STREAM BACKPRESSURE (auto_window_update: false)")

    IO.puts(
      "    Connection window: #{conn_immediate} updates, #{format_bytes(conn_immediate_bytes)} (immediate)"
    )

    IO.puts(
      "    Stream windows: #{stream_only} updates, #{format_bytes(stream_only_bytes)} (threshold-based)"
    )

    if conn_only > 0, do: IO.puts("    Fallback (stream closed): #{conn_only}")
  end

  defp report_manual_mode(metrics) do
    total_updates = metrics.flow_control_window_updates
    conn_only = metrics.flow_control_connection_only_updates

    IO.puts("    ✓ MANUAL (auto_window_update: false)")
    IO.puts("    Pending ack count: #{total_updates} calls")

    IO.puts(
      "    Bytes tracked: #{format_bytes(metrics.flow_control_mint_pending_bytes)} (counter, not buffered)"
    )

    IO.puts("    Connection-only (stream closed): #{conn_only}")
  end

  defp report_inbound_flow_control_metrics(metrics) do
    total_updates = metrics.inbound_fc_window_updates
    total_bytes = metrics.inbound_fc_window_update_bytes
    conn_updates = metrics.inbound_fc_connection_updates
    conn_bytes = metrics.inbound_fc_connection_bytes
    stream_updates = metrics.inbound_fc_stream_updates
    stream_bytes = metrics.inbound_fc_stream_bytes
    flush_updates = metrics.inbound_fc_flush_updates
    flush_bytes = metrics.inbound_fc_flush_bytes
    alarms_triggered = metrics.inbound_fc_buffer_alarms_triggered
    alarms_cleared = metrics.inbound_fc_buffer_alarms_cleared

    if total_updates > 0 or alarms_triggered > 0 do
      IO.puts("\n  HTTP/2 INBOUND FLOW CONTROL (Request Bodies)")
      IO.puts("  " <> String.duplicate("-", 40))

      IO.puts("  WINDOW_UPDATE sent: #{total_updates}")
      IO.puts("    Total bytes acknowledged: #{format_bytes(total_bytes)}")

      if conn_updates > 0 or stream_updates > 0 do
        IO.puts("  Flow control mode:")
        IO.puts("    ✓ THRESHOLD-BASED BACKPRESSURE")

        IO.puts("    Connection window: #{conn_updates} updates, #{format_bytes(conn_bytes)}")

        IO.puts("    Stream windows: #{stream_updates} updates, #{format_bytes(stream_bytes)}")

        if flush_updates > 0 do
          IO.puts(
            "    End-of-stream flush: #{flush_updates} updates, #{format_bytes(flush_bytes)}"
          )
        end
      end

      if alarms_triggered > 0 or alarms_cleared > 0 do
        IO.puts("  Buffer alarms: #{alarms_triggered} triggered, #{alarms_cleared} cleared")
      end
    end
  end

  defp report_outbound_body_streaming_metrics(metrics) do
    total_chunks =
      metrics.outbound_body_chunks_sent_direct + metrics.outbound_body_chunks_sent_flushed

    chunks_buffered = metrics.outbound_body_chunks_buffered
    chunk_errors = metrics.outbound_body_chunk_errors

    if total_chunks > 0 or chunks_buffered > 0 or chunk_errors > 0 do
      IO.puts("\n  HTTP/2 OUTBOUND BODY STREAMING (Request Bodies to Backend)")
      IO.puts("  " <> String.duplicate("-", 40))
      report_outbound_chunk_stats(metrics, total_chunks)
      report_outbound_buffering(metrics)
      if chunk_errors > 0, do: IO.puts("  ❌ Chunk send errors: #{chunk_errors}")
      report_outbound_lifecycle(metrics)
    end

    report_outbound_inline_bodies(metrics)
  end

  defp report_outbound_chunk_stats(metrics, total_chunks) do
    total_bytes =
      metrics.outbound_body_bytes_sent_direct + metrics.outbound_body_bytes_sent_flushed

    chunks_direct = metrics.outbound_body_chunks_sent_direct
    chunks_flushed = metrics.outbound_body_chunks_sent_flushed

    IO.puts("  Chunks sent: #{total_chunks}")
    IO.puts("    Total bytes: #{format_bytes(total_bytes)}")

    if chunks_direct > 0 or chunks_flushed > 0 do
      direct_pct =
        if total_chunks > 0, do: Float.round(chunks_direct / total_chunks * 100, 1), else: 0

      IO.puts("    Direct (no buffering): #{chunks_direct} (#{direct_pct}%)")
      IO.puts("    Flushed from buffer: #{chunks_flushed}")
    end
  end

  defp report_outbound_buffering(metrics) do
    chunks_buffered = metrics.outbound_body_chunks_buffered

    if chunks_buffered > 0 do
      IO.puts("  ⚠️  Flow control buffering detected:")
      IO.puts("    Chunks buffered: #{chunks_buffered}")
      IO.puts("    Bytes buffered: #{format_bytes(metrics.outbound_body_bytes_buffered)}")
      IO.puts("    Max queue depth: #{metrics.outbound_body_max_queue_depth}")
      IO.puts("    Buffer flushes: #{metrics.outbound_body_buffer_flushes}")

      if metrics.outbound_body_buffer_flush_bytes > 0 do
        IO.puts("    Bytes flushed: #{format_bytes(metrics.outbound_body_buffer_flush_bytes)}")
      end
    end
  end

  defp report_outbound_lifecycle(metrics) do
    streams_started = metrics.outbound_body_streams_started

    if streams_started > 0 do
      IO.puts("  Body streaming lifecycle:")
      IO.puts("    Started: #{streams_started}")
      IO.puts("    Completed: #{metrics.outbound_body_streams_completed}")

      if metrics.outbound_body_streams_errored > 0 do
        IO.puts("    ⚠️  Errored: #{metrics.outbound_body_streams_errored}")
      end

      if metrics.outbound_body_streams_timeout > 0 do
        IO.puts("    ❌ Timeouts: #{metrics.outbound_body_streams_timeout}")
      end

      report_duration_stats(metrics.outbound_body_streaming_durations, "    Duration")
    end
  end

  defp report_outbound_inline_bodies(metrics) do
    inline_count = metrics.outbound_body_inline_count

    if inline_count > 0 do
      IO.puts("\n  HTTP/2 OUTBOUND BODY INLINE (Small Request Bodies)")
      IO.puts("  " <> String.duplicate("-", 40))

      IO.puts("  Bodies sent: #{inline_count}")
      IO.puts("    Total bytes: #{format_bytes(metrics.outbound_body_inline_bytes)}")

      avg_size = Float.round(metrics.outbound_body_inline_bytes / inline_count, 0)
      IO.puts("    Avg body size: #{format_bytes(round(avg_size))}")

      inline_errors = metrics.outbound_body_inline_errors

      if inline_errors > 0 do
        error_pct = Float.round(inline_errors / inline_count * 100, 1)
        IO.puts("  ❌ Errors: #{inline_errors} (#{error_pct}%)")
      else
        IO.puts("  ✓ Success rate: 100%")
      end

      report_duration_stats(metrics.outbound_body_inline_durations, "  Send timing")
    end
  end

  defp report_duration_stats(durations, label) when durations != [] do
    sorted = Enum.sort(durations)
    count = length(sorted)
    avg = Enum.sum(durations) / count
    min_d = List.first(sorted)
    max_d = List.last(sorted)
    p95_idx = round(count * 0.95) |> max(0) |> min(count - 1)
    p95 = Enum.at(sorted, p95_idx)

    IO.puts(
      "#{label}: avg=#{format_duration(avg)}, min=#{format_duration(min_d)}, p95=#{format_duration(p95)}, max=#{format_duration(max_d)}"
    )
  end

  defp report_duration_stats([], _label), do: :ok

  defp format_duration(us) when us < 1000, do: "#{round(us)}µs"
  defp format_duration(us) when us < 1_000_000, do: "#{Float.round(us / 1000, 1)}ms"
  defp format_duration(us), do: "#{Float.round(us / 1_000_000, 2)}s"

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"

  defp report_queue_pressure_inline(analysis) when map_size(analysis) == 0 do
    IO.puts("  No queue samples collected")
  end

  defp report_queue_pressure_inline(analysis) do
    IO.puts("  Samples: #{analysis.sample_count} over #{analysis.duration_ms}ms")

    total = analysis.total

    if total.max > 0 or analysis.outbound_http2_streams.max > 0 do
      IO.puts(
        "  Total queue: max=#{total.max}, avg=#{Float.round(total.avg, 1)}, p95=#{total.p95}"
      )

      IO.puts("  Samples with queuing: #{total.non_zero_count}/#{analysis.sample_count}")

      # Show breakdown
      breakdown = []

      breakdown =
        if analysis.db_main.max > 0,
          do: breakdown ++ ["db_main(#{analysis.db_main.max})"],
          else: breakdown

      breakdown =
        if analysis.db_traffic.max > 0,
          do: breakdown ++ ["db_traffic(#{analysis.db_traffic.max})"],
          else: breakdown

      breakdown =
        if analysis.inbound.max > 0,
          do: breakdown ++ ["inbound(#{analysis.inbound.max})"],
          else: breakdown

      breakdown =
        if analysis.outbound_http1.max > 0,
          do: breakdown ++ ["http1(#{analysis.outbound_http1.max})"],
          else: breakdown

      breakdown =
        if analysis.outbound_http2_msg_queue.max > 0,
          do: breakdown ++ ["http2_queue(#{analysis.outbound_http2_msg_queue.max})"],
          else: breakdown

      if breakdown != [] do
        IO.puts("  Breakdown: #{Enum.join(breakdown, ", ")}")
      end

      # HTTP/2 streams (separate line - shows in-flight requests, not queuing)
      if analysis.outbound_http2_streams.max > 0 do
        streams = analysis.outbound_http2_streams
        max_per_pool = analysis.outbound_http2_max_streams

        IO.puts(
          "  HTTP/2 streams: total_max=#{streams.max}, avg=#{Float.round(streams.avg, 1)}, max_per_pool=#{max_per_pool.max}"
        )
      end
    else
      IO.puts("  No queuing detected during sampling period")
    end
  end

  defp print_periodic_stats do
    stats = pool_stats()

    db_main = stats.database[:main]
    db_traffic = stats.database[:traffic]
    inbound = stats.inbound
    outbound = stats.outbound

    timestamp = DateTime.utc_now() |> DateTime.to_time() |> Time.to_string()

    line =
      "[#{timestamp}] " <>
        "DB: main(r:#{db_main.ready},q:#{db_main.queue}) " <>
        "traffic(r:#{db_traffic.ready},q:#{db_traffic.queue}) | " <>
        "In: conn=#{inbound[:active_connections]} queue=#{inbound[:total_message_queue]} | " <>
        "Out: pools=#{outbound[:pool_count]} queue=#{outbound[:total_message_queue]}"

    IO.puts(line)
  end

  # ------------------------------------------------------------------
  # Queue Sampling Functions
  # ------------------------------------------------------------------

  defp capture_queue_snapshot do
    {http1_queue, http2} = get_outbound_queues_by_protocol()

    %{
      db_main: get_db_queue(:main),
      db_traffic: get_db_queue(:traffic),
      inbound: get_inbound_queue(),
      outbound_http1: http1_queue,
      outbound_http2_msg_queue: http2.msg_queue,
      outbound_http2_streams: http2.active_streams,
      outbound_http2_max_streams: http2.max_streams_per_pool
    }
  end

  defp get_db_queue(repo_name) do
    repo =
      case repo_name do
        :main -> ReactiveProxy.Repo
        :traffic -> ReactiveProxy.TrafficRepo
      end

    try do
      [{_, pool_pid, _, _}] = Supervisor.which_children(repo)
      metrics = DBConnection.get_connection_metrics(pool_pid)

      Enum.reduce(metrics, 0, fn m, acc ->
        acc + Map.get(m, :checkout_queue_length, 0)
      end)
    rescue
      _ -> 0
    end
  end

  defp get_inbound_queue do
    workers = AcceptWorkerSupervisor.worker_info()

    workers
    |> Enum.filter(&(&1.status == :running))
    |> Enum.map(& &1.message_queue_len)
    |> Enum.sum()
  catch
    # Handle exit from GenServer.call when AcceptWorkerSupervisor isn't started yet
    :exit, _ -> 0
  end

  defp get_outbound_queues_by_protocol do
    pool_stats = PoolStats.get_stats()

    {http1_pools, http2_pools} = Enum.split_with(pool_stats.pools, &(&1.protocol == :http1))

    # HTTP/1.1: just message queue (NimblePool)
    http1_queue =
      http1_pools
      |> Enum.map(fn pool ->
        case pool_pid(pool.pool_name) do
          nil -> 0
          pid -> elem(Process.info(pid, :message_queue_len), 1)
        end
      end)
      |> Enum.sum()

    # HTTP/2: message queue + active streams (gen_statem)
    http2_details =
      http2_pools
      |> Enum.map(fn pool ->
        case pool_pid(pool.pool_name) do
          nil ->
            %{msg_queue: 0, active_streams: 0}

          pid ->
            msg_queue = elem(Process.info(pid, :message_queue_len), 1)

            active_streams =
              try do
                {_state_name, state_data} = :sys.get_state(pid, 100)
                map_size(state_data.requests)
              catch
                # Handle both exits (like timeout) and exceptions
                :exit, _ -> 0
                _, _ -> 0
              end

            %{msg_queue: msg_queue, active_streams: active_streams}
        end
      end)

    http2 = %{
      msg_queue: Enum.sum(Enum.map(http2_details, & &1.msg_queue)),
      active_streams: Enum.sum(Enum.map(http2_details, & &1.active_streams)),
      max_streams_per_pool: Enum.max(Enum.map(http2_details, & &1.active_streams), fn -> 0 end)
    }

    {http1_queue, http2}
  rescue
    _ -> {0, %{msg_queue: 0, active_streams: 0, max_streams_per_pool: 0}}
  end

  defp analyze_queue_samples([]), do: %{}

  defp analyze_queue_samples(samples) do
    db_main_queues = Enum.map(samples, fn {_, s} -> s.db_main end)
    db_traffic_queues = Enum.map(samples, fn {_, s} -> s.db_traffic end)
    inbound_queues = Enum.map(samples, fn {_, s} -> s.inbound end)

    # HTTP/1.1 outbound
    http1_queues = Enum.map(samples, fn {_, s} -> s.outbound_http1 end)

    # HTTP/2 outbound: message queue (callers waiting)
    http2_msg_queues = Enum.map(samples, fn {_, s} -> s.outbound_http2_msg_queue end)

    # HTTP/2 outbound: active streams (in-flight requests)
    http2_streams = Enum.map(samples, fn {_, s} -> s.outbound_http2_streams end)

    # HTTP/2 max streams per pool
    http2_max_streams = Enum.map(samples, fn {_, s} -> s.outbound_http2_max_streams end)

    # Total pressure: queues + active streams
    total_queues =
      Enum.map(samples, fn {_, s} ->
        s.db_main + s.db_traffic + s.inbound + s.outbound_http1 + s.outbound_http2_msg_queue
      end)

    %{
      sample_count: length(samples),
      duration_ms: calculate_sample_duration(samples),
      db_main: compute_queue_stats(db_main_queues),
      db_traffic: compute_queue_stats(db_traffic_queues),
      inbound: compute_queue_stats(inbound_queues),
      outbound_http1: compute_queue_stats(http1_queues),
      outbound_http2_msg_queue: compute_queue_stats(http2_msg_queues),
      outbound_http2_streams: compute_queue_stats(http2_streams),
      outbound_http2_max_streams: compute_queue_stats(http2_max_streams),
      total: compute_queue_stats(total_queues)
    }
  end

  defp calculate_sample_duration([_single]), do: 0

  defp calculate_sample_duration(samples) do
    timestamps = Enum.map(samples, fn {ts, _} -> ts end)
    Enum.max(timestamps) - Enum.min(timestamps)
  end

  defp compute_queue_stats([]), do: %{min: 0, max: 0, avg: 0.0, p95: 0, sum: 0}

  defp compute_queue_stats(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    sum = Enum.sum(sorted)

    %{
      min: List.first(sorted),
      max: List.last(sorted),
      avg: sum / count,
      p95: Enum.at(sorted, round(count * 0.95) - 1) || List.last(sorted),
      sum: sum,
      # Count of samples where queue > 0
      non_zero_count: Enum.count(values, &(&1 > 0))
    }
  end

  defp print_queue_pressure_report(samples, analysis) do
    IO.puts("\n" <> String.duplicate("=", 70))
    IO.puts("  QUEUE PRESSURE ANALYSIS")
    IO.puts(String.duplicate("=", 70))

    IO.puts("\n  Sampling: #{analysis.sample_count} samples over #{analysis.duration_ms}ms")
    IO.puts("  " <> String.duplicate("-", 40))

    # Print per-pool stats
    print_pool_queue_stats("Database (main)", analysis.db_main)
    print_pool_queue_stats("Database (traffic)", analysis.db_traffic)
    print_pool_queue_stats("Inbound (client connections)", analysis.inbound)
    print_pool_queue_stats("Outbound pools", analysis.outbound)

    IO.puts("\n  TOTAL QUEUE PRESSURE")
    IO.puts("  " <> String.duplicate("-", 40))
    print_pool_queue_stats("Combined", analysis.total)

    # Print queue timeline summary (show when queuing occurred)
    print_queue_timeline_summary(samples)

    IO.puts(String.duplicate("=", 70) <> "\n")
  end

  defp print_pool_queue_stats(name, stats) do
    if stats.max > 0 do
      IO.puts("  #{name}:")

      IO.puts(
        "    min=#{stats.min}, max=#{stats.max}, avg=#{Float.round(stats.avg, 1)}, p95=#{stats.p95}"
      )

      IO.puts("    samples with queue > 0: #{stats.non_zero_count}")
    else
      IO.puts("  #{name}: No queuing detected")
    end
  end

  defp print_queue_timeline_summary([]), do: :ok
  defp print_queue_timeline_summary([_]), do: :ok

  defp print_queue_timeline_summary(samples) do
    # Find periods of high queuing (total > 5)
    high_queue_periods =
      samples
      |> Enum.filter(fn {_, s} ->
        s.db_main + s.db_traffic + s.inbound + s.outbound > 5
      end)

    if high_queue_periods != [] do
      IO.puts("\n  HIGH QUEUE PERIODS (total > 5)")
      IO.puts("  " <> String.duplicate("-", 40))

      # Get the earliest timestamp as reference
      first_ts = samples |> Enum.map(fn {ts, _} -> ts end) |> Enum.min()

      high_queue_periods
      |> Enum.sort_by(fn {ts, _} -> ts end)
      |> Enum.take(10)
      |> Enum.each(fn {ts, s} ->
        relative_ms = ts - first_ts
        total = s.db_main + s.db_traffic + s.inbound + s.outbound

        IO.puts(
          "    +#{relative_ms}ms: total=#{total} " <>
            "(db:#{s.db_main + s.db_traffic}, in:#{s.inbound}, out:#{s.outbound})"
        )
      end)

      if length(high_queue_periods) > 10 do
        IO.puts("    ... and #{length(high_queue_periods) - 10} more periods")
      end
    end
  end

  # ------------------------------------------------------------------
  # Database Query Functions
  # ------------------------------------------------------------------

  alias ReactiveProxy.Telemetry.PerformanceMetricSnapshot

  defp load_db_snapshots(tenant_id, from_time, to_time) do
    opts = [actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id]

    case PerformanceMetricSnapshot.for_tenant_in_range(
           %{tenant_id: tenant_id, from_time: from_time, to_time: to_time},
           opts
         ) do
      {:ok, snapshots} ->
        snapshots

      {:error, error} ->
        Logger.error("Failed to load performance metric snapshots: #{inspect(error)}")
        []
    end
  end

  defp load_all_db_snapshots(from_time, to_time) do
    import Ash.Query

    alias ReactiveProxy.Partition.UUIDv7
    from_id = UUIDv7.from_datetime(from_time)

    query =
      PerformanceMetricSnapshot
      |> filter(id >= ^from_id)

    query =
      if to_time do
        to_id = UUIDv7.upper_bound(to_time)
        filter(query, id <= ^to_id)
      else
        query
      end

    query = sort(query, id: :asc)

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, snapshots} ->
        snapshots

      {:error, error} ->
        Logger.error("Failed to load global performance metric snapshots: #{inspect(error)}")
        []
    end
  end

  defp filter_metrics_for_tenant(metrics, tenant_id) do
    # Filter list fields to only include samples for this tenant
    %{
      total_request: filter_samples(metrics.total_request, tenant_id),
      # Inbound-protocol split of total_request — drives the HTTP/1.1 &
      # HTTP/2 request-count tiles and the per-protocol response-time
      # stats. Must be carried through or the live aggregate sees them
      # empty (counts stuck at 0 while Total Requests was non-zero).
      total_request_h1: filter_samples(Map.get(metrics, :total_request_h1, []), tenant_id),
      total_request_h2: filter_samples(Map.get(metrics, :total_request_h2, []), tenant_id),
      request_http1: filter_samples(metrics.request_http1, tenant_id),
      request_http2: filter_samples(metrics.request_http2, tenant_id),
      checkout_http1: filter_samples(metrics.checkout_http1, tenant_id),
      h2_acquire: filter_samples(Map.get(metrics, :h2_acquire, []), tenant_id),
      connect_http1: filter_samples(metrics.connect_http1, tenant_id),
      connect_http2: filter_samples(metrics.connect_http2, tenant_id),
      client_handshake: filter_samples(metrics.client_handshake, tenant_id),
      authentication: filter_samples(metrics.authentication, tenant_id),
      routing_rules: filter_samples(metrics.routing_rules, tenant_id),
      request_prep: filter_samples(metrics.request_prep, tenant_id),
      connect_setup: filter_samples(metrics.connect_setup, tenant_id),
      broadcast_total: filter_samples(metrics.broadcast_total, tenant_id),
      resp_proc_total: filter_samples(metrics.resp_proc_total, tenant_id),
      response_send: filter_samples(metrics.response_send, tenant_id),
      test_matching: filter_samples(metrics.test_matching, tenant_id),
      # Per-request overhead samples
      proxy_overhead: filter_samples(Map.get(metrics, :proxy_overhead, []), tenant_id),
      proxy_overhead_h1: filter_samples(Map.get(metrics, :proxy_overhead_h1, []), tenant_id),
      proxy_overhead_h2: filter_samples(Map.get(metrics, :proxy_overhead_h2, []), tenant_id),
      # HTTP/2 hot path metrics
      hpax_decode: filter_samples(Map.get(metrics, :hpax_decode, []), tenant_id),
      hpax_direct_headers: filter_samples(Map.get(metrics, :hpax_direct_headers, []), tenant_id),
      upstream_call: filter_samples(Map.get(metrics, :upstream_call, []), tenant_id),
      h2_request_build: filter_samples(Map.get(metrics, :h2_request_build, []), tenant_id),
      h2_writer_completion:
        filter_samples(Map.get(metrics, :h2_writer_completion, []), tenant_id),
      h2_task_schedule_delay:
        filter_samples(Map.get(metrics, :h2_task_schedule_delay, []), tenant_id),
      h2_message_queue_delay:
        filter_samples(Map.get(metrics, :h2_message_queue_delay, []), tenant_id),
      # Keep global counters as-is
      idle_timeout_count: metrics.idle_timeout_count,
      connection_closed_count: metrics.connection_closed_count,
      http2_connections_created: metrics.http2_connections_created,
      http2_connections_exhausted: metrics.http2_connections_exhausted,
      http2_stream_contention_count: metrics.http2_stream_contention_count,
      http2_queue_wait_count: metrics.http2_queue_wait_count,
      http2_queue_wait_timeout: metrics.http2_queue_wait_timeout,
      http2_fallback_reasons: metrics.http2_fallback_reasons,
      inbound_http2_streams_queued: Map.get(metrics, :inbound_http2_streams_queued, 0),
      inbound_http2_streams_dequeued: Map.get(metrics, :inbound_http2_streams_dequeued, 0),
      inbound_http2_streams_refused: metrics.inbound_http2_streams_refused,
      stream_budget_exhausted: Map.get(metrics, :stream_budget_exhausted, 0),
      stream_budget_decreases: Map.get(metrics, :stream_budget_decreases, 0),
      stream_budget_increases: Map.get(metrics, :stream_budget_increases, 0),
      stream_budget_reclaimed: Map.get(metrics, :stream_budget_reclaimed, 0),
      inbound_http2_rst_stream_flow_timeout:
        Map.get(metrics, :inbound_http2_rst_stream_flow_timeout, 0),
      http2_goaway_count: Map.get(metrics, :http2_goaway_count, 0),
      # DB queue times are global
      db_main_queue_time: metrics.db_main_queue_time,
      db_traffic_queue_time: metrics.db_traffic_queue_time
    }
  end

  defp filter_samples(samples, tenant_id) when is_list(samples) do
    Enum.filter(samples, fn
      {tid, _value} -> tid == tenant_id
      _value -> false
    end)
  end

  defp aggregate_metrics(db_snapshots, nil) do
    aggregate_db_snapshots(db_snapshots)
  end

  defp aggregate_metrics(db_snapshots, current_metrics) do
    db_aggregated = aggregate_db_snapshots(db_snapshots)
    current_aggregated = aggregate_current_metrics(current_metrics)

    # Merge the two
    merge_aggregated_metrics(db_aggregated, current_aggregated)
  end

  defp aggregate_global_metrics(db_snapshots, nil) do
    aggregate_db_snapshots(db_snapshots)
  end

  defp aggregate_global_metrics(db_snapshots, current_metrics) do
    db_aggregated = aggregate_db_snapshots(db_snapshots)
    current_aggregated = aggregate_current_metrics_global(current_metrics)

    merge_aggregated_metrics(db_aggregated, current_aggregated)
  end

  defp aggregate_db_snapshots([]) do
    empty_aggregated_metrics()
  end

  defp aggregate_db_snapshots(snapshots) do
    # Aggregate all snapshots
    %{
      total_requests: Enum.sum(Enum.map(snapshots, & &1.total_requests)),
      http1_requests: Enum.sum(Enum.map(snapshots, & &1.http1_requests)),
      http2_requests: Enum.sum(Enum.map(snapshots, & &1.http2_requests)),
      # Weighted average for latency
      latency_avg: weighted_avg(snapshots, :latency_avg, :latency_samples),
      latency_p95: max_value(snapshots, :latency_p95),
      latency_max: max_value(snapshots, :latency_max),
      latency_samples: Enum.sum(Enum.map(snapshots, & &1.latency_samples)),
      # Checkout latency
      checkout_latency_avg:
        weighted_avg(snapshots, :checkout_latency_avg, :checkout_latency_samples),
      checkout_latency_p95: max_value(snapshots, :checkout_latency_p95),
      checkout_latency_max: max_value(snapshots, :checkout_latency_max),
      checkout_latency_samples: Enum.sum(Enum.map(snapshots, & &1.checkout_latency_samples)),
      # HTTP/2 holder acquire latency
      h2_acquire_latency_avg:
        weighted_avg(snapshots, :h2_acquire_latency_avg, :h2_acquire_latency_samples),
      h2_acquire_latency_p95: max_value(snapshots, :h2_acquire_latency_p95),
      h2_acquire_latency_max: max_value(snapshots, :h2_acquire_latency_max),
      h2_acquire_latency_samples: Enum.sum(Enum.map(snapshots, & &1.h2_acquire_latency_samples)),
      # SSL handshake
      ssl_handshake_avg: weighted_avg(snapshots, :ssl_handshake_avg, :ssl_handshake_samples),
      ssl_handshake_p95: max_value(snapshots, :ssl_handshake_p95),
      ssl_handshake_max: max_value(snapshots, :ssl_handshake_max),
      ssl_handshake_samples: Enum.sum(Enum.map(snapshots, & &1.ssl_handshake_samples)),
      # Counters
      idle_timeouts: Enum.sum(Enum.map(snapshots, & &1.idle_timeouts)),
      connections_closed: Enum.sum(Enum.map(snapshots, & &1.connections_closed)),
      http2_connections_created: Enum.sum(Enum.map(snapshots, & &1.http2_connections_created)),
      http2_connections_exhausted:
        Enum.sum(Enum.map(snapshots, & &1.http2_connections_exhausted)),
      http2_stream_contention: Enum.sum(Enum.map(snapshots, & &1.http2_stream_contention)),
      http2_queue_waits: Enum.sum(Enum.map(snapshots, & &1.http2_queue_waits)),
      http2_queue_timeouts: Enum.sum(Enum.map(snapshots, & &1.http2_queue_timeouts)),
      http2_fallbacks: Enum.sum(Enum.map(snapshots, & &1.http2_fallbacks)),
      http2_streams_refused: Enum.sum(Enum.map(snapshots, & &1.http2_streams_refused)),
      http2_goaway: Enum.sum(Enum.map(snapshots, & &1.http2_goaway)),
      # HTTP/2 pool mailbox metrics (real-time only, not in DB)
      http2_mailbox_depth_avg: 0.0,
      http2_mailbox_depth_p95: 0,
      http2_mailbox_depth_max: 0,
      http2_mailbox_full_count: 0,
      http2_pool_fallback_found: 0,
      http2_pool_fallback_all_full: 0,
      http2_pool_cleanups: 0,
      http2_pool_sparse_indices: 0,
      # DB queue time
      db_queue_time_avg: weighted_avg(snapshots, :db_queue_time_avg, :db_queue_time_samples),
      db_queue_time_p95: max_value(snapshots, :db_queue_time_p95),
      db_queue_time_max: max_value(snapshots, :db_queue_time_max),
      db_queue_time_samples: Enum.sum(Enum.map(snapshots, & &1.db_queue_time_samples)),
      # Overhead metrics
      overhead_auth_avg: simple_avg(snapshots, :overhead_auth_avg),
      overhead_auth_p95: max_value(snapshots, :overhead_auth_p95),
      overhead_routing_avg: simple_avg(snapshots, :overhead_routing_avg),
      overhead_routing_p95: max_value(snapshots, :overhead_routing_p95),
      overhead_request_prep_avg: simple_avg(snapshots, :overhead_request_prep_avg),
      overhead_request_prep_p95: max_value(snapshots, :overhead_request_prep_p95),
      overhead_connect_setup_avg: simple_avg(snapshots, :overhead_connect_setup_avg),
      overhead_connect_setup_p95: max_value(snapshots, :overhead_connect_setup_p95),
      overhead_broadcast_avg: simple_avg(snapshots, :overhead_broadcast_avg),
      overhead_broadcast_p95: max_value(snapshots, :overhead_broadcast_p95),
      overhead_resp_proc_avg: simple_avg(snapshots, :overhead_resp_proc_avg),
      overhead_resp_proc_p95: max_value(snapshots, :overhead_resp_proc_p95),
      overhead_response_send_avg: simple_avg(snapshots, :overhead_response_send_avg),
      overhead_response_send_p95: max_value(snapshots, :overhead_response_send_p95),
      overhead_test_matching_avg: simple_avg(snapshots, :overhead_test_matching_avg),
      overhead_test_matching_p95: max_value(snapshots, :overhead_test_matching_p95),
      total_overhead_avg: simple_avg(snapshots, :total_overhead_avg),
      total_overhead_p95: max_value(snapshots, :total_overhead_p95),
      total_overhead_max: max_value(snapshots, :total_overhead_max),
      # Per-protocol overhead
      h1_overhead_avg: simple_avg(snapshots, :h1_overhead_avg),
      h1_overhead_p95: max_value(snapshots, :h1_overhead_p95),
      h1_overhead_max: max_value(snapshots, :h1_overhead_max),
      h2_overhead_avg: simple_avg(snapshots, :h2_overhead_avg),
      h2_overhead_p95: max_value(snapshots, :h2_overhead_p95),
      h2_overhead_max: max_value(snapshots, :h2_overhead_max),
      h1_response_time_avg: simple_avg(snapshots, :h1_response_time_avg),
      h1_response_time_p95: max_value(snapshots, :h1_response_time_p95),
      h2_response_time_avg: simple_avg(snapshots, :h2_response_time_avg),
      h2_response_time_p95: max_value(snapshots, :h2_response_time_p95),
      # HTTP/2 hot path metrics
      h2_hpax_decode_avg: simple_avg(snapshots, :h2_hpax_decode_avg),
      h2_hpax_decode_p95: max_value(snapshots, :h2_hpax_decode_p95),
      h2_upstream_call_avg: simple_avg(snapshots, :h2_upstream_call_avg),
      h2_upstream_call_p95: max_value(snapshots, :h2_upstream_call_p95),
      h2_hpax_encode_avg: simple_avg(snapshots, :h2_hpax_encode_avg),
      h2_hpax_encode_p95: max_value(snapshots, :h2_hpax_encode_p95),
      h2_task_schedule_avg: simple_avg(snapshots, :h2_task_schedule_avg),
      h2_task_schedule_p95: max_value(snapshots, :h2_task_schedule_p95),
      h2_writer_completion_avg: simple_avg(snapshots, :h2_writer_completion_avg),
      h2_writer_completion_p95: max_value(snapshots, :h2_writer_completion_p95),
      # Time range info
      from_time: List.first(snapshots).snapshot_at,
      to_time: List.last(snapshots).snapshot_at,
      snapshot_count: length(snapshots)
    }
  end

  defp aggregate_current_metrics(metrics) do
    # Extract values from tenant-filtered metrics
    total_request = extract_values(metrics.total_request)
    checkout_http1 = extract_values(metrics.checkout_http1)
    h2_acquire = extract_values(Map.get(metrics, :h2_acquire, []))
    client_handshake = extract_values(metrics.client_handshake)

    latency_stats = calculate_stats(total_request)
    checkout_stats = calculate_stats(checkout_http1)
    h2_acquire_stats = calculate_stats(h2_acquire)
    ssl_stats = calculate_stats(client_handshake)

    # Overhead
    auth_stats = calculate_stats(extract_values(metrics.authentication))
    routing_stats = calculate_stats(extract_values(metrics.routing_rules))
    request_prep_stats = calculate_stats(extract_values(metrics.request_prep))
    connect_setup_stats = calculate_stats(extract_values(metrics.connect_setup))
    broadcast_stats = calculate_stats(extract_values(metrics.broadcast_total))
    resp_proc_stats = calculate_stats(extract_values(metrics.resp_proc_total))
    response_send_stats = calculate_stats(extract_values(metrics.response_send))
    test_matching_stats = calculate_stats(extract_values(metrics.test_matching))

    # Per-request overhead (direct samples, not derived)
    proxy_overhead_samples = extract_values(Map.get(metrics, :proxy_overhead, []))
    proxy_overhead_h1_samples = extract_values(Map.get(metrics, :proxy_overhead_h1, []))
    proxy_overhead_h2_samples = extract_values(Map.get(metrics, :proxy_overhead_h2, []))
    total_overhead_stats = calculate_stats(proxy_overhead_samples)
    h1_overhead_stats = calculate_stats(proxy_overhead_h1_samples)
    h2_overhead_stats = calculate_stats(proxy_overhead_h2_samples)

    # Per-protocol latency
    total_request_h1 = extract_values(Map.get(metrics, :total_request_h1, []))
    total_request_h2 = extract_values(Map.get(metrics, :total_request_h2, []))
    h1_response_time_stats = calculate_stats(total_request_h1)
    h2_response_time_stats = calculate_stats(total_request_h2)

    db_queue = metrics.db_main_queue_time ++ metrics.db_traffic_queue_time
    db_queue_stats = calculate_stats(db_queue)

    # HTTP/2 hot path metrics
    hpax_decode_stats = calculate_stats(extract_values(Map.get(metrics, :hpax_decode, [])))
    upstream_call_stats = calculate_stats(extract_values(Map.get(metrics, :upstream_call, [])))

    hpax_encode_stats =
      calculate_stats(extract_values(Map.get(metrics, :hpax_direct_headers, [])))

    h2_task_schedule_stats =
      calculate_stats(extract_values(Map.get(metrics, :h2_task_schedule_delay, [])))

    h2_writer_completion_stats =
      calculate_stats(extract_values(Map.get(metrics, :h2_writer_completion, [])))

    %{
      total_requests: length(total_request),
      # Protocol split of total requests, by INBOUND protocol (the
      # `total_request` event's `:protocol` tag). `request_http1/2` come
      # from the legacy outbound `[:pool, :request]` event, which the
      # streaming path (now the default) doesn't emit — using them left
      # these tiles at 0 while Total Requests was non-zero. Sourcing from
      # `total_request_h1/h2` also keeps Total == H1 + H2.
      http1_requests: length(total_request_h1),
      http2_requests: length(total_request_h2),
      latency_avg: latency_stats.avg,
      latency_p95: latency_stats.p95,
      latency_max: latency_stats.max,
      latency_samples: latency_stats.count,
      checkout_latency_avg: checkout_stats.avg,
      checkout_latency_p95: checkout_stats.p95,
      checkout_latency_max: checkout_stats.max,
      checkout_latency_samples: checkout_stats.count,
      h2_acquire_latency_avg: h2_acquire_stats.avg,
      h2_acquire_latency_p95: h2_acquire_stats.p95,
      h2_acquire_latency_max: h2_acquire_stats.max,
      h2_acquire_latency_samples: h2_acquire_stats.count,
      ssl_handshake_avg: ssl_stats.avg,
      ssl_handshake_p95: ssl_stats.p95,
      ssl_handshake_max: ssl_stats.max,
      ssl_handshake_samples: ssl_stats.count,
      idle_timeouts: metrics.idle_timeout_count,
      connections_closed: metrics.connection_closed_count,
      http2_connections_created: metrics.http2_connections_created,
      http2_connections_exhausted: metrics.http2_connections_exhausted,
      http2_stream_contention: metrics.http2_stream_contention_count,
      http2_queue_waits: metrics.http2_queue_wait_count,
      http2_queue_timeouts: metrics.http2_queue_wait_timeout,
      http2_fallbacks: Enum.sum(Map.values(metrics.http2_fallback_reasons || %{})),
      inbound_http2_streams_queued: Map.get(metrics, :inbound_http2_streams_queued, 0),
      inbound_http2_streams_dequeued: Map.get(metrics, :inbound_http2_streams_dequeued, 0),
      http2_streams_refused: metrics.inbound_http2_streams_refused,
      stream_budget_exhausted: Map.get(metrics, :stream_budget_exhausted, 0),
      stream_budget_decreases: Map.get(metrics, :stream_budget_decreases, 0),
      stream_budget_increases: Map.get(metrics, :stream_budget_increases, 0),
      stream_budget_reclaimed: Map.get(metrics, :stream_budget_reclaimed, 0),
      http2_rst_stream_flow_timeout: Map.get(metrics, :inbound_http2_rst_stream_flow_timeout, 0),
      http2_goaway: Map.get(metrics, :http2_goaway_count, 0),
      # HTTP/2 pool mailbox metrics
      http2_mailbox_depth_avg:
        calculate_mailbox_avg(Map.get(metrics, :http2_pool_mailbox_depths, [])),
      http2_mailbox_depth_p95:
        calculate_mailbox_p95(Map.get(metrics, :http2_pool_mailbox_depths, [])),
      http2_mailbox_depth_max:
        calculate_mailbox_max(Map.get(metrics, :http2_pool_mailbox_depths, [])),
      http2_mailbox_full_count: Map.get(metrics, :http2_mailbox_full_count, 0),
      http2_pool_fallback_found: Map.get(metrics, :http2_pool_fallback_found, 0),
      http2_pool_fallback_all_full: Map.get(metrics, :http2_pool_fallback_all_full, 0),
      http2_pool_cleanups: Map.get(metrics, :http2_pool_cleanups, 0),
      http2_pool_sparse_indices: Map.get(metrics, :http2_pool_sparse_indices, 0),
      db_queue_time_avg: db_queue_stats.avg,
      db_queue_time_p95: db_queue_stats.p95,
      db_queue_time_max: db_queue_stats.max,
      db_queue_time_samples: db_queue_stats.count,
      overhead_auth_avg: auth_stats.avg,
      overhead_auth_p95: auth_stats.p95,
      overhead_routing_avg: routing_stats.avg,
      overhead_routing_p95: routing_stats.p95,
      overhead_request_prep_avg: request_prep_stats.avg,
      overhead_request_prep_p95: request_prep_stats.p95,
      overhead_connect_setup_avg: connect_setup_stats.avg,
      overhead_connect_setup_p95: connect_setup_stats.p95,
      overhead_broadcast_avg: broadcast_stats.avg,
      overhead_broadcast_p95: broadcast_stats.p95,
      overhead_resp_proc_avg: resp_proc_stats.avg,
      overhead_resp_proc_p95: resp_proc_stats.p95,
      overhead_response_send_avg: response_send_stats.avg,
      overhead_response_send_p95: response_send_stats.p95,
      overhead_test_matching_avg: test_matching_stats.avg,
      overhead_test_matching_p95: test_matching_stats.p95,
      total_overhead_avg: total_overhead_stats.avg,
      total_overhead_p95: total_overhead_stats.p95,
      total_overhead_max: total_overhead_stats.max,
      # Per-protocol overhead
      h1_overhead_avg: h1_overhead_stats.avg,
      h1_overhead_p95: h1_overhead_stats.p95,
      h1_overhead_max: h1_overhead_stats.max,
      h2_overhead_avg: h2_overhead_stats.avg,
      h2_overhead_p95: h2_overhead_stats.p95,
      h2_overhead_max: h2_overhead_stats.max,
      h1_response_time_avg: h1_response_time_stats.avg,
      h1_response_time_p95: h1_response_time_stats.p95,
      h2_response_time_avg: h2_response_time_stats.avg,
      h2_response_time_p95: h2_response_time_stats.p95,
      # HTTP/2 hot path metrics
      h2_hpax_decode_avg: hpax_decode_stats.avg,
      h2_hpax_decode_p95: hpax_decode_stats.p95,
      h2_upstream_call_avg: upstream_call_stats.avg,
      h2_upstream_call_p95: upstream_call_stats.p95,
      h2_hpax_encode_avg: hpax_encode_stats.avg,
      h2_hpax_encode_p95: hpax_encode_stats.p95,
      h2_task_schedule_avg: h2_task_schedule_stats.avg,
      h2_task_schedule_p95: h2_task_schedule_stats.p95,
      h2_writer_completion_avg: h2_writer_completion_stats.avg,
      h2_writer_completion_p95: h2_writer_completion_stats.p95,
      from_time: nil,
      to_time: nil,
      snapshot_count: 0
    }
  end

  defp aggregate_current_metrics_global(metrics) do
    # Use all samples (global view)
    aggregate_current_metrics(%{
      total_request: metrics.total_request,
      total_request_h1: metrics.total_request_h1,
      total_request_h2: metrics.total_request_h2,
      request_http1: metrics.request_http1,
      request_http2: metrics.request_http2,
      checkout_http1: metrics.checkout_http1,
      h2_acquire: Map.get(metrics, :h2_acquire, []),
      client_handshake: metrics.client_handshake,
      authentication: metrics.authentication,
      routing_rules: metrics.routing_rules,
      request_prep: metrics.request_prep,
      connect_setup: metrics.connect_setup,
      broadcast_total: metrics.broadcast_total,
      resp_proc_total: metrics.resp_proc_total,
      response_send: metrics.response_send,
      test_matching: metrics.test_matching,
      idle_timeout_count: metrics.idle_timeout_count,
      connection_closed_count: metrics.connection_closed_count,
      http2_connections_created: metrics.http2_connections_created,
      http2_connections_exhausted: metrics.http2_connections_exhausted,
      http2_stream_contention_count: metrics.http2_stream_contention_count,
      http2_queue_wait_count: metrics.http2_queue_wait_count,
      http2_queue_wait_timeout: metrics.http2_queue_wait_timeout,
      http2_fallback_reasons: metrics.http2_fallback_reasons,
      inbound_http2_streams_refused: metrics.inbound_http2_streams_refused,
      db_main_queue_time: metrics.db_main_queue_time,
      db_traffic_queue_time: metrics.db_traffic_queue_time,
      # HTTP/2 pool mailbox metrics
      http2_pool_mailbox_depths: metrics.http2_pool_mailbox_depths,
      http2_mailbox_full_count: metrics.http2_mailbox_full_count,
      http2_pool_fallback_found: metrics.http2_pool_fallback_found,
      http2_pool_fallback_all_full: metrics.http2_pool_fallback_all_full,
      http2_pool_cleanups: metrics.http2_pool_cleanups,
      http2_pool_sparse_indices: metrics.http2_pool_sparse_indices,
      # HTTP/2 hot path metrics
      hpax_decode: metrics.hpax_decode,
      upstream_call: metrics.upstream_call,
      hpax_direct_headers: metrics.hpax_direct_headers,
      h2_task_schedule_delay: metrics.h2_task_schedule_delay,
      h2_writer_completion: metrics.h2_writer_completion
    })
  end

  defp merge_aggregated_metrics(db_metrics, current_metrics) do
    total_samples = db_metrics.latency_samples + current_metrics.latency_samples

    if total_samples == 0 do
      empty_aggregated_metrics()
    else
      %{
        total_requests: db_metrics.total_requests + current_metrics.total_requests,
        http1_requests: db_metrics.http1_requests + current_metrics.http1_requests,
        http2_requests: db_metrics.http2_requests + current_metrics.http2_requests,
        # Weighted average for latency
        latency_avg:
          weighted_merge_avg(
            db_metrics.latency_avg,
            db_metrics.latency_samples,
            current_metrics.latency_avg,
            current_metrics.latency_samples
          ),
        latency_p95: max(db_metrics.latency_p95, current_metrics.latency_p95),
        latency_max: max(db_metrics.latency_max, current_metrics.latency_max),
        latency_samples: total_samples,
        # Checkout
        checkout_latency_avg:
          weighted_merge_avg(
            db_metrics.checkout_latency_avg,
            db_metrics.checkout_latency_samples,
            current_metrics.checkout_latency_avg,
            current_metrics.checkout_latency_samples
          ),
        checkout_latency_p95:
          max(db_metrics.checkout_latency_p95, current_metrics.checkout_latency_p95),
        checkout_latency_max:
          max(db_metrics.checkout_latency_max, current_metrics.checkout_latency_max),
        checkout_latency_samples:
          db_metrics.checkout_latency_samples + current_metrics.checkout_latency_samples,
        # HTTP/2 holder acquire
        h2_acquire_latency_avg:
          weighted_merge_avg(
            db_metrics.h2_acquire_latency_avg,
            db_metrics.h2_acquire_latency_samples,
            current_metrics.h2_acquire_latency_avg,
            current_metrics.h2_acquire_latency_samples
          ),
        h2_acquire_latency_p95:
          max(db_metrics.h2_acquire_latency_p95, current_metrics.h2_acquire_latency_p95),
        h2_acquire_latency_max:
          max(db_metrics.h2_acquire_latency_max, current_metrics.h2_acquire_latency_max),
        h2_acquire_latency_samples:
          db_metrics.h2_acquire_latency_samples + current_metrics.h2_acquire_latency_samples,
        # SSL
        ssl_handshake_avg:
          weighted_merge_avg(
            db_metrics.ssl_handshake_avg,
            db_metrics.ssl_handshake_samples,
            current_metrics.ssl_handshake_avg,
            current_metrics.ssl_handshake_samples
          ),
        ssl_handshake_p95: max(db_metrics.ssl_handshake_p95, current_metrics.ssl_handshake_p95),
        ssl_handshake_max: max(db_metrics.ssl_handshake_max, current_metrics.ssl_handshake_max),
        ssl_handshake_samples:
          db_metrics.ssl_handshake_samples + current_metrics.ssl_handshake_samples,
        # Counters
        idle_timeouts: db_metrics.idle_timeouts + current_metrics.idle_timeouts,
        connections_closed: db_metrics.connections_closed + current_metrics.connections_closed,
        http2_connections_created:
          db_metrics.http2_connections_created + current_metrics.http2_connections_created,
        http2_connections_exhausted:
          db_metrics.http2_connections_exhausted + current_metrics.http2_connections_exhausted,
        http2_stream_contention:
          db_metrics.http2_stream_contention + current_metrics.http2_stream_contention,
        http2_queue_waits: db_metrics.http2_queue_waits + current_metrics.http2_queue_waits,
        http2_queue_timeouts:
          db_metrics.http2_queue_timeouts + current_metrics.http2_queue_timeouts,
        http2_fallbacks: db_metrics.http2_fallbacks + current_metrics.http2_fallbacks,
        http2_streams_refused:
          db_metrics.http2_streams_refused + current_metrics.http2_streams_refused,
        http2_goaway: db_metrics.http2_goaway + current_metrics.http2_goaway,
        # HTTP/2 pool mailbox metrics - use current values (real-time only)
        http2_mailbox_depth_avg: current_metrics.http2_mailbox_depth_avg,
        http2_mailbox_depth_p95: current_metrics.http2_mailbox_depth_p95,
        http2_mailbox_depth_max: current_metrics.http2_mailbox_depth_max,
        http2_mailbox_full_count:
          db_metrics.http2_mailbox_full_count + current_metrics.http2_mailbox_full_count,
        http2_pool_fallback_found:
          db_metrics.http2_pool_fallback_found + current_metrics.http2_pool_fallback_found,
        http2_pool_fallback_all_full:
          db_metrics.http2_pool_fallback_all_full + current_metrics.http2_pool_fallback_all_full,
        http2_pool_cleanups:
          Map.get(db_metrics, :http2_pool_cleanups, 0) +
            Map.get(current_metrics, :http2_pool_cleanups, 0),
        http2_pool_sparse_indices:
          Map.get(db_metrics, :http2_pool_sparse_indices, 0) +
            Map.get(current_metrics, :http2_pool_sparse_indices, 0),
        # DB queue time
        db_queue_time_avg:
          weighted_merge_avg(
            db_metrics.db_queue_time_avg,
            db_metrics.db_queue_time_samples,
            current_metrics.db_queue_time_avg,
            current_metrics.db_queue_time_samples
          ),
        db_queue_time_p95: max(db_metrics.db_queue_time_p95, current_metrics.db_queue_time_p95),
        db_queue_time_max: max(db_metrics.db_queue_time_max, current_metrics.db_queue_time_max),
        db_queue_time_samples:
          db_metrics.db_queue_time_samples + current_metrics.db_queue_time_samples,
        # Overhead - simple average merge
        overhead_auth_avg:
          avg_of_two(db_metrics.overhead_auth_avg, current_metrics.overhead_auth_avg),
        overhead_auth_p95: max(db_metrics.overhead_auth_p95, current_metrics.overhead_auth_p95),
        overhead_routing_avg:
          avg_of_two(db_metrics.overhead_routing_avg, current_metrics.overhead_routing_avg),
        overhead_routing_p95:
          max(db_metrics.overhead_routing_p95, current_metrics.overhead_routing_p95),
        overhead_request_prep_avg:
          avg_of_two(
            db_metrics.overhead_request_prep_avg,
            current_metrics.overhead_request_prep_avg
          ),
        overhead_request_prep_p95:
          max(db_metrics.overhead_request_prep_p95, current_metrics.overhead_request_prep_p95),
        overhead_connect_setup_avg:
          avg_of_two(
            db_metrics.overhead_connect_setup_avg,
            current_metrics.overhead_connect_setup_avg
          ),
        overhead_connect_setup_p95:
          max(db_metrics.overhead_connect_setup_p95, current_metrics.overhead_connect_setup_p95),
        overhead_broadcast_avg:
          avg_of_two(db_metrics.overhead_broadcast_avg, current_metrics.overhead_broadcast_avg),
        overhead_broadcast_p95:
          max(db_metrics.overhead_broadcast_p95, current_metrics.overhead_broadcast_p95),
        overhead_resp_proc_avg:
          avg_of_two(db_metrics.overhead_resp_proc_avg, current_metrics.overhead_resp_proc_avg),
        overhead_resp_proc_p95:
          max(db_metrics.overhead_resp_proc_p95, current_metrics.overhead_resp_proc_p95),
        overhead_response_send_avg:
          avg_of_two(
            db_metrics.overhead_response_send_avg,
            current_metrics.overhead_response_send_avg
          ),
        overhead_response_send_p95:
          max(db_metrics.overhead_response_send_p95, current_metrics.overhead_response_send_p95),
        overhead_test_matching_avg:
          avg_of_two(
            db_metrics.overhead_test_matching_avg,
            current_metrics.overhead_test_matching_avg
          ),
        overhead_test_matching_p95:
          max(db_metrics.overhead_test_matching_p95, current_metrics.overhead_test_matching_p95),
        total_overhead_avg:
          avg_of_two(db_metrics.total_overhead_avg, current_metrics.total_overhead_avg),
        total_overhead_p95:
          max(db_metrics.total_overhead_p95, current_metrics.total_overhead_p95),
        total_overhead_max:
          max(db_metrics.total_overhead_max, current_metrics.total_overhead_max),
        # Per-protocol overhead
        h1_overhead_avg:
          avg_of_two(
            Map.get(db_metrics, :h1_overhead_avg, 0.0),
            Map.get(current_metrics, :h1_overhead_avg, 0.0)
          ),
        h1_overhead_p95:
          max(
            Map.get(db_metrics, :h1_overhead_p95, 0.0),
            Map.get(current_metrics, :h1_overhead_p95, 0.0)
          ),
        h1_overhead_max:
          max(
            Map.get(db_metrics, :h1_overhead_max, 0.0),
            Map.get(current_metrics, :h1_overhead_max, 0.0)
          ),
        h2_overhead_avg:
          avg_of_two(
            Map.get(db_metrics, :h2_overhead_avg, 0.0),
            Map.get(current_metrics, :h2_overhead_avg, 0.0)
          ),
        h2_overhead_p95:
          max(
            Map.get(db_metrics, :h2_overhead_p95, 0.0),
            Map.get(current_metrics, :h2_overhead_p95, 0.0)
          ),
        h2_overhead_max:
          max(
            Map.get(db_metrics, :h2_overhead_max, 0.0),
            Map.get(current_metrics, :h2_overhead_max, 0.0)
          ),
        h1_response_time_avg:
          avg_of_two(
            Map.get(db_metrics, :h1_response_time_avg, 0.0),
            Map.get(current_metrics, :h1_response_time_avg, 0.0)
          ),
        h1_response_time_p95:
          max(
            Map.get(db_metrics, :h1_response_time_p95, 0.0),
            Map.get(current_metrics, :h1_response_time_p95, 0.0)
          ),
        h2_response_time_avg:
          avg_of_two(
            Map.get(db_metrics, :h2_response_time_avg, 0.0),
            Map.get(current_metrics, :h2_response_time_avg, 0.0)
          ),
        h2_response_time_p95:
          max(
            Map.get(db_metrics, :h2_response_time_p95, 0.0),
            Map.get(current_metrics, :h2_response_time_p95, 0.0)
          ),
        # HTTP/2 hot path metrics
        h2_hpax_decode_avg:
          avg_of_two(db_metrics.h2_hpax_decode_avg, current_metrics.h2_hpax_decode_avg),
        h2_hpax_decode_p95:
          max(db_metrics.h2_hpax_decode_p95, current_metrics.h2_hpax_decode_p95),
        h2_upstream_call_avg:
          avg_of_two(db_metrics.h2_upstream_call_avg, current_metrics.h2_upstream_call_avg),
        h2_upstream_call_p95:
          max(db_metrics.h2_upstream_call_p95, current_metrics.h2_upstream_call_p95),
        h2_hpax_encode_avg:
          avg_of_two(db_metrics.h2_hpax_encode_avg, current_metrics.h2_hpax_encode_avg),
        h2_hpax_encode_p95:
          max(db_metrics.h2_hpax_encode_p95, current_metrics.h2_hpax_encode_p95),
        h2_task_schedule_avg:
          avg_of_two(db_metrics.h2_task_schedule_avg, current_metrics.h2_task_schedule_avg),
        h2_task_schedule_p95:
          max(db_metrics.h2_task_schedule_p95, current_metrics.h2_task_schedule_p95),
        h2_writer_completion_avg:
          avg_of_two(
            db_metrics.h2_writer_completion_avg,
            current_metrics.h2_writer_completion_avg
          ),
        h2_writer_completion_p95:
          max(db_metrics.h2_writer_completion_p95, current_metrics.h2_writer_completion_p95),
        # Time range
        from_time: db_metrics.from_time,
        to_time: db_metrics.to_time,
        snapshot_count: db_metrics.snapshot_count
      }
    end
  end

  defp empty_aggregated_metrics do
    %{
      total_requests: 0,
      http1_requests: 0,
      http2_requests: 0,
      latency_avg: 0.0,
      latency_p95: 0.0,
      latency_max: 0.0,
      latency_samples: 0,
      checkout_latency_avg: 0.0,
      checkout_latency_p95: 0.0,
      checkout_latency_max: 0.0,
      checkout_latency_samples: 0,
      h2_acquire_latency_avg: 0.0,
      h2_acquire_latency_p95: 0.0,
      h2_acquire_latency_max: 0.0,
      h2_acquire_latency_samples: 0,
      ssl_handshake_avg: 0.0,
      ssl_handshake_p95: 0.0,
      ssl_handshake_max: 0.0,
      ssl_handshake_samples: 0,
      idle_timeouts: 0,
      connections_closed: 0,
      http2_connections_created: 0,
      http2_connections_exhausted: 0,
      http2_stream_contention: 0,
      http2_queue_waits: 0,
      http2_queue_timeouts: 0,
      http2_fallbacks: 0,
      http2_streams_refused: 0,
      http2_goaway: 0,
      # HTTP/2 pool mailbox metrics
      http2_mailbox_depth_avg: 0.0,
      http2_mailbox_depth_p95: 0,
      http2_mailbox_depth_max: 0,
      http2_mailbox_full_count: 0,
      http2_pool_fallback_found: 0,
      http2_pool_fallback_all_full: 0,
      http2_pool_cleanups: 0,
      http2_pool_sparse_indices: 0,
      db_queue_time_avg: 0.0,
      db_queue_time_p95: 0.0,
      db_queue_time_max: 0.0,
      db_queue_time_samples: 0,
      overhead_auth_avg: 0.0,
      overhead_auth_p95: 0.0,
      overhead_routing_avg: 0.0,
      overhead_routing_p95: 0.0,
      overhead_request_prep_avg: 0.0,
      overhead_request_prep_p95: 0.0,
      overhead_connect_setup_avg: 0.0,
      overhead_connect_setup_p95: 0.0,
      overhead_broadcast_avg: 0.0,
      overhead_broadcast_p95: 0.0,
      overhead_resp_proc_avg: 0.0,
      overhead_resp_proc_p95: 0.0,
      overhead_response_send_avg: 0.0,
      overhead_response_send_p95: 0.0,
      overhead_test_matching_avg: 0.0,
      overhead_test_matching_p95: 0.0,
      total_overhead_avg: 0.0,
      total_overhead_p95: 0.0,
      total_overhead_max: 0.0,
      # Per-protocol overhead
      h1_overhead_avg: 0.0,
      h1_overhead_p95: 0.0,
      h1_overhead_max: 0.0,
      h2_overhead_avg: 0.0,
      h2_overhead_p95: 0.0,
      h2_overhead_max: 0.0,
      h1_response_time_avg: 0.0,
      h1_response_time_p95: 0.0,
      h2_response_time_avg: 0.0,
      h2_response_time_p95: 0.0,
      # HTTP/2 hot path metrics
      h2_hpax_decode_avg: 0.0,
      h2_hpax_decode_p95: 0.0,
      h2_upstream_call_avg: 0.0,
      h2_upstream_call_p95: 0.0,
      h2_hpax_encode_avg: 0.0,
      h2_hpax_encode_p95: 0.0,
      h2_task_schedule_avg: 0.0,
      h2_task_schedule_p95: 0.0,
      h2_writer_completion_avg: 0.0,
      h2_writer_completion_p95: 0.0,
      from_time: nil,
      to_time: nil,
      snapshot_count: 0
    }
  end

  defp weighted_avg(snapshots, avg_field, samples_field) do
    total_samples = Enum.sum(Enum.map(snapshots, &Map.get(&1, samples_field, 0)))

    if total_samples == 0 do
      0.0
    else
      weighted_sum =
        Enum.reduce(snapshots, 0.0, fn snapshot, acc ->
          samples = Map.get(snapshot, samples_field, 0)
          avg = Map.get(snapshot, avg_field, 0.0)
          acc + avg * samples
        end)

      weighted_sum / total_samples
    end
  end

  defp simple_avg(snapshots, field) do
    values = Enum.map(snapshots, &Map.get(&1, field, 0.0))
    non_zero = Enum.reject(values, &(&1 == 0.0))

    if non_zero == [] do
      0.0
    else
      Enum.sum(non_zero) / length(non_zero)
    end
  end

  defp max_value(snapshots, field) do
    snapshots
    |> Enum.map(&Map.get(&1, field, 0.0))
    |> Enum.max(fn -> 0.0 end)
  end

  # HTTP/2 mailbox depth calculation helpers
  defp calculate_mailbox_avg([]), do: 0.0

  defp calculate_mailbox_avg(depths) do
    Float.round(Enum.sum(depths) / length(depths), 1)
  end

  defp calculate_mailbox_p95([]), do: 0

  defp calculate_mailbox_p95(depths) do
    sorted = Enum.sort(depths)
    count = length(sorted)
    index = round(count * 0.95) - 1
    Enum.at(sorted, max(0, index)) || 0
  end

  defp calculate_mailbox_max([]), do: 0
  defp calculate_mailbox_max(depths), do: Enum.max(depths)

  defp weighted_merge_avg(avg1, samples1, avg2, samples2) do
    total_samples = samples1 + samples2

    if total_samples == 0 do
      0.0
    else
      (avg1 * samples1 + avg2 * samples2) / total_samples
    end
  end

  defp avg_of_two(val1, val2) do
    cond do
      val1 == 0.0 -> val2
      val2 == 0.0 -> val1
      true -> (val1 + val2) / 2
    end
  end

  # ------------------------------------------------------------------
  # Database Flush Functions
  # ------------------------------------------------------------------

  defp do_flush_to_db(metrics, start_time, active_tenants) do
    # Skip if metrics collection wasn't started (no start_time)
    if is_nil(start_time) do
      {0, [], active_tenants}
    else
      # Calculate interval in seconds
      now = System.monotonic_time(:millisecond)
      interval_seconds = div(now - start_time, 1000)

      # Skip if interval is too short (< 1 second)
      if interval_seconds < 1 do
        {0, [], active_tenants}
      else
        snapshot_at = DateTime.utc_now()

        # Get tenant_ids with actual data
        tenant_ids_with_data = get_unique_tenant_ids(metrics) |> MapSet.new()

        # Update active tenants: add new ones with data
        updated_active_tenants = MapSet.union(active_tenants, tenant_ids_with_data)

        # Save to DB and create broadcast data for tenants WITH data
        {db_count, snapshots_with_data} =
          Enum.reduce(tenant_ids_with_data, {0, []}, fn tenant_id, {acc_count, acc_snapshots} ->
            case create_tenant_snapshot(tenant_id, metrics, snapshot_at, interval_seconds) do
              {:ok, snapshot} ->
                snapshot_data =
                  build_snapshot_data(snapshot, tenant_id, snapshot_at, interval_seconds)

                {acc_count + 1, [snapshot_data | acc_snapshots]}

              {:error, error} ->
                Logger.error(
                  "Failed to create performance metric snapshot for tenant #{tenant_id}: #{inspect(error)}"
                )

                {acc_count, acc_snapshots}
            end
          end)

        # Create zero broadcast data for idle active tenants (NOT saved to DB)
        idle_tenant_ids = MapSet.difference(active_tenants, tenant_ids_with_data)

        zero_snapshots =
          Enum.map(idle_tenant_ids, fn tenant_id ->
            build_zero_snapshot_data(tenant_id, snapshot_at)
          end)

        # Combine all broadcast data
        all_snapshots = snapshots_with_data ++ zero_snapshots

        {db_count, all_snapshots, updated_active_tenants}
      end
    end
  end

  defp build_snapshot_data(snapshot, tenant_id, snapshot_at, interval_seconds) do
    requests_per_second =
      if interval_seconds > 0,
        do: snapshot.total_requests / interval_seconds,
        else: 0.0

    %{
      tenant_id: tenant_id,
      snapshot_at: snapshot_at,
      total_overhead_avg: snapshot.total_overhead_avg,
      total_overhead_p95: snapshot.total_overhead_p95,
      total_overhead_max: snapshot.total_overhead_max,
      h1_overhead_avg: snapshot.h1_overhead_avg,
      h1_overhead_p95: snapshot.h1_overhead_p95,
      h1_overhead_max: snapshot.h1_overhead_max,
      h2_overhead_avg: snapshot.h2_overhead_avg,
      h2_overhead_p95: snapshot.h2_overhead_p95,
      h2_overhead_max: snapshot.h2_overhead_max,
      h1_response_time_avg: snapshot.h1_response_time_avg,
      h1_response_time_p95: snapshot.h1_response_time_p95,
      h2_response_time_avg: snapshot.h2_response_time_avg,
      h2_response_time_p95: snapshot.h2_response_time_p95,
      latency_avg: snapshot.latency_avg,
      latency_p95: snapshot.latency_p95,
      latency_max: snapshot.latency_max,
      requests_per_second: requests_per_second,
      max_requests_per_second: snapshot.max_requests_per_second || 0
    }
  end

  defp build_zero_snapshot_data(tenant_id, snapshot_at) do
    %{
      tenant_id: tenant_id,
      snapshot_at: snapshot_at,
      total_overhead_avg: 0.0,
      total_overhead_p95: 0.0,
      total_overhead_max: 0.0,
      h1_overhead_avg: 0.0,
      h1_overhead_p95: 0.0,
      h1_overhead_max: 0.0,
      h2_overhead_avg: 0.0,
      h2_overhead_p95: 0.0,
      h2_overhead_max: 0.0,
      h1_response_time_avg: 0.0,
      h1_response_time_p95: 0.0,
      h2_response_time_avg: 0.0,
      h2_response_time_p95: 0.0,
      latency_avg: 0.0,
      latency_p95: 0.0,
      latency_max: 0.0,
      requests_per_second: 0.0,
      max_requests_per_second: 0
    }
  end

  defp get_unique_tenant_ids(metrics) do
    # Collect tenant_ids from the main request metrics
    metrics.total_request
    |> Enum.map(fn {tenant_id, _} -> tenant_id end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp broadcast_metrics_snapshot(snapshots) do
    Enum.each(snapshots, fn snapshot_data ->
      tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(snapshot_data.tenant_id)
      stream_type = ReactiveProxy.StreamTypes.metrics_snapshots(tenant_id_str)

      ReactiveProxy.StreamBuffer.add_message(
        stream_type,
        {:metrics_snapshot, snapshot_data},
        %{tenant_id: tenant_id_str}
      )
    end)
  end

  defp broadcast_pool_stats_for_active_tenants(metrics) do
    # Get tenants that have active subscribers for pool_stats streams
    # This ensures we broadcast to tenants viewing the metrics tab, not just those with traffic
    tenant_ids = StreamBuffer.get_tenants_with_active_subscribers(:pool_stats)

    if tenant_ids == [] do
      :ok
    else
      # Get pool stats once (shared across all tenants)
      pool_stats = PoolStats.get_stats()
      http2_stats = PoolStats.get_http2_connection_stats()

      # Broadcast for each tenant with active subscribers
      Enum.each(tenant_ids, fn tenant_id_str ->
        stream_type = ReactiveProxy.StreamTypes.pool_stats(tenant_id_str)

        # Build pool stats for this tenant (tenant_id_str is already a string)
        # Pass metrics so we can calculate perf_metrics without GenServer.call
        tenant_pool_stats =
          build_tenant_pool_stats(tenant_id_str, pool_stats, http2_stats, metrics)

        StreamBuffer.add_message(
          stream_type,
          {:pool_stats_update, tenant_pool_stats},
          %{tenant_id: tenant_id_str}
        )
      end)
    end
  end

  defp build_tenant_pool_stats(tenant_id, pool_stats, http2_stats, metrics) do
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
            pool_pid(pool.pool_name) != nil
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

    # Get tenant pool configuration
    pool_config =
      if tenant_id do
        ReactiveProxy.Settings.get_pool_config(tenant_id)
      else
        SettingsDefaults.pool_defaults()
      end

    # Build summary
    summary = %{
      total_http1_pools: Enum.sum(Enum.map(tenant_pools, & &1.http1_count)),
      total_http2_pools: Enum.sum(Enum.map(tenant_pools, & &1.http2_count)),
      total_hosts: length(tenant_pools)
    }

    # Get performance metrics for this tenant (latency, overhead, etc.)
    # Calculate directly from passed metrics to avoid GenServer self-call
    tenant_metrics = filter_metrics_for_tenant(metrics, tenant_id)

    # Only include perf_metrics if we have actual samples
    # Otherwise return :no_update so the client keeps showing last known values
    perf_metrics =
      if has_meaningful_samples?(tenant_metrics) do
        aggregate_current_metrics(tenant_metrics)
      else
        :no_update
      end

    %{
      tenant_id: tenant_id,
      timestamp: DateTime.utc_now(),
      pools: tenant_pools,
      summary: summary,
      pool_config: pool_config,
      perf_metrics: perf_metrics,
      memory_pressure: build_memory_pressure_stats(),
      stream_budget: build_stream_budget_stats()
    }
  end

  defp build_stream_budget_stats do
    stats = StreamBudget.stats()
    initial = StreamBudget.initial_budget()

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
      # Since-boot cumulative claims the janitor released from dead claimants
      # — nonzero means something is killing handlers that hold budget slots
      # mid-request. Read from StreamBudget (not the metrics map, which
      # resets on every periodic flush).
      reclaimed: StreamBudget.total_reclaimed()
    }
  end

  defp build_memory_pressure_stats do
    {available, total} = MemoryPressure.read_system_memory()
    window_bytes = FlowControlConfig.effective_window_bytes()

    %{
      window_bytes: window_bytes,
      available_bytes: available,
      total_bytes: total
    }
  end

  # Check if we have any meaningful sample data to display
  defp has_meaningful_samples?(metrics) do
    # Check the main timing lists - if any have samples, we have data to show
    [
      metrics.total_request,
      metrics.checkout_http1,
      Map.get(metrics, :h2_acquire),
      metrics.client_handshake,
      metrics.request_http1,
      metrics.request_http2
    ]
    |> Enum.any?(&((&1 || []) != []))
  end

  defp create_tenant_snapshot(tenant_id, metrics, snapshot_at, interval_seconds) do
    # Extract values for this tenant
    total_request = extract_values_for_tenant(metrics.total_request, tenant_id)
    checkout_http1 = extract_values_for_tenant(metrics.checkout_http1, tenant_id)
    h2_acquire = extract_values_for_tenant(Map.get(metrics, :h2_acquire, []), tenant_id)
    client_handshake = extract_values_for_tenant(metrics.client_handshake, tenant_id)

    # Overhead metrics
    authentication = extract_values_for_tenant(metrics.authentication, tenant_id)
    routing_rules = extract_values_for_tenant(metrics.routing_rules, tenant_id)
    request_prep = extract_values_for_tenant(metrics.request_prep, tenant_id)
    connect_setup = extract_values_for_tenant(metrics.connect_setup, tenant_id)
    broadcast_total = extract_values_for_tenant(metrics.broadcast_total, tenant_id)
    resp_proc_total = extract_values_for_tenant(metrics.resp_proc_total, tenant_id)
    response_send = extract_values_for_tenant(metrics.response_send, tenant_id)
    test_matching = extract_values_for_tenant(metrics.test_matching, tenant_id)

    # Calculate latency stats
    latency_stats = calculate_stats(total_request)
    checkout_stats = calculate_stats(checkout_http1)
    h2_acquire_stats = calculate_stats(h2_acquire)
    ssl_stats = calculate_stats(client_handshake)

    # Calculate overhead stats
    auth_stats = calculate_stats(authentication)
    routing_stats = calculate_stats(routing_rules)
    request_prep_stats = calculate_stats(request_prep)
    connect_setup_stats = calculate_stats(connect_setup)
    broadcast_stats = calculate_stats(broadcast_total)
    resp_proc_stats = calculate_stats(resp_proc_total)
    response_send_stats = calculate_stats(response_send)
    test_matching_stats = calculate_stats(test_matching)

    # Per-request overhead (direct samples, not derived)
    proxy_overhead_samples =
      extract_values_for_tenant(Map.get(metrics, :proxy_overhead, []), tenant_id)

    proxy_overhead_h1_samples =
      extract_values_for_tenant(Map.get(metrics, :proxy_overhead_h1, []), tenant_id)

    proxy_overhead_h2_samples =
      extract_values_for_tenant(Map.get(metrics, :proxy_overhead_h2, []), tenant_id)

    total_overhead_stats = calculate_stats(proxy_overhead_samples)
    h1_overhead_stats = calculate_stats(proxy_overhead_h1_samples)
    h2_overhead_stats = calculate_stats(proxy_overhead_h2_samples)

    # Per-protocol latency
    total_request_h1 = extract_values_for_tenant(metrics.total_request_h1, tenant_id)
    total_request_h2 = extract_values_for_tenant(metrics.total_request_h2, tenant_id)
    h1_response_time_stats = calculate_stats(total_request_h1)
    h2_response_time_stats = calculate_stats(total_request_h2)

    # DB queue time (global, not per-tenant)
    db_queue = metrics.db_main_queue_time ++ metrics.db_traffic_queue_time
    db_queue_stats = calculate_stats(db_queue)

    # HTTP/2 hot path metrics
    hpax_decode = extract_values_for_tenant(metrics.hpax_decode, tenant_id)
    upstream_call = extract_values_for_tenant(metrics.upstream_call, tenant_id)
    hpax_encode = extract_values_for_tenant(metrics.hpax_direct_headers, tenant_id)
    h2_task_schedule = extract_values_for_tenant(metrics.h2_task_schedule_delay, tenant_id)
    h2_writer_completion = extract_values_for_tenant(metrics.h2_writer_completion, tenant_id)

    hpax_decode_stats = calculate_stats(hpax_decode)
    upstream_call_stats = calculate_stats(upstream_call)
    hpax_encode_stats = calculate_stats(hpax_encode)
    h2_task_schedule_stats = calculate_stats(h2_task_schedule)
    h2_writer_completion_stats = calculate_stats(h2_writer_completion)

    # Calculate max RPS from per-second buckets for this tenant
    max_rps = calculate_max_rps_for_tenant(metrics.rps_buckets, tenant_id)

    # Build the snapshot params. The `id` (a time-ordered UUIDv7 that the
    # `for_tenant_in_range` id-range filter relies on) comes from the
    # resource's `uuid_v7_primary_key` default.
    params = %{
      tenant_id: tenant_id,
      snapshot_at: snapshot_at,
      interval_seconds: interval_seconds,
      # Request counts. Protocol split is by INBOUND protocol
      # (`total_request_h1/h2`), not the legacy outbound `[:pool, :request]`
      # event (`request_http1/2`) which the streaming path doesn't emit.
      # Keeps total == http1 + http2 and matches the live aggregate.
      total_requests: length(total_request),
      http1_requests: length(total_request_h1),
      http2_requests: length(total_request_h2),
      # Latency
      latency_avg: latency_stats.avg,
      latency_p50: latency_stats.p50,
      latency_p95: latency_stats.p95,
      latency_p99: latency_stats.p99,
      latency_max: latency_stats.max,
      latency_samples: latency_stats.count,
      # Checkout
      checkout_latency_avg: checkout_stats.avg,
      checkout_latency_p95: checkout_stats.p95,
      checkout_latency_max: checkout_stats.max,
      checkout_latency_samples: checkout_stats.count,
      # HTTP/2 holder acquire
      h2_acquire_latency_avg: h2_acquire_stats.avg,
      h2_acquire_latency_p95: h2_acquire_stats.p95,
      h2_acquire_latency_max: h2_acquire_stats.max,
      h2_acquire_latency_samples: h2_acquire_stats.count,
      # SSL
      ssl_handshake_avg: ssl_stats.avg,
      ssl_handshake_p95: ssl_stats.p95,
      ssl_handshake_max: ssl_stats.max,
      ssl_handshake_samples: ssl_stats.count,
      # Connection health (global counters)
      idle_timeouts: metrics.idle_timeout_count,
      connections_closed: metrics.connection_closed_count,
      # HTTP/2 specific (global counters)
      http2_connections_created: metrics.http2_connections_created,
      http2_connections_exhausted: metrics.http2_connections_exhausted,
      http2_stream_contention: metrics.http2_stream_contention_count,
      http2_queue_waits: metrics.http2_queue_wait_count,
      http2_queue_timeouts: metrics.http2_queue_wait_timeout,
      http2_fallbacks: Enum.sum(Map.values(metrics.http2_fallback_reasons)),
      http2_streams_refused: metrics.inbound_http2_streams_refused,
      stream_budget_exhausted: Map.get(metrics, :stream_budget_exhausted, 0),
      stream_budget_decreases: Map.get(metrics, :stream_budget_decreases, 0),
      stream_budget_increases: Map.get(metrics, :stream_budget_increases, 0),
      # NOTE: stream_budget_reclaimed is deliberately NOT persisted here — the
      # snapshot resource has no such attribute (adding one is a migration).
      # The monitor card reads the since-boot cumulative straight from
      # StreamBudget.total_reclaimed/0 instead.
      http2_rst_stream_flow_timeout: Map.get(metrics, :inbound_http2_rst_stream_flow_timeout, 0),
      http2_goaway: Map.get(metrics, :http2_goaway_count, 0),
      # DB queue time
      db_queue_time_avg: db_queue_stats.avg,
      db_queue_time_p95: db_queue_stats.p95,
      db_queue_time_max: db_queue_stats.max,
      db_queue_time_samples: db_queue_stats.count,
      # Overhead metrics
      overhead_auth_avg: auth_stats.avg,
      overhead_auth_p95: auth_stats.p95,
      overhead_routing_avg: routing_stats.avg,
      overhead_routing_p95: routing_stats.p95,
      overhead_request_prep_avg: request_prep_stats.avg,
      overhead_request_prep_p95: request_prep_stats.p95,
      overhead_connect_setup_avg: connect_setup_stats.avg,
      overhead_connect_setup_p95: connect_setup_stats.p95,
      overhead_broadcast_avg: broadcast_stats.avg,
      overhead_broadcast_p95: broadcast_stats.p95,
      overhead_resp_proc_avg: resp_proc_stats.avg,
      overhead_resp_proc_p95: resp_proc_stats.p95,
      overhead_response_send_avg: response_send_stats.avg,
      overhead_response_send_p95: response_send_stats.p95,
      overhead_test_matching_avg: test_matching_stats.avg,
      overhead_test_matching_p95: test_matching_stats.p95,
      # Total overhead
      total_overhead_avg: total_overhead_stats.avg,
      total_overhead_p95: total_overhead_stats.p95,
      total_overhead_max: total_overhead_stats.max,
      # Per-protocol overhead
      h1_overhead_avg: h1_overhead_stats.avg,
      h1_overhead_p95: h1_overhead_stats.p95,
      h1_overhead_max: h1_overhead_stats.max,
      h2_overhead_avg: h2_overhead_stats.avg,
      h2_overhead_p95: h2_overhead_stats.p95,
      h2_overhead_max: h2_overhead_stats.max,
      h1_response_time_avg: h1_response_time_stats.avg,
      h1_response_time_p95: h1_response_time_stats.p95,
      h2_response_time_avg: h2_response_time_stats.avg,
      h2_response_time_p95: h2_response_time_stats.p95,
      # HTTP/2 hot path metrics
      h2_hpax_decode_avg: hpax_decode_stats.avg,
      h2_hpax_decode_p95: hpax_decode_stats.p95,
      h2_upstream_call_avg: upstream_call_stats.avg,
      h2_upstream_call_p95: upstream_call_stats.p95,
      h2_hpax_encode_avg: hpax_encode_stats.avg,
      h2_hpax_encode_p95: hpax_encode_stats.p95,
      h2_task_schedule_avg: h2_task_schedule_stats.avg,
      h2_task_schedule_p95: h2_task_schedule_stats.p95,
      h2_writer_completion_avg: h2_writer_completion_stats.avg,
      h2_writer_completion_p95: h2_writer_completion_stats.p95,
      # Peak RPS (max requests in any single second)
      max_requests_per_second: max_rps
    }

    PerformanceMetricSnapshot.create(params,
      actor: ReactiveProxy.SystemActor.new(),
      tenant: tenant_id
    )
  end

  # Calculate max RPS from per-second buckets for a specific tenant
  defp calculate_max_rps_for_tenant(rps_buckets, tenant_id) when is_map(rps_buckets) do
    rps_buckets
    |> Enum.filter(fn {{tid, _second}, _count} -> tid == tenant_id end)
    |> Enum.map(fn {_key, count} -> count end)
    |> Enum.max(fn -> 0 end)
  end

  defp calculate_max_rps_for_tenant(_, _), do: 0

  defp calculate_stats([]), do: %{count: 0, avg: 0.0, p50: 0.0, p95: 0.0, p99: 0.0, max: 0.0}

  defp calculate_stats(samples) do
    sorted = Enum.sort(samples)
    count = length(sorted)
    avg = Enum.sum(sorted) / count
    max = List.last(sorted)
    p50 = Enum.at(sorted, div(count, 2)) || 0.0
    p95 = Enum.at(sorted, round(count * 0.95) - 1) || max
    p99 = Enum.at(sorted, round(count * 0.99) - 1) || max

    %{
      count: count,
      avg: avg / 1.0,
      p50: p50 / 1.0,
      p95: p95 / 1.0,
      p99: p99 / 1.0,
      max: max / 1.0
    }
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  # Extract all values from {tenant_id, value} tuples (for global reporting)
  defp extract_values(samples) when is_list(samples) do
    Enum.map(samples, fn
      {_tenant_id, value} -> value
      value -> value
    end)
  end

  # Filter samples by tenant_id and extract values
  # nil means include all samples (global view)
  defp extract_values_for_tenant(samples, nil), do: extract_values(samples)

  defp extract_values_for_tenant(samples, tenant_id) when is_list(samples) do
    samples
    |> Enum.filter(fn
      {tid, _value} -> tid == tenant_id
      _value -> false
    end)
    |> Enum.map(fn {_tid, value} -> value end)
  end

  # Sum values from {tenant_id, value} tuples
  defp sum_values(samples) when is_list(samples) do
    Enum.reduce(samples, 0, fn
      {_tenant_id, value}, acc -> acc + value
      value, acc when is_number(value) -> acc + value
      _, acc -> acc
    end)
  end

  defp enabled? do
    ReactiveProxy.Licensing.feature_enabled?(:metrics)
  end

  defp ensure_started do
    # Return :disabled if the feature flag is off
    if enabled?() do
      case Process.whereis(@name) do
        nil ->
          # Start unlinked so the GenServer survives even if the caller exits
          # (e.g., when called via RPC from the load test script)
          case GenServer.start(__MODULE__, [], name: @name) do
            {:ok, _pid} -> :ok
            {:error, {:already_started, _pid}} -> :ok
            error -> error
          end

        _pid ->
          :ok
      end
    else
      :disabled
    end
  end

  defp format_value(:error), do: "err"
  defp format_value(nil), do: "-"
  defp format_value(v), do: to_string(v)

  # Format microseconds to human readable
  defp format_us(us) when is_float(us) and us >= 1000, do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us) when us >= 1000, do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us) when is_float(us), do: "#{Float.round(us, 1)}µs"
  defp format_us(us), do: "#{us}µs"
end
