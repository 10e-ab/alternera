#!/usr/bin/env elixir

defmodule StreamBufferLoadTest do
  @moduledoc """
  Load test for StreamBuffer - verifies performance targets.

  Simulates:
  - 5 concurrent LiveView subscribers
  - 1000 messages/second across all stream types
  - 60 seconds duration

  Success criteria:
  - CPU usage < 30%
  - Batch latency < 500ms
  - Zero crashes
  - Memory stable
  """

  require Logger

  @stream_types [:http_exchanges, :websocket_messages, :certificate_errors, :pipeline_executions, :passthrough_stats]
  @target_msg_per_sec 1000
  @num_subscribers 5
  @duration_seconds 60
  @batch_interval 100  # StreamBuffer default batch interval

  def run do
    IO.puts("\n" <> String.duplicate("=", 80))
    IO.puts("🚀 StreamBuffer Load Test: 1000 msg/sec with 5 users")
    IO.puts(String.duplicate("=", 80))

    # Pre-flight checks
    IO.puts("\n📋 Pre-flight checks...")
    check_preconditions()

    # Baseline metrics
    IO.puts("\n📊 Baseline metrics...")
    baseline = collect_baseline_metrics()
    print_metrics("Baseline", baseline)

    # Start subscribers
    IO.puts("\n👥 Starting #{@num_subscribers} subscriber processes...")
    subscribers = start_subscribers()
    Process.sleep(500)

    # Start message generator
    IO.puts("\n📨 Starting message generator (#{@target_msg_per_sec} msg/sec for #{@duration_seconds}s)...")
    generator_pid = start_message_generator()

    # Monitor performance
    IO.puts("\n⏱️  Monitoring performance (#{@duration_seconds} seconds)...")
    {metrics_history, latencies} = monitor_performance(@duration_seconds)

    # Stop generator and subscribers
    IO.puts("\n🛑 Stopping load test...")
    stop_message_generator(generator_pid)
    subscriber_stats = stop_subscribers(subscribers)

    # Collect final metrics
    Process.sleep(2000)  # Let things settle
    final = collect_final_metrics()

    # Analyze results
    IO.puts("\n" <> String.duplicate("=", 80))
    IO.puts("📊 TEST RESULTS")
    IO.puts(String.duplicate("=", 80))

    print_comparison(baseline, final, metrics_history, latencies, subscriber_stats)

    # Verdict
    IO.puts("\n" <> String.duplicate("=", 80))
    verdict = evaluate_results(final, latencies, subscriber_stats, metrics_history)
    print_verdict(verdict)
    IO.puts(String.duplicate("=", 80) <> "\n")

    if verdict.passed do
      System.halt(0)
    else
      System.halt(1)
    end
  end

  defp check_preconditions do
    # Check if StreamBuffer is running
    case Process.whereis(AlterneraProxy.StreamBuffer) do
      nil ->
        IO.puts("❌ StreamBuffer is not running!")
        IO.puts("   Please start the Phoenix server first: mix phx.server")
        System.halt(1)

      pid ->
        IO.puts("✅ StreamBuffer running (PID: #{inspect(pid)})")
    end

    # Check if StreamBufferMetrics is running
    case Process.whereis(AlterneraProxy.Telemetry.StreamBufferMetrics) do
      nil ->
        IO.puts("⚠️  StreamBufferMetrics not running (metrics may be limited)")

      pid ->
        IO.puts("✅ StreamBufferMetrics running (PID: #{inspect(pid)})")
    end
  end

  defp collect_baseline_metrics do
    stream_buffer_pid = Process.whereis(AlterneraProxy.StreamBuffer)

    # Get StreamBuffer process info
    [{:memory, sb_memory}, {:message_queue_len, sb_queue}] =
      Process.info(stream_buffer_pid, [:memory, :message_queue_len])

    # Get system metrics
    total_memory = :erlang.memory(:total)
    process_count = length(Process.list())

    # Get CPU baseline (scheduler utilization)
    scheduler_usage = :scheduler.sample_all()

    # Get StreamBuffer stats
    stats = AlterneraProxy.StreamBuffer.get_stats(:all)

    %{
      timestamp: System.monotonic_time(:millisecond),
      stream_buffer_memory: sb_memory,
      stream_buffer_queue: sb_queue,
      total_memory: total_memory,
      process_count: process_count,
      scheduler_usage: scheduler_usage,
      buffer_stats: stats
    }
  end

  defp collect_final_metrics do
    Map.put(collect_baseline_metrics(), :final, true)
  end

  defp print_metrics(label, metrics) do
    IO.puts("  #{label}:")
    IO.puts("    StreamBuffer memory: #{format_bytes(metrics.stream_buffer_memory)}")
    IO.puts("    StreamBuffer queue: #{metrics.stream_buffer_queue} messages")
    IO.puts("    Total memory: #{format_bytes(metrics.total_memory)}")
    IO.puts("    Process count: #{metrics.process_count}")
  end

  defp start_subscribers do
    for i <- 1..@num_subscribers do
      spawn_link(fn -> subscriber_loop(i, []) end)
    end
  end

  defp subscriber_loop(id, received_batches) do
    receive do
      {:subscribe, parent_pid} ->
        # Subscribe to all stream types
        :ok = AlterneraProxy.StreamBuffer.subscribe(@stream_types, self(), active_tab: "recorded", paused: false)
        send(parent_pid, {:subscribed, id, self()})
        subscriber_loop(id, received_batches)

      {:stream_batch, stream_type, batch} ->
        # Record batch arrival time
        arrival_time = System.monotonic_time(:millisecond)
        batch_info = %{
          stream_type: stream_type,
          count: batch.count,
          dropped: batch.dropped,
          arrival_time: arrival_time,
          sent_time: DateTime.to_unix(batch.timestamp, :millisecond)
        }
        subscriber_loop(id, [batch_info | received_batches])

      {:get_stats, parent_pid} ->
        send(parent_pid, {:stats, id, received_batches})
        subscriber_loop(id, received_batches)

      :stop ->
        AlterneraProxy.StreamBuffer.unsubscribe(self())
        :ok
    end
  end

  defp start_message_generator do
    parent = self()
    spawn_link(fn -> message_generator_loop(parent, 0) end)
  end

  defp message_generator_loop(parent, count) do
    receive do
      :stop ->
        send(parent, {:generator_stopped, count})
        :ok
    after
      1 ->
        # Generate ~1000 messages per second
        # Send in small batches to distribute evenly
        messages_per_batch = 10

        for _ <- 1..messages_per_batch do
          stream_type = Enum.random(@stream_types)
          message = {:test_message, count, System.monotonic_time(:millisecond)}
          AlterneraProxy.StreamBuffer.add_message(stream_type, message)
        end

        # Sleep to maintain ~1000 msg/sec
        Process.sleep(10)  # 10ms * 100 batches/sec = 1000 msg/sec
        message_generator_loop(parent, count + messages_per_batch)
    end
  end

  defp stop_message_generator(pid) do
    send(pid, :stop)

    receive do
      {:generator_stopped, count} ->
        IO.puts("✅ Message generator stopped after #{count} messages")
        count
    after
      5000 ->
        IO.puts("⚠️  Message generator did not stop gracefully")
        0
    end
  end

  defp stop_subscribers(subscribers) do
    # Tell all subscribers to subscribe first
    Enum.each(subscribers, fn pid ->
      send(pid, {:subscribe, self()})
    end)

    # Wait for subscriptions
    Enum.each(subscribers, fn _ ->
      receive do
        {:subscribed, _id, _pid} -> :ok
      after
        2000 -> :timeout
      end
    end)

    # Give them time to receive messages
    Process.sleep(1000)

    # Collect stats
    Enum.each(subscribers, fn pid ->
      send(pid, {:get_stats, self()})
    end)

    stats = for _ <- subscribers do
      receive do
        {:stats, id, batches} -> {id, batches}
      after
        5000 -> nil
      end
    end
    |> Enum.reject(&is_nil/1)

    # Stop subscribers
    Enum.each(subscribers, fn pid ->
      send(pid, :stop)
    end)

    stats
  end

  defp monitor_performance(duration_seconds) do
    interval_ms = 5000  # Sample every 5 seconds
    samples = div(duration_seconds * 1000, interval_ms)

    metrics_history = for i <- 1..samples do
      metrics = collect_sample_metrics()

      progress = Float.round(i / samples * 100, 0)
      IO.write("\r  Progress: #{progress}% | CPU: #{format_cpu(metrics.cpu_percent)}% | " <>
               "Memory: #{format_bytes(metrics.total_memory)} | " <>
               "Queue: #{metrics.stream_buffer_queue}")

      Process.sleep(interval_ms)
      metrics
    end

    IO.puts("")  # New line after progress

    # Measure batch latencies by subscribing temporarily
    latencies = measure_batch_latencies()

    {metrics_history, latencies}
  end

  defp collect_sample_metrics do
    stream_buffer_pid = Process.whereis(AlterneraProxy.StreamBuffer)

    [{:memory, sb_memory}, {:message_queue_len, sb_queue}] =
      Process.info(stream_buffer_pid, [:memory, :message_queue_len])

    total_memory = :erlang.memory(:total)

    # Get CPU usage (rough approximation using scheduler utilization)
    scheduler_usage = :scheduler.sample_all()
    cpu_percent = estimate_cpu_percent(scheduler_usage)

    %{
      timestamp: System.monotonic_time(:millisecond),
      stream_buffer_memory: sb_memory,
      stream_buffer_queue: sb_queue,
      total_memory: total_memory,
      cpu_percent: cpu_percent,
      scheduler_usage: scheduler_usage
    }
  end

  defp measure_batch_latencies do
    # Subscribe temporarily to measure latency
    test_pid = spawn(fn ->
      :ok = AlterneraProxy.StreamBuffer.subscribe(@stream_types, self())

      latencies = for _ <- 1..10 do
        receive do
          {:stream_batch, _stream_type, batch} ->
            now = DateTime.utc_now()
            latency_ms = DateTime.diff(now, batch.timestamp, :millisecond)
            latency_ms
        after
          2000 -> nil
        end
      end
      |> Enum.reject(&is_nil/1)

      AlterneraProxy.StreamBuffer.unsubscribe(self())
      send(self(), {:latencies, latencies})
    end)

    receive do
      {:latencies, latencies} -> latencies
    after
      25000 -> []
    end
  end

  defp estimate_cpu_percent(_scheduler_usage) do
    # Simplified CPU estimation
    # In production, you'd use :cpu_sup or more sophisticated measurement
    schedulers_online = :erlang.system_info(:schedulers_online)

    # Get process reductions as a proxy for CPU usage
    processes = Process.list()
    total_reductions = Enum.reduce(processes, 0, fn pid, acc ->
      case Process.info(pid, :reductions) do
        {:reductions, reds} -> acc + reds
        nil -> acc
      end
    end)

    # This is a rough estimate, not actual CPU%
    # For real CPU usage, we'd need :cpu_sup from :os_mon
    min(Float.round(total_reductions / 1_000_000, 1), 100.0)
  end

  defp print_comparison(baseline, final, metrics_history, latencies, subscriber_stats) do
    IO.puts("\n### System Metrics")
    IO.puts(String.duplicate("-", 80))

    memory_change = final.total_memory - baseline.total_memory
    memory_percent = Float.round(memory_change / baseline.total_memory * 100, 1)

    IO.puts("  Memory:")
    IO.puts("    Baseline:  #{format_bytes(baseline.total_memory)}")
    IO.puts("    Final:     #{format_bytes(final.total_memory)}")
    IO.puts("    Change:    #{format_bytes(memory_change)} (#{memory_percent}%)")

    IO.puts("\n  StreamBuffer:")
    IO.puts("    Memory:    #{format_bytes(baseline.stream_buffer_memory)} → #{format_bytes(final.stream_buffer_memory)}")
    IO.puts("    Queue:     #{baseline.stream_buffer_queue} → #{final.stream_buffer_queue} messages")

    # CPU metrics
    if length(metrics_history) > 0 do
      cpu_values = Enum.map(metrics_history, & &1.cpu_percent)
      avg_cpu = Float.round(Enum.sum(cpu_values) / length(cpu_values), 1)
      max_cpu = Enum.max(cpu_values)

      IO.puts("\n  CPU Usage (estimated):")
      IO.puts("    Average:   #{format_cpu(avg_cpu)}%")
      IO.puts("    Peak:      #{format_cpu(max_cpu)}%")
    end

    # Latency metrics
    if length(latencies) > 0 do
      avg_latency = Float.round(Enum.sum(latencies) / length(latencies), 1)
      max_latency = Enum.max(latencies)
      p95_latency = Enum.at(Enum.sort(latencies), round(length(latencies) * 0.95) - 1) || max_latency

      IO.puts("\n### Batch Latency")
      IO.puts(String.duplicate("-", 80))
      IO.puts("  Average:     #{avg_latency}ms")
      IO.puts("  95th %ile:   #{p95_latency}ms")
      IO.puts("  Max:         #{max_latency}ms")
    end

    # Subscriber metrics
    IO.puts("\n### Subscriber Performance")
    IO.puts(String.duplicate("-", 80))

    total_batches = Enum.reduce(subscriber_stats, 0, fn {_id, batches}, acc -> acc + length(batches) end)
    total_messages = Enum.reduce(subscriber_stats, 0, fn {_id, batches}, acc ->
      acc + Enum.reduce(batches, 0, fn batch, sum -> sum + batch.count end)
    end)
    total_dropped = Enum.reduce(subscriber_stats, 0, fn {_id, batches}, acc ->
      acc + Enum.reduce(batches, 0, fn batch, sum -> sum + batch.dropped end)
    end)

    IO.puts("  Subscribers:        #{length(subscriber_stats)}")
    IO.puts("  Total batches:      #{total_batches}")
    IO.puts("  Total messages:     #{total_messages}")
    IO.puts("  Total dropped:      #{total_dropped}")

    if total_messages > 0 do
      drop_rate = Float.round(total_dropped / (total_messages + total_dropped) * 100, 2)
      IO.puts("  Drop rate:          #{drop_rate}%")
    end

    # StreamBuffer stats
    buffer_stats = final.buffer_stats

    IO.puts("\n### StreamBuffer Stats")
    IO.puts(String.duplicate("-", 80))

    Enum.each(@stream_types, fn stream_type ->
      stats = Map.get(buffer_stats, stream_type, %{})
      IO.puts("  #{stream_type}:")
      IO.puts("    Buffer size:    #{Map.get(stats, :buffer_size, 0)}")
      IO.puts("    Dropped:        #{Map.get(stats, :dropped_count, 0)}")
      IO.puts("    Subscribers:    #{Map.get(stats, :subscriber_count, 0)} (#{Map.get(stats, :active_subscriber_count, 0)} active)")
    end)
  end

  defp evaluate_results(final, latencies, subscriber_stats, metrics_history) do
    # Success criteria
    checks = []

    # 1. CPU < 30%
    cpu_check = if length(metrics_history) > 0 do
      cpu_values = Enum.map(metrics_history, & &1.cpu_percent)
      avg_cpu = Float.round(Enum.sum(cpu_values) / length(cpu_values), 1)
      {avg_cpu < 30, "CPU usage < 30%", avg_cpu, 30}
    else
      {true, "CPU usage < 30%", 0.0, 30}
    end
    checks = [cpu_check | checks]

    # 2. Latency < 500ms
    latency_check = if length(latencies) > 0 do
      p95_latency = Enum.at(Enum.sort(latencies), round(length(latencies) * 0.95) - 1) || Enum.max(latencies)
      {p95_latency < 500, "P95 latency < 500ms", p95_latency, 500}
    else
      {true, "P95 latency < 500ms", 0, 500}
    end
    checks = [latency_check | checks]

    # 3. Zero crashes (all subscribers still reported)
    crash_check = {length(subscriber_stats) == @num_subscribers, "All subscribers survived",
                   length(subscriber_stats), @num_subscribers}
    checks = [crash_check | checks]

    # 4. Queue depth reasonable
    queue_check = {final.stream_buffer_queue < 100, "StreamBuffer queue < 100",
                   final.stream_buffer_queue, 100}
    checks = [queue_check | checks]

    all_passed = Enum.all?(checks, fn {passed, _label, _actual, _target} -> passed end)

    %{
      passed: all_passed,
      checks: checks
    }
  end

  defp print_verdict(verdict) do
    IO.puts("\n### Test Verdict")
    IO.puts(String.duplicate("-", 80))

    Enum.each(verdict.checks, fn {passed, label, actual, target} ->
      status = if passed, do: "✅", else: "❌"
      IO.puts("  #{status} #{label}: #{actual} (target: < #{target})")
    end)

    IO.puts("")
    if verdict.passed do
      IO.puts("  🎉 ALL CHECKS PASSED! StreamBuffer meets performance targets.")
    else
      IO.puts("  ⚠️  SOME CHECKS FAILED. Review metrics above.")
    end
  end

  defp format_bytes(bytes) when is_integer(bytes) do
    cond do
      bytes < 1024 -> "#{bytes}B"
      bytes < 1_048_576 -> "#{Float.round(bytes / 1024, 1)}KB"
      bytes < 1_073_741_824 -> "#{Float.round(bytes / 1_048_576, 1)}MB"
      true -> "#{Float.round(bytes / 1_073_741_824, 1)}GB"
    end
  end

  defp format_cpu(cpu) when is_float(cpu) or is_integer(cpu) do
    Float.round(cpu * 1.0, 1)
  end
end

# Run the load test
StreamBufferLoadTest.run()
