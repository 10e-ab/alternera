defmodule ReactiveProxy.Telemetry.PerformanceMetrics do
  @moduledoc """
  Performance telemetry for debugging bottlenecks.

  Provides real-time metrics for:
  - Database connection pools (Repo + TrafficRepo)
  - Acceptor pool (incoming connections)
  - Upstream connection pools (NimblePool/Mint)
  - Hot path timing (request processing phases)

  ## Usage

      # Enable metrics collection
      ReactiveProxy.Telemetry.PerformanceMetrics.enable()

      # Run your load test...

      # Print summary report
      ReactiveProxy.Telemetry.PerformanceMetrics.report()

      # Get raw pool stats (useful during load)
      ReactiveProxy.Telemetry.PerformanceMetrics.pool_stats()

      # Disable and clear
      ReactiveProxy.Telemetry.PerformanceMetrics.disable()

  ## Periodic Monitoring

      # Start periodic reporting (every 5 seconds)
      ReactiveProxy.Telemetry.PerformanceMetrics.start_periodic(5000)

      # Stop periodic reporting
      ReactiveProxy.Telemetry.PerformanceMetrics.stop_periodic()
  """

  use GenServer
  require Logger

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
    # Routing rules events (already exist in RoutingRuleEngine)
    [:reactive_proxy, :routing_rules, :apply, :stop]
  ]

  # DB Connection telemetry events
  @db_events [
    [:reactive_proxy, :repo, :query]
  ]

  defstruct [
    :enabled,
    :metrics,
    :periodic_timer,
    :start_time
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

    IO.puts("\n" <> String.duplicate("=", 70))
    IO.puts("  PERFORMANCE METRICS REPORT")
    IO.puts(String.duplicate("=", 70))

    report_pool_stats(pool_stats)
    report_timing_metrics(metrics)
    report_db_queue_metrics(metrics)

    IO.puts(String.duplicate("=", 70) <> "\n")
    :ok
  end

  @doc "Get real-time pool statistics (useful during load testing)"
  def pool_stats do
    ensure_started()

    %{
      database: get_database_pool_stats(),
      acceptor: get_acceptor_pool_stats(),
      upstream: get_upstream_pool_stats()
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

  # ------------------------------------------------------------------
  # GenServer Implementation
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    state = %__MODULE__{
      enabled: false,
      metrics: reset_metrics(),
      periodic_timer: nil,
      start_time: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:enable, _from, state) do
    attach_handlers()

    new_state = %{
      state
      | enabled: true,
        metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond)
    }

    Logger.info("PerformanceMetrics enabled")
    {:reply, :ok, new_state}
  end

  def handle_call(:disable, _from, state) do
    detach_handlers()

    if state.periodic_timer do
      Process.cancel_timer(state.periodic_timer)
    end

    new_state = %{state | enabled: false, metrics: reset_metrics(), periodic_timer: nil}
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
    try do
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
  end

  defp get_acceptor_pool_stats do
    try do
      workers = ReactiveProxy.Proxy.AcceptWorkerSupervisor.worker_info()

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
        Logger.debug("Failed to get acceptor stats: #{inspect(e)}")
        %{worker_count: :error}
    end
  end

  defp get_upstream_pool_stats do
    try do
      pool_stats = ReactiveProxy.Proxy.MintPoolHttpClient.get_stats()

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
        Logger.debug("Failed to get upstream pool stats: #{inspect(e)}")
        %{pool_count: :error}
    end
  end

  # ------------------------------------------------------------------
  # Metrics Recording
  # ------------------------------------------------------------------

  defp reset_metrics do
    %{
      # Timing samples (microseconds)
      checkout: [],
      connect: [],
      request: [],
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
      # DB queue time (nanoseconds from Ecto)
      db_queue_time: [],
      db_query_time: [],
      # Counters
      idle_timeout_count: 0,
      connection_closed_count: 0
    }
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :checkout], %{duration: d}, _meta) do
    update_in(metrics, [:checkout], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :connect], %{duration: d}, _meta) do
    update_in(metrics, [:connect], &[d | &1])
  end

  defp record_metric(metrics, [:reactive_proxy, :pool, :request], %{duration: d}, _meta) do
    update_in(metrics, [:request], &[d | &1])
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
    queue_time = Map.get(measurements, :queue_time, 0)
    query_time = Map.get(measurements, :query_time, 0)

    metrics
    |> update_in([:db_queue_time], &[queue_time | &1])
    |> update_in([:db_query_time], &[query_time | &1])
  end

  defp record_metric(metrics, _event, _measurements, _meta), do: metrics

  # ------------------------------------------------------------------
  # Telemetry Handlers
  # ------------------------------------------------------------------

  defp attach_handlers do
    pid = self()

    # Hot path and pool events
    :telemetry.attach_many(
      "perf-metrics-hot-path",
      @hot_path_events,
      fn event, measurements, metadata, _config ->
        send(pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )

    # DB events
    :telemetry.attach_many(
      "perf-metrics-db",
      @db_events,
      fn event, measurements, metadata, _config ->
        send(pid, {:telemetry_event, event, measurements, metadata})
      end,
      nil
    )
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

    IO.puts("\n  ACCEPTOR POOL (Incoming Connections)")
    IO.puts("  " <> String.duplicate("-", 40))
    a = stats.acceptor

    IO.puts(
      "  Workers: #{format_value(a[:worker_count])} (active: #{format_value(a[:active_workers])})"
    )

    IO.puts("  Active connections: #{format_value(a[:active_connections])}")
    IO.puts("  Message queue total: #{format_value(a[:total_message_queue])}")

    IO.puts("\n  UPSTREAM CONNECTION POOLS (Mint)")
    IO.puts("  " <> String.duplicate("-", 40))
    u = stats.upstream
    IO.puts("  Pool count: #{format_value(u[:pool_count])}")
    IO.puts("  Message queue total: #{format_value(u[:total_message_queue])}")

    if u[:pools] && length(u[:pools]) > 0 do
      # Show top 5 pools by message queue
      top_pools =
        u[:pools]
        |> Enum.filter(&(&1.status == :alive))
        |> Enum.sort_by(&(&1[:message_queue_len] || 0), :desc)
        |> Enum.take(5)

      if length(top_pools) > 0 do
        IO.puts("  Top pools by queue:")

        Enum.each(top_pools, fn p ->
          IO.puts("    #{p.host}:#{p.port} (#{p.protocol}) - queue: #{p[:message_queue_len]}")
        end)
      end
    end
  end

  defp report_timing_metrics(metrics) do
    IO.puts("\n  TIMING METRICS (microseconds)")
    IO.puts("  " <> String.duplicate("-", 40))

    timing_metrics = [
      {"CONNECT Setup (auth+prep)", metrics.connect_setup},
      {"Authentication", metrics.authentication},
      {"Test Matching", metrics.test_matching},
      {"Request Prep (total)", metrics.request_prep},
      {"Routing Rules", metrics.routing_rules},
      {"Cert Lookup (ETS)", metrics.cert_lookup_ets},
      {"Cert Lookup (GenServer)", metrics.cert_lookup_genserver},
      {"Client SSL Handshake", metrics.client_handshake},
      {"Pool Checkout", metrics.checkout},
      {"New Connection (upstream)", metrics.connect},
      {"Upstream Request", metrics.request},
      {"Total Request Time", metrics.total_request},
      {"Response Processing (total)", metrics.resp_proc_total},
      {"Response Send (SSL write)", metrics.response_send},
      {"Request Complete (full cycle)", metrics.request_complete}
    ]

    Enum.each(timing_metrics, fn {name, samples} ->
      report_timing_metric(name, samples)
    end)

    # Report broadcast_request breakdown if we have samples
    if length(metrics.broadcast_total) > 0 do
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
    if length(metrics.resp_proc_total) > 0 do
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

    # Report connection lifecycle counters
    if metrics.idle_timeout_count > 0 or metrics.connection_closed_count > 0 do
      IO.puts("  Connection Idle Timeouts: #{metrics.idle_timeout_count}")
      IO.puts("  Connections Closed (remote/error): #{metrics.connection_closed_count}")
    end

    # Calculate and report proxy overhead
    report_proxy_overhead(metrics.total_request, metrics.request)
  end

  defp report_proxy_overhead(total_samples, upstream_samples)
       when length(total_samples) > 0 and length(upstream_samples) > 0 do
    avg_total = Enum.sum(total_samples) / length(total_samples)
    avg_upstream = Enum.sum(upstream_samples) / length(upstream_samples)
    avg_overhead = avg_total - avg_upstream

    # Calculate percentiles for overhead estimation
    sorted_total = Enum.sort(total_samples)
    sorted_upstream = Enum.sort(upstream_samples)
    total_p95 = Enum.at(sorted_total, round(length(sorted_total) * 0.95) - 1) || 0
    upstream_p95 = Enum.at(sorted_upstream, round(length(sorted_upstream) * 0.95) - 1) || 0
    overhead_p95 = total_p95 - upstream_p95

    IO.puts("\n  PROXY OVERHEAD (Total - Upstream)")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  Average overhead: #{format_us(avg_overhead)}")
    IO.puts("  P95 overhead:     #{format_us(overhead_p95)}")
    IO.puts("  (Overhead = Total Request Time - Upstream Request Time)")
  end

  defp report_proxy_overhead(_, _) do
    IO.puts("\n  PROXY OVERHEAD: Insufficient data (need both total and upstream samples)")
  end

  defp report_timing_metric(name, samples) when length(samples) > 0 do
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

  defp report_db_queue_metrics(metrics) do
    queue_samples = metrics.db_queue_time
    query_samples = metrics.db_query_time

    if length(queue_samples) > 0 do
      IO.puts("\n  DATABASE QUERY METRICS (nanoseconds → ms)")
      IO.puts("  " <> String.duplicate("-", 40))

      avg_queue = Enum.sum(queue_samples) / length(queue_samples)
      avg_query = Enum.sum(query_samples) / length(query_samples)
      max_queue = Enum.max(queue_samples)
      max_query = Enum.max(query_samples)

      IO.puts("  Queue time: avg=#{format_ns(avg_queue)}, max=#{format_ns(max_queue)}")
      IO.puts("  Query time: avg=#{format_ns(avg_query)}, max=#{format_ns(max_query)}")
      IO.puts("  Total queries: #{length(queue_samples)}")
    end
  end

  defp print_periodic_stats do
    stats = pool_stats()

    db_main = stats.database[:main]
    db_traffic = stats.database[:traffic]
    acceptor = stats.acceptor
    upstream = stats.upstream

    timestamp = DateTime.utc_now() |> DateTime.to_time() |> Time.to_string()

    line =
      "[#{timestamp}] " <>
        "DB: main(r:#{db_main.ready},q:#{db_main.queue}) " <>
        "traffic(r:#{db_traffic.ready},q:#{db_traffic.queue}) | " <>
        "Accept: conn=#{acceptor[:active_connections]} queue=#{acceptor[:total_message_queue]} | " <>
        "Upstream: pools=#{upstream[:pool_count]} queue=#{upstream[:total_message_queue]}"

    IO.puts(line)
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp ensure_started do
    case Process.whereis(@name) do
      nil -> start_link()
      _pid -> :ok
    end
  end

  defp format_value(:error), do: "err"
  defp format_value(nil), do: "-"
  defp format_value(v), do: to_string(v)

  defp format_us(us) when is_float(us), do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us), do: "#{Float.round(us / 1000, 2)}ms"

  defp format_ns(ns) when is_float(ns), do: "#{Float.round(ns / 1_000_000, 3)}ms"
  defp format_ns(ns), do: "#{Float.round(ns / 1_000_000, 3)}ms"
end
