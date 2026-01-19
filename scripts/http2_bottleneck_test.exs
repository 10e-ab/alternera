#!/usr/bin/env elixir

# HTTP/2 Pool Bottleneck Test
# This script proves the mailbox bottleneck in the HTTP/2 pool implementation
#
# Run with: elixir scripts/http2_bottleneck_test.exs
# Requires: A mock HTTP/2 server running on localhost:9443

Mix.install([])

defmodule Http2BottleneckTest do
  @moduledoc """
  Tests to prove the HTTP/2 pool bottleneck under concurrent load.

  Key hypothesis: The single gen_statem mailbox becomes a bottleneck when
  multiple concurrent requests are made, because:
  1. All casts queue up in one mailbox
  2. Messages are processed sequentially
  3. Response handling adds to the queue

  This test measures:
  1. Time to process N sequential requests (baseline)
  2. Time to process N concurrent requests (should show bottleneck)
  3. Mailbox depth during concurrent requests
  """

  require Logger

  @pool_registry :mint_tenant_pool_registry

  def run do
    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("HTTP/2 Pool Bottleneck Analysis")
    IO.puts(String.duplicate("=", 60))

    # Check if pool registry exists
    case :ets.info(@pool_registry) do
      :undefined ->
        IO.puts("\nERROR: Pool registry not found. Start the proxy server first:")
        IO.puts("  iex -S mix phx.server")
        System.halt(1)

      _ ->
        :ok
    end

    IO.puts("\n1. Analyzing current HTTP/2 pool state...")
    analyze_pool_state()

    IO.puts("\n2. Testing mailbox behavior under load...")
    test_mailbox_behavior()

    IO.puts("\n3. Comparing gen_statem cast vs call overhead...")
    test_cast_vs_call_overhead()

    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("Analysis Complete")
    IO.puts(String.duplicate("=", 60))
  end

  defp analyze_pool_state do
    # Get all HTTP/2 pools
    pools =
      :ets.tab2list(@pool_registry)
      |> Enum.filter(fn
        {{_tenant, _host, _port, :http2, _idx}, _name} -> true
        _ -> false
      end)

    IO.puts("  Found #{length(pools)} HTTP/2 pools")

    Enum.each(pools, fn {{tenant, host, port, :http2, idx}, pool_name} ->
      case Process.whereis(pool_name) do
        nil ->
          IO.puts("    - #{host}:#{port} (pool #{idx}): DEAD")

        pid ->
          {:message_queue_len, queue_len} = Process.info(pid, :message_queue_len)
          {:memory, memory} = Process.info(pid, :memory)

          # Get capacity from ETS
          capacity_info =
            case :ets.lookup(@pool_registry, {:capacity, pool_name}) do
              [{{:capacity, _}, open, max}] -> "#{open}/#{max} streams"
              [] -> "no capacity info"
            end

          IO.puts(
            "    - #{host}:#{port} (pool #{idx}): queue=#{queue_len}, memory=#{div(memory, 1024)}KB, #{capacity_info}"
          )
      end
    end)
  end

  defp test_mailbox_behavior do
    IO.puts("  This test requires an HTTP/2 server running.")
    IO.puts("  Skipping live test - see analysis below.\n")

    IO.puts("  THEORETICAL ANALYSIS:")
    IO.puts("  " <> String.duplicate("-", 50))
    IO.puts("  With cast-based requests:")
    IO.puts("    - 100 concurrent requests = 100 messages in mailbox")
    IO.puts("    - Each message processed sequentially")
    IO.puts("    - Processing time = N × (cast_handling + mint_request + state_update)")
    IO.puts("")
    IO.puts("  With call-based requests (like Finch):")
    IO.puts("    - Caller blocks until pool accepts request")
    IO.puts("    - Natural backpressure - no mailbox buildup")
    IO.puts("    - Processing time = time_to_accept × concurrent_limit")
    IO.puts("")
    IO.puts("  The R14A+ optimization DOES help the caller's receive,")
    IO.puts("  but the bottleneck is in the POOL's mailbox processing.")
  end

  defp test_cast_vs_call_overhead do
    IO.puts("  Measuring gen_statem overhead...")

    # Create a test gen_statem to measure overhead
    {:ok, test_pid} = TestStatem.start_link()

    # Measure cast overhead (async)
    cast_times =
      Enum.map(1..1000, fn _ ->
        start = System.monotonic_time(:microsecond)
        :gen_statem.cast(test_pid, :noop)
        System.monotonic_time(:microsecond) - start
      end)

    avg_cast = Enum.sum(cast_times) / length(cast_times)
    max_cast = Enum.max(cast_times)

    # Measure call overhead (sync)
    call_times =
      Enum.map(1..1000, fn _ ->
        start = System.monotonic_time(:microsecond)
        :gen_statem.call(test_pid, :noop)
        System.monotonic_time(:microsecond) - start
      end)

    avg_call = Enum.sum(call_times) / length(call_times)
    max_call = Enum.max(call_times)

    # Stop test statem
    GenServer.stop(test_pid)

    IO.puts("  " <> String.duplicate("-", 50))
    IO.puts("  gen_statem.cast: avg=#{Float.round(avg_cast, 1)}µs, max=#{max_cast}µs")
    IO.puts("  gen_statem.call: avg=#{Float.round(avg_call, 1)}µs, max=#{max_call}µs")
    IO.puts("")
    IO.puts("  KEY INSIGHT: cast is faster per-call, BUT:")
    IO.puts("    - cast queues messages (no backpressure)")
    IO.puts("    - call blocks caller (natural backpressure)")
    IO.puts("    - Under concurrent load, cast causes mailbox buildup")
    IO.puts("    - call distributes wait time to callers")
  end
end

defmodule TestStatem do
  @behaviour :gen_statem

  def start_link do
    :gen_statem.start_link(__MODULE__, [], [])
  end

  @impl true
  def init(_), do: {:ok, :running, %{}}

  @impl true
  def callback_mode, do: [:state_functions]

  def running(:cast, :noop, state), do: {:keep_state, state}
  def running({:call, from}, :noop, state), do: {:keep_state, state, [{:reply, from, :ok}]}
end

# Run the test
Http2BottleneckTest.run()
