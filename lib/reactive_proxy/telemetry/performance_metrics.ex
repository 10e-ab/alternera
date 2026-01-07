defmodule ReactiveProxy.Telemetry.PerformanceMetrics do
  @moduledoc """
  Performance telemetry for debugging bottlenecks.

  Provides real-time metrics for:
  - Database connection pools (Repo + TrafficRepo)
  - Inbound connections (client acceptor workers)
  - Outbound connection pools (NimblePool/Mint)
  - Hot path timing (request processing phases)
  - Queue pressure monitoring (rolling window sampling)

  ## Usage

      # Enable metrics collection (also starts queue sampling)
      ReactiveProxy.Telemetry.PerformanceMetrics.enable()

      # Run your load test...

      # Print summary report (includes queue pressure analysis)
      ReactiveProxy.Telemetry.PerformanceMetrics.report()

      # Get raw pool stats (useful during load)
      ReactiveProxy.Telemetry.PerformanceMetrics.pool_stats()

      # View detailed queue pressure analysis
      ReactiveProxy.Telemetry.PerformanceMetrics.queue_pressure_summary()

      # Get raw queue history for custom analysis
      ReactiveProxy.Telemetry.PerformanceMetrics.get_queue_history(30_000)  # last 30s

      # Disable and clear
      ReactiveProxy.Telemetry.PerformanceMetrics.disable()

  ## Periodic Monitoring

      # Start periodic reporting (every 5 seconds)
      ReactiveProxy.Telemetry.PerformanceMetrics.start_periodic(5000)

      # Stop periodic reporting
      ReactiveProxy.Telemetry.PerformanceMetrics.stop_periodic()

  ## Queue Pressure Monitoring

  Queue sampling is automatically enabled with `enable/0`. It captures snapshots
  every 100ms and keeps the last 60 seconds of samples. This allows you to see:
  - Maximum queue depth reached during load
  - Average and P95 queue depths
  - Which pools experienced queuing (DB, inbound, outbound)
  - Timeline of high-queue periods
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.AcceptWorkerSupervisor
  alias ReactiveProxy.Proxy.MintPoolHttpClient

  @name __MODULE__

  # Telemetry events to track
  @hot_path_events [
    # Existing pool/SSL events
    [:reactive_proxy, :pool, :checkout],
    [:reactive_proxy, :pool, :connect],
    [:reactive_proxy, :pool, :request],
    [:reactive_proxy, :pool, :idle_timeout],
    [:reactive_proxy, :pool, :connection_closed],
    [:reactive_proxy, :ssl, :client_handshake],
    [:reactive_proxy, :ssl, :cert_lookup],
    # Hot path events
    [:reactive_proxy, :hot_path, :authentication],
    [:reactive_proxy, :hot_path, :test_matching],
    [:reactive_proxy, :hot_path, :request_prep],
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
    # Routing rules events (already exist in RoutingRuleEngine)
    [:reactive_proxy, :routing_rules, :apply, :stop],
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
    # ExchangeBuffer adaptive bulk insert events
    [:reactive_proxy, :exchange_buffer, :insert],
    [:reactive_proxy, :exchange_buffer, :flush],
    [:reactive_proxy, :exchange_buffer, :mode_change],
    [:reactive_proxy, :exchange_buffer, :error],
    # Inbound HTTP/2 max_concurrent_streams enforcement
    [:reactive_proxy, :inbound, :http2, :stream_refused]
  ]

  # DB Connection telemetry events
  @db_events [
    [:reactive_proxy, :repo, :query],
    [:reactive_proxy, :traffic_repo, :query]
  ]

  # Queue sampling configuration
  # Sample interval: how often to capture queue depths
  @queue_sample_interval_ms 100
  # Window size: keep 60 seconds of samples (600 samples at 100ms interval)
  @queue_window_size 600

  defstruct [
    :enabled,
    :metrics,
    :periodic_timer,
    :start_time,
    # Rolling window of queue samples: [{timestamp_ms, queue_snapshot}]
    :queue_history,
    # Timer for periodic queue sampling
    :queue_sample_timer
  ]

  # ------------------------------------------------------------------
  # Client API
  # ------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @doc "Enable metrics collection"
  def enable do
    ensure_started()
    GenServer.call(@name, :enable)
  end

  @doc "Disable metrics collection and clear data"
  def disable do
    GenServer.call(@name, :disable)
  end

  @doc "Reset metrics without disabling"
  def reset do
    GenServer.call(@name, :reset)
  end

  @doc "Get current metrics data"
  def get_metrics do
    ensure_started()
    GenServer.call(@name, :get_metrics)
  end

  @doc "Print a comprehensive performance report"
  def report do
    pool_stats = pool_stats()
    metrics = get_metrics()
    queue_history = get_queue_history()

    IO.puts("\n" <> String.duplicate("=", 70))
    IO.puts("  PERFORMANCE METRICS REPORT")
    IO.puts(String.duplicate("=", 70))

    report_configuration()
    report_pool_stats(pool_stats)
    report_timing_metrics(metrics)
    report_db_queue_metrics(metrics)

    # Include queue pressure analysis if samples are available
    if queue_history.samples != [] do
      IO.puts("\n  QUEUE PRESSURE SUMMARY")
      IO.puts("  " <> String.duplicate("-", 40))
      report_queue_pressure_inline(queue_history.analysis)
    end

    IO.puts(String.duplicate("=", 70) <> "\n")
    :ok
  end

  @doc "Get real-time pool statistics (useful during load testing)"
  def pool_stats do
    ensure_started()

    %{
      database: get_database_pool_stats(),
      inbound: get_inbound_pool_stats(),
      outbound: get_outbound_pool_stats()
    }
  end

  @doc "Start periodic reporting at the given interval (ms)"
  def start_periodic(interval_ms \\ 5000) do
    ensure_started()
    GenServer.call(@name, {:start_periodic, interval_ms})
  end

  @doc "Stop periodic reporting"
  def stop_periodic do
    GenServer.call(@name, :stop_periodic)
  end

  @doc """
  Get queue history for analysis.
  Returns samples from the last `window_ms` milliseconds (default: 60000ms = 60s).

  Returns a map with:
  - :samples - list of {timestamp_ms, snapshot} tuples
  - :analysis - computed statistics (min, max, avg, p95, etc.)
  """
  def get_queue_history(window_ms \\ 60_000) do
    ensure_started()
    GenServer.call(@name, {:get_queue_history, window_ms})
  end

  @doc """
  Get a summary of queue pressure from the sampling window.
  Useful for understanding if queuing occurred during load.
  """
  def queue_pressure_summary do
    case get_queue_history() do
      %{samples: []} ->
        IO.puts("No queue samples available. Call enable() first.")
        :no_data

      %{samples: samples, analysis: analysis} ->
        print_queue_pressure_report(samples, analysis)
        :ok
    end
  end

  # ------------------------------------------------------------------
  # GenServer Implementation
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    state = %__MODULE__{
      enabled: false,
      metrics: reset_metrics(),
      periodic_timer: nil,
      start_time: nil,
      queue_history: [],
      queue_sample_timer: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:enable, _from, state) do
    attach_handlers()

    # Start queue sampling
    queue_timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

    new_state = %{
      state
      | enabled: true,
        metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond),
        queue_history: [],
        queue_sample_timer: queue_timer
    }

    Logger.info("PerformanceMetrics enabled (with queue sampling)")
    {:reply, :ok, new_state}
  end

  def handle_call(:disable, _from, state) do
    detach_handlers()

    if state.periodic_timer do
      Process.cancel_timer(state.periodic_timer)
    end

    if state.queue_sample_timer do
      Process.cancel_timer(state.queue_sample_timer)
    end

    new_state = %{
      state
      | enabled: false,
        metrics: reset_metrics(),
        periodic_timer: nil,
        queue_sample_timer: nil
    }

    Logger.info("PerformanceMetrics disabled")
    {:reply, :ok, new_state}
  end

  def handle_call(:reset, _from, state) do
    new_state = %{
      state
      | metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond)
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:get_metrics, _from, state) do
    {:reply, state.metrics, state}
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

    # Filter to samples within the window
    samples =
      state.queue_history
      |> Enum.filter(fn {ts, _} -> ts >= cutoff end)
      |> Enum.reverse()

    # Compute analysis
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
      # Capture current queue depths
      now = System.monotonic_time(:millisecond)
      snapshot = capture_queue_snapshot()

      # Add to history, keeping only the last @queue_window_size samples
      new_history =
        [{now, snapshot} | state.queue_history]
        |> Enum.take(@queue_window_size)

      # Schedule next sample
      timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

      {:noreply, %{state | queue_history: new_history, queue_sample_timer: timer}}
    else
      {:noreply, state}
    end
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

    active_connections =
      case :ets.info(:proxy_connections, :size) do
        :undefined -> 0
        count -> count
      end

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

  defp get_outbound_pool_stats do
    pool_stats = MintPoolHttpClient.get_stats()

    # Get NimblePool stats for each pool if possible
    pools_with_stats =
      Enum.map(pool_stats.pools, fn pool ->
        pool_name = pool.pool_name

        # Try to get NimblePool process info
        case Process.whereis(pool_name) do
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
      connect_http2: [],
      request_http2: [],
      # Inbound
      client_handshake: [],
      cert_lookup_ets: [],
      cert_lookup_genserver: [],
      authentication: [],
      test_matching: [],
      request_prep: [],
      # Broadcast request breakdown
      broadcast_url_parse: [],
      broadcast_header_redact: [],
      broadcast_query_redact: [],
      broadcast_stream_buffer: [],
      broadcast_total: [],
      total_request: [],
      # Response processing breakdown
      resp_proc_total: [],
      resp_proc_body_capture: [],
      resp_proc_spy_eval: [],
      resp_proc_record_async: [],
      response_send: [],
      request_complete: [],
      connect_setup: [],
      routing_rules: [],
      # DB metrics per repo (microseconds, converted from Ecto native units)
      db_main_queue_time: [],
      db_main_query_time: [],
      db_traffic_queue_time: [],
      db_traffic_query_time: [],
      # Counters
      idle_timeout_count: 0,
      connection_closed_count: 0,
      # HTTP/2 streaming response metrics
      streaming_headers_total: [],
      streaming_headers_encode: [],
      streaming_headers_send: [],
      streaming_data_duration: [],
      streaming_data_bytes: 0,
      streaming_data_chunks: 0,
      streaming_complete_total: [],
      streaming_complete_send: [],
      streaming_complete_record: [],
      streaming_complete_bytes: 0,
      # HTTP/2 task scheduling and message queue delay
      h2_task_schedule_delay: [],
      h2_message_queue_delay: [],
      # HTTP/2 streaming message queue delays (status, headers, data)
      h2_stream_queue_status: [],
      h2_stream_queue_headers: [],
      h2_stream_queue_data: [],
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
      # Inbound HTTP/2 max_concurrent_streams enforcement
      inbound_http2_streams_refused: 0
    }
  end

  # HTTP/1.1 pool checkout (only HTTP/1.1 uses NimblePool checkout)
  defp record_metric(metrics, [:reactive_proxy, :pool, :checkout], %{duration: d}, _meta) do
    update_in(metrics, [:checkout_http1], &[d | &1])
  end

  # Outbound connection - split by protocol
  defp record_metric(metrics, [:reactive_proxy, :pool, :connect], %{duration: d}, %{
         protocol: :http2
       }) do
    update_in(metrics, [:connect_http2], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connect], %{duration: d}, %{
         protocol: "HTTP/2"
       }) do
    update_in(metrics, [:connect_http2], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connect], %{duration: d}, _meta) do
    update_in(metrics, [:connect_http1], &[d | &1])
  end

  # Outbound request - split by protocol
  defp record_metric(metrics, [:reactive_proxy, :pool, :request], %{duration: d}, %{
         protocol: :http2
       }) do
    update_in(metrics, [:request_http2], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :request], %{duration: d}, _meta) do
    update_in(metrics, [:request_http1], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :idle_timeout], %{count: c}, _meta) do
    update_in(metrics, [:idle_timeout_count], &(&1 + c))
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connection_closed], %{count: c}, _meta) do
    update_in(metrics, [:connection_closed_count], &(&1 + c))
  end

  defp record_metric(metrics, [:reactive_proxy, :ssl, :client_handshake], %{duration: d}, _meta) do
    update_in(metrics, [:client_handshake], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :ssl, :cert_lookup], %{duration: d}, meta) do
    if meta[:ets_hit] do
      update_in(metrics, [:cert_lookup_ets], &[d | &1])
    else
      update_in(metrics, [:cert_lookup_genserver], &[d | &1])
    end
  end

  # Handle broadcast_request with multiple measurements
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :broadcast_request],
         measurements,
         _meta
       ) do
    metrics
    |> update_in([:broadcast_url_parse], &[Map.get(measurements, :url_parse, 0) | &1])
    |> update_in([:broadcast_header_redact], &[Map.get(measurements, :header_redact, 0) | &1])
    |> update_in([:broadcast_query_redact], &[Map.get(measurements, :query_redact, 0) | &1])
    |> update_in([:broadcast_stream_buffer], &[Map.get(measurements, :stream_buffer, 0) | &1])
    |> update_in([:broadcast_total], &[Map.get(measurements, :total, 0) | &1])
  end

  # Handle response_processing with multiple measurements
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :response_processing],
         measurements,
         _meta
       ) do
    metrics
    |> update_in([:resp_proc_total], &[Map.get(measurements, :total, 0) | &1])
    |> update_in([:resp_proc_body_capture], &[Map.get(measurements, :body_capture, 0) | &1])
    |> update_in([:resp_proc_spy_eval], &[Map.get(measurements, :spy_eval, 0) | &1])
    |> update_in([:resp_proc_record_async], &[Map.get(measurements, :record_async, 0) | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :hot_path, phase], %{duration: d}, _meta) do
    key = phase

    if Map.has_key?(metrics, key) do
      update_in(metrics, [key], &[d | &1])
    else
      metrics
    end
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :routing_rules, :apply, :stop],
         %{duration: d},
         _meta
       ) do
    update_in(metrics, [:routing_rules], &[d | &1])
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
         _meta
       ) do
    metrics
    |> update_in([:streaming_headers_total], &[Map.get(measurements, :total, 0) | &1])
    |> update_in([:streaming_headers_encode], &[Map.get(measurements, :encode, 0) | &1])
    |> update_in([:streaming_headers_send], &[Map.get(measurements, :send, 0) | &1])
  end

  # HTTP/2 streaming data send
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :streaming_data_send],
         measurements,
         _meta
       ) do
    metrics
    |> update_in([:streaming_data_duration], &[Map.get(measurements, :duration, 0) | &1])
    |> update_in([:streaming_data_bytes], &(&1 + Map.get(measurements, :chunk_size, 0)))
    |> update_in([:streaming_data_chunks], &(&1 + 1))
  end

  # HTTP/2 streaming complete
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :streaming_complete],
         measurements,
         _meta
       ) do
    metrics
    |> update_in([:streaming_complete_total], &[Map.get(measurements, :total, 0) | &1])
    |> update_in([:streaming_complete_send], &[Map.get(measurements, :send, 0) | &1])
    |> update_in([:streaming_complete_record], &[Map.get(measurements, :record, 0) | &1])
    |> update_in([:streaming_complete_bytes], &(&1 + Map.get(measurements, :bytes_sent, 0)))
  end

  # HTTP/2 task schedule delay
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_task_schedule_delay],
         %{delay: delay},
         _meta
       ) do
    update_in(metrics, [:h2_task_schedule_delay], &[delay | &1])
  end

  # HTTP/2 message queue delay
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_message_queue_delay],
         %{delay: delay},
         _meta
       ) do
    update_in(metrics, [:h2_message_queue_delay], &[delay | &1])
  end

  # HTTP/2 streaming message queue delays (per message type)
  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :status}
       ) do
    update_in(metrics, [:h2_stream_queue_status], &[delay | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :headers}
       ) do
    update_in(metrics, [:h2_stream_queue_headers], &[delay | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
         %{delay: delay},
         %{message_type: :data}
       ) do
    update_in(metrics, [:h2_stream_queue_data], &[delay | &1])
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
    update_in(metrics, [:http2_queue_wait_count], &(&1 + 1))
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :queue_wait_success],
         %{wait_time_ms: wait_time},
         _meta
       ) do
    metrics
    |> update_in([:http2_queue_wait_success], &(&1 + 1))
    |> update_in([:http2_queue_wait_times], &[wait_time | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :outbound, :http2, :queue_wait_timeout],
         %{wait_time_ms: wait_time},
         _meta
       ) do
    metrics
    |> update_in([:http2_queue_wait_timeout], &(&1 + 1))
    |> update_in([:http2_queue_wait_times], &[wait_time | &1])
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

  # ExchangeBuffer insert events (direct or bulk)
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :insert],
         %{count: count, duration_us: duration},
         %{mode: :direct}
       ) do
    metrics
    |> update_in([:exchange_buffer_direct_inserts], &(&1 + count))
    |> update_in([:exchange_buffer_direct_duration], &[duration | &1])
  end

  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :insert],
         %{count: count, duration_us: duration},
         %{mode: :bulk}
       ) do
    metrics
    |> update_in([:exchange_buffer_bulk_inserts], &(&1 + count))
    |> update_in([:exchange_buffer_bulk_duration], &[duration | &1])
  end

  # ExchangeBuffer flush events
  defp record_metric(
         metrics,
         [:reactive_proxy, :exchange_buffer, :flush],
         %{count: count, avg_buffer_latency_ms: avg_latency},
         _meta
       ) do
    metrics
    |> update_in([:exchange_buffer_flush_count], &(&1 + 1))
    |> update_in([:exchange_buffer_flush_sizes], &[count | &1])
    |> update_in([:exchange_buffer_flush_latencies], &[avg_latency | &1])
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

  # Inbound HTTP/2 stream refused (max_concurrent_streams enforcement)
  defp record_metric(
         metrics,
         [:reactive_proxy, :inbound, :http2, :stream_refused],
         %{count: count},
         _meta
       ) do
    update_in(metrics, [:inbound_http2_streams_refused], &(&1 + count))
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

  defp detach_handlers do
    :telemetry.detach("perf-metrics-hot-path")
    :telemetry.detach("perf-metrics-db")
  rescue
    _ -> :ok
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

  defp report_configuration do
    outbound = MintPoolHttpClient.get_outbound_config()

    inbound_workers =
      Application.get_env(:reactive_proxy, :proxy, []) |> Keyword.get(:accept_worker_count, 10)

    inbound_config = Application.get_env(:reactive_proxy, :inbound, [])
    inbound_h2_max_streams = Keyword.get(inbound_config, :http2_max_concurrent_streams, 128)

    IO.puts("\n  CONFIGURATION")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  Inbound:")
    IO.puts("    accept_worker_count: #{inbound_workers}")
    IO.puts("    http2_max_concurrent_streams: #{inbound_h2_max_streams}")
    IO.puts("  Outbound HTTP/1.1:")
    IO.puts("    pool_size: #{outbound.http1_pool_size}")
    IO.puts("    idle_timeout: #{outbound.http1_idle_timeout_ms}ms")
    IO.puts("    pool_timeout: #{outbound.http1_pool_timeout_ms}ms")
    IO.puts("  Outbound HTTP/2:")

    IO.puts(
      "    max_concurrent_streams_fallback: #{outbound.http2_max_concurrent_streams_fallback}"
    )

    IO.puts("    max_connections_per_host: #{outbound.http2_max_connections_per_host}")
    IO.puts("    busy_threshold: #{outbound.http2_busy_threshold}")
    IO.puts("  Shared:")
    IO.puts("    response_timeout: #{outbound.response_timeout_ms}ms")

    # Show tenant protocol preferences
    report_tenant_protocol_settings()
  rescue
    _ ->
      IO.puts("\n  CONFIGURATION: Unable to retrieve")
  end

  defp report_tenant_protocol_settings do
    # Get tenants with active traffic (outbound pools)
    active_tenant_ids = get_active_tenant_ids()

    # Get cached settings only for active tenants
    tenant_settings =
      get_all_cached_tenant_settings()
      |> Enum.filter(fn {tenant_id, _} -> tenant_id in active_tenant_ids end)

    if tenant_settings != [] do
      IO.puts("  Tenant Settings (#{length(tenant_settings)} active):")

      Enum.each(tenant_settings, fn {tenant_id, settings} ->
        protocol_pref = Map.get(settings, :outbound_protocol_preference, :auto)
        inbound_pref = Map.get(settings, :inbound_protocol_preference, :http1_only)
        rate_limit_enabled = Map.get(settings, :rate_limit_enabled, false)

        # Truncate tenant_id for display (first 8 chars of UUID)
        short_id = String.slice(tenant_id, 0, 8)

        rate_limit_str =
          if rate_limit_enabled do
            limits = format_rate_limits(settings)
            "rate_limit=#{limits}"
          else
            "rate_limit=off"
          end

        IO.puts(
          "    #{short_id}...: outbound=#{protocol_pref}, inbound=#{inbound_pref}, #{rate_limit_str}"
        )
      end)
    else
      IO.puts("  Tenant Settings: No active tenants")
    end
  rescue
    _ -> :ok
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
    pool_stats = MintPoolHttpClient.get_stats()

    pool_stats.pools
    |> Enum.map(& &1.tenant_id)
    |> Enum.uniq()
  rescue
    _ -> []
  end

  defp report_timing_metrics(metrics) do
    IO.puts("\n  TIMING METRICS (microseconds)")
    IO.puts("  " <> String.duplicate("-", 40))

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

    # Report broadcast_request breakdown if we have samples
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

    # Report response processing breakdown if we have samples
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

    # Report outbound connection lifecycle counters
    if metrics.idle_timeout_count > 0 or metrics.connection_closed_count > 0 do
      IO.puts("  Outbound: Idle Timeouts: #{metrics.idle_timeout_count}")
      IO.puts("  Outbound: Closed (remote/error): #{metrics.connection_closed_count}")
    end

    # Report inbound HTTP/2 max_concurrent_streams enforcement
    if metrics.inbound_http2_streams_refused > 0 do
      IO.puts("\n  INBOUND HTTP/2 STREAM LIMITING")
      IO.puts("  " <> String.duplicate("-", 40))
      IO.puts("  Streams refused (REFUSED_STREAM): #{metrics.inbound_http2_streams_refused}")
    end

    # Report HTTP/2 connection management events
    has_h2_mgmt_data =
      metrics.http2_connections_created > 0 or
        metrics.http2_connections_exhausted > 0 or
        map_size(metrics.http2_fallback_reasons) > 0 or
        metrics.http2_queue_wait_count > 0

    if has_h2_mgmt_data do
      IO.puts("\n  HTTP/2 OUTBOUND CONNECTION MANAGEMENT")
      IO.puts("  " <> String.duplicate("-", 40))

      if metrics.http2_connections_created > 0 do
        IO.puts("  Connections created (on demand): #{metrics.http2_connections_created}")
      end

      if metrics.http2_connections_exhausted > 0 do
        IO.puts("  Connections exhausted (backpressure): #{metrics.http2_connections_exhausted}")
      end

      # Report stream contention (race conditions)
      if metrics.http2_stream_contention_count > 0 do
        IO.puts("  Stream contention (race conditions): #{metrics.http2_stream_contention_count}")

        if metrics.http2_immediate_retry_success > 0 do
          IO.puts("    Immediate retry success: #{metrics.http2_immediate_retry_success}")

          if map_size(metrics.http2_immediate_retry_reasons) > 0 do
            metrics.http2_immediate_retry_reasons
            |> Enum.sort_by(fn {_reason, count} -> -count end)
            |> Enum.each(fn {reason, count} ->
              IO.puts("      - #{reason}: #{count}")
            end)
          end
        end
      end

      # Report queue waiting stats (actual waits > 0ms)
      if metrics.http2_queue_wait_count > 0 do
        IO.puts("  Queue waiting (actual waits):")
        IO.puts("    Requests that waited: #{metrics.http2_queue_wait_count}")
        IO.puts("    Successful (got capacity): #{metrics.http2_queue_wait_success}")
        IO.puts("    Timeouts (fell back): #{metrics.http2_queue_wait_timeout}")

        if length(metrics.http2_queue_wait_times) > 0 do
          sorted = Enum.sort(metrics.http2_queue_wait_times)
          count = length(sorted)
          avg = Enum.sum(sorted) / count
          max = List.last(sorted)
          p95 = Enum.at(sorted, round(count * 0.95) - 1) || max
          IO.puts("    Wait times: avg=#{Float.round(avg, 1)}ms, p95=#{p95}ms, max=#{max}ms")
        end
      end

      # Report fallback reasons
      if map_size(metrics.http2_fallback_reasons) > 0 do
        total_fallbacks = Enum.sum(Map.values(metrics.http2_fallback_reasons))
        IO.puts("  HTTP/1.1 fallbacks: #{total_fallbacks}")

        metrics.http2_fallback_reasons
        |> Enum.sort_by(fn {_reason, count} -> -count end)
        |> Enum.each(fn {reason, count} ->
          IO.puts("    - #{reason}: #{count}")
        end)
      end

      # Show per-host connection stats
      report_http2_per_host_stats()
    end

    # Report HTTP/2 streaming response metrics
    if length(metrics.streaming_headers_total) > 0 do
      IO.puts("\n  HTTP/2 STREAMING RESPONSE METRICS (microseconds)")
      IO.puts("  " <> String.duplicate("-", 40))

      if length(metrics.h2_task_schedule_delay) > 0 do
        IO.puts("  Task Schedule Delay (headers recv → task start):")
        report_timing_metric("    Delay", metrics.h2_task_schedule_delay)
      end

      if length(metrics.h2_message_queue_delay) > 0 do
        IO.puts("  Message Queue Delay (task send → handler recv):")
        report_timing_metric("    Delay", metrics.h2_message_queue_delay)
      end

      # Streaming message queue delays (per message type)
      has_stream_queue_data =
        length(metrics.h2_stream_queue_status) > 0 or
          length(metrics.h2_stream_queue_headers) > 0 or
          length(metrics.h2_stream_queue_data) > 0

      if has_stream_queue_data do
        IO.puts("  Streaming Message Queue Delays:")

        if length(metrics.h2_stream_queue_status) > 0 do
          report_timing_metric("    Status msgs", metrics.h2_stream_queue_status)
        end

        if length(metrics.h2_stream_queue_headers) > 0 do
          report_timing_metric("    Headers msgs", metrics.h2_stream_queue_headers)
        end

        if length(metrics.h2_stream_queue_data) > 0 do
          report_timing_metric(
            "    Data msgs (#{length(metrics.h2_stream_queue_data)} chunks)",
            metrics.h2_stream_queue_data
          )
        end
      end

      IO.puts("  Headers Send:")
      report_timing_metric("    Total", metrics.streaming_headers_total)
      report_timing_metric("    HPACK Encode", metrics.streaming_headers_encode)
      report_timing_metric("    Socket Send", metrics.streaming_headers_send)

      if length(metrics.streaming_data_duration) > 0 do
        IO.puts("  Data Send:")
        report_timing_metric("    Per-chunk duration", metrics.streaming_data_duration)
        IO.puts("    Total chunks: #{metrics.streaming_data_chunks}")
        IO.puts("    Total bytes: #{format_bytes(metrics.streaming_data_bytes)}")
      end

      if length(metrics.streaming_complete_total) > 0 do
        IO.puts("  Stream Complete:")
        report_timing_metric("    Total", metrics.streaming_complete_total)
        report_timing_metric("    Final frame send", metrics.streaming_complete_send)
        report_timing_metric("    Record async call", metrics.streaming_complete_record)
        IO.puts("    Total bytes sent: #{format_bytes(metrics.streaming_complete_bytes)}")
      end
    end

    # Report ExchangeBuffer adaptive bulk insert metrics
    report_exchange_buffer_metrics(metrics)

    # Calculate and report proxy overhead (combine HTTP/1.1 and HTTP/2 request samples)
    outbound_samples = metrics.request_http1 ++ metrics.request_http2
    report_proxy_overhead(metrics.total_request, outbound_samples)
  end

  defp report_exchange_buffer_metrics(metrics) do
    total_inserts = metrics.exchange_buffer_direct_inserts + metrics.exchange_buffer_bulk_inserts
    has_data = total_inserts > 0 or metrics.exchange_buffer_flush_count > 0

    if has_data do
      IO.puts("\n  EXCHANGE BUFFER (Adaptive Bulk Insert)")
      IO.puts("  " <> String.duplicate("-", 40))

      # Check if buffer is enabled
      buffer_enabled = Application.get_env(:reactive_proxy, :exchange_buffer_enabled, false)
      IO.puts("  Status: #{if buffer_enabled, do: "ENABLED", else: "DISABLED"}")

      # Live stats from ExchangeBuffer if available
      try do
        buffer_stats = ReactiveProxy.Proxy.ExchangeBuffer.stats()
        IO.puts("  Current mode: #{if buffer_stats.buffering, do: "BUFFERING", else: "DIRECT"}")
        IO.puts("  Current rate: #{Float.round(buffer_stats.current_rate, 1)}/sec")
        IO.puts("  Buffer size: #{buffer_stats.buffer_size} pending")
        IO.puts("  Threshold: #{buffer_stats.threshold}/sec")
      catch
        :exit, _ -> :ok
      end

      # Insert counts
      if total_inserts > 0 do
        IO.puts("\n  Insert Statistics:")
        IO.puts("    Direct inserts: #{metrics.exchange_buffer_direct_inserts}")
        IO.puts("    Bulk inserts: #{metrics.exchange_buffer_bulk_inserts}")

        direct_pct =
          Float.round(metrics.exchange_buffer_direct_inserts / total_inserts * 100, 1)

        bulk_pct = Float.round(metrics.exchange_buffer_bulk_inserts / total_inserts * 100, 1)
        IO.puts("    Ratio: #{direct_pct}% direct, #{bulk_pct}% bulk")
      end

      # Direct insert timing
      if length(metrics.exchange_buffer_direct_duration) > 0 do
        IO.puts("\n  Direct Insert Timing:")
        report_timing_metric("    Duration", metrics.exchange_buffer_direct_duration)
      end

      # Bulk insert timing
      if length(metrics.exchange_buffer_bulk_duration) > 0 do
        IO.puts("\n  Bulk Insert Timing:")
        report_timing_metric("    Duration", metrics.exchange_buffer_bulk_duration)
      end

      # Flush statistics
      if metrics.exchange_buffer_flush_count > 0 do
        IO.puts("\n  Flush Statistics:")
        IO.puts("    Flush count: #{metrics.exchange_buffer_flush_count}")

        if length(metrics.exchange_buffer_flush_sizes) > 0 do
          avg_size =
            Enum.sum(metrics.exchange_buffer_flush_sizes) /
              length(metrics.exchange_buffer_flush_sizes)

          max_size = Enum.max(metrics.exchange_buffer_flush_sizes)
          IO.puts("    Batch sizes: avg=#{Float.round(avg_size, 1)}, max=#{max_size}")
        end

        if length(metrics.exchange_buffer_flush_latencies) > 0 do
          avg_latency =
            Enum.sum(metrics.exchange_buffer_flush_latencies) /
              length(metrics.exchange_buffer_flush_latencies)

          max_latency = Enum.max(metrics.exchange_buffer_flush_latencies)

          IO.puts(
            "    Buffer latency: avg=#{Float.round(avg_latency, 1)}ms, max=#{Float.round(max_latency, 1)}ms"
          )
        end
      end

      # Mode changes
      if length(metrics.exchange_buffer_mode_changes) > 0 do
        IO.puts("\n  Mode Changes:")
        IO.puts("    Total switches: #{length(metrics.exchange_buffer_mode_changes)}")

        # Show last 5 mode changes
        metrics.exchange_buffer_mode_changes
        |> Enum.take(5)
        |> Enum.reverse()
        |> Enum.each(fn {mode, rate} ->
          IO.puts("    → #{mode} at #{Float.round(rate, 1)}/sec")
        end)
      end

      # Errors
      if map_size(metrics.exchange_buffer_errors) > 0 do
        IO.puts("\n  Errors:")

        Enum.each(metrics.exchange_buffer_errors, fn {error_type, count} ->
          IO.puts("    #{error_type}: #{count}")
        end)
      end
    end
  end

  defp report_proxy_overhead([_ | _] = total_samples, [_ | _] = outbound_samples) do
    avg_total = Enum.sum(total_samples) / length(total_samples)
    avg_outbound = Enum.sum(outbound_samples) / length(outbound_samples)
    avg_overhead = avg_total - avg_outbound

    # Calculate percentiles for overhead estimation
    sorted_total = Enum.sort(total_samples)
    sorted_outbound = Enum.sort(outbound_samples)
    total_p95 = Enum.at(sorted_total, round(length(sorted_total) * 0.95) - 1) || 0
    outbound_p95 = Enum.at(sorted_outbound, round(length(sorted_outbound) * 0.95) - 1) || 0
    overhead_p95 = total_p95 - outbound_p95

    IO.puts("\n  PROXY OVERHEAD (Total - Outbound Request/Response)")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  Average overhead: #{format_us(avg_overhead)}")
    IO.puts("  P95 overhead:     #{format_us(overhead_p95)}")
    IO.puts("  (Overhead = Total Request Time - Outbound Request/Response)")
  end

  defp report_proxy_overhead(_, _) do
    IO.puts("\n  PROXY OVERHEAD: Insufficient data (need both total and outbound samples)")
  end

  defp report_timing_metric(name, [_ | _] = samples) do
    sorted = Enum.sort(samples)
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

  defp report_timing_metric(name, _samples) do
    IO.puts("  #{name}: No samples")
  end

  defp report_http2_per_host_stats do
    stats = MintPoolHttpClient.get_http2_connection_stats()

    if length(stats.hosts) > 0 do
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

      if length(stats.hosts) > 10 do
        IO.puts("    ... and #{length(stats.hosts) - 10} more hosts")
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
  rescue
    _ -> 0
  end

  defp get_outbound_queues_by_protocol do
    pool_stats = MintPoolHttpClient.get_stats()

    {http1_pools, http2_pools} = Enum.split_with(pool_stats.pools, &(&1.protocol == :http1))

    # HTTP/1.1: just message queue (NimblePool)
    http1_queue =
      http1_pools
      |> Enum.map(fn pool ->
        case Process.whereis(pool.pool_name) do
          nil -> 0
          pid -> Process.info(pid, :message_queue_len) |> elem(1)
        end
      end)
      |> Enum.sum()

    # HTTP/2: message queue + active streams (gen_statem)
    http2_details =
      http2_pools
      |> Enum.map(fn pool ->
        case Process.whereis(pool.pool_name) do
          nil ->
            %{msg_queue: 0, active_streams: 0}

          pid ->
            msg_queue = Process.info(pid, :message_queue_len) |> elem(1)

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

  defp calculate_sample_duration([]), do: 0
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
  # Helpers
  # ------------------------------------------------------------------

  defp ensure_started do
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
  end

  defp format_value(:error), do: "err"
  defp format_value(nil), do: "-"
  defp format_value(v), do: to_string(v)

  # Format microseconds to human readable
  defp format_us(us) when is_float(us) and us >= 1000, do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us) when us >= 1000, do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us) when is_float(us), do: "#{Float.round(us, 1)}µs"
  defp format_us(us), do: "#{us}µs"

  # Format bytes to human readable
  defp format_bytes(bytes) when bytes >= 1_000_000, do: "#{Float.round(bytes / 1_000_000, 2)} MB"
  defp format_bytes(bytes) when bytes >= 1_000, do: "#{Float.round(bytes / 1_000, 2)} KB"
  defp format_bytes(bytes), do: "#{bytes} B"
end
