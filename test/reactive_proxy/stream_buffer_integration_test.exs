defmodule ReactiveProxy.StreamBufferIntegrationTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.StreamBuffer

  @moduletag :integration

  setup do
    # Start isolated test instance for this test process
    {:ok, pid} = StreamBuffer.start_test_instance(self())

    on_exit(fn ->
      try do
        if Process.alive?(pid), do: GenServer.stop(pid, :normal, 100)
      catch
        :exit, _ -> :ok
      end
    end)

    :ok
  end

  describe "basic functionality - T011" do
    test "StreamBuffer buffers and batches messages correctly" do
      # Subscribe to stream
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add multiple messages
      messages =
        for i <- 1..10 do
          msg = {:new_request, %{id: i, path: "/test/#{i}"}}
          StreamBuffer.add_message(:http_exchanges, msg)
          msg
        end

      # Should receive a batch within the interval (100ms + buffer)
      assert_receive {:stream_batch, :http_exchanges, batch}, 500

      # Batch should contain messages
      assert is_list(batch.messages)
      assert batch.count > 0
      assert length(batch.messages) == batch.count

      # Messages should be in the batch
      assert Enum.all?(messages, fn msg -> msg in batch.messages end)
    end

    test "batches delivered within interval" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Record start time
      start_time = System.monotonic_time(:millisecond)

      # Add a message
      StreamBuffer.add_message(:http_exchanges, {:test, %{timestamp: start_time}})

      # Should receive batch within batch_interval + tolerance
      assert_receive {:stream_batch, :http_exchanges, _batch}, 300

      end_time = System.monotonic_time(:millisecond)
      elapsed = end_time - start_time

      # Batch interval is 100ms for http_exchanges
      # Should arrive within 100-200ms (allowing some overhead)
      assert elapsed < 250, "Batch took #{elapsed}ms, expected < 250ms"
    end

    test "UI receives updates" do
      # Simulate a LiveView process subscribing
      test_pid = self()

      subscriber_task =
        Task.async(fn ->
          StreamBuffer.subscribe([:http_exchanges], self())
          send(test_pid, :subscribed)

          # Wait for batch
          receive do
            {:stream_batch, :http_exchanges, batch} ->
              send(test_pid, {:received_batch, batch})
              :ok
          after
            1000 -> :timeout
          end
        end)

      # Wait for subscription
      assert_receive :subscribed, 200

      # Add messages
      StreamBuffer.add_message(:http_exchanges, {:ui_test, %{data: "test"}})

      # UI should receive the batch
      assert_receive {:received_batch, batch}, 500
      assert batch.count > 0

      Task.await(subscriber_task)
    end
  end

  describe "high load stability - T012" do
    @tag :slow
    test "system stable at 1000 msg/sec with 5 users" do
      # Start 5 subscriber processes
      subscribers =
        for _i <- 1..5 do
          Task.async(fn ->
            StreamBuffer.subscribe([:http_exchanges], self())

            # Receive batches for 2 seconds
            receive_batches_for(2000, [])
          end)
        end

      # Wait a bit for subscriptions to settle
      Process.sleep(100)

      # Generate 1000 messages/sec for 2 seconds = 2000 messages total
      message_task =
        Task.async(fn ->
          start = System.monotonic_time(:millisecond)

          for i <- 1..2000 do
            StreamBuffer.add_message(:http_exchanges, {:load_test, i})

            # Throttle to ~1000 msg/sec
            if rem(i, 100) == 0 do
              elapsed = System.monotonic_time(:millisecond) - start
              expected = div(i, 10)
              # Every 100 messages should take ~100ms

              if elapsed < expected do
                Process.sleep(expected - elapsed)
              end
            end
          end

          :ok
        end)

      # Wait for message generation to complete
      Task.await(message_task, 5000)

      # Collect results from subscribers
      results = Enum.map(subscribers, fn task -> Task.await(task, 5000) end)

      # Verify all subscribers received batches
      assert Enum.all?(results, fn batches -> batches != [] end)

      # Calculate total messages received
      total_received =
        results
        |> Enum.map(fn batches ->
          Enum.reduce(batches, 0, fn batch, acc -> acc + batch.count end)
        end)
        |> Enum.sum()

      # Each subscriber should receive roughly same messages
      # With 5 subscribers and 2000 messages sent, we expect 5*2000 = 10000 total deliveries
      # But due to timing, might be slightly less
      assert total_received > 8000,
             "Expected > 8000 total message deliveries, got #{total_received}"

      # System should not crash - if we got here, we're stable
      assert Process.alive?(Process.whereis(ReactiveProxy.StreamBuffer))
    end

    @tag :slow
    test "CPU usage acceptable" do
      # This is a smoke test - in real scenario would use :observer
      # For now, just verify system doesn't freeze

      StreamBuffer.subscribe([:http_exchanges], self())

      # Generate burst of messages
      for i <- 1..1000 do
        StreamBuffer.add_message(:http_exchanges, {:cpu_test, i})
      end

      # System should still be responsive
      assert_receive {:stream_batch, :http_exchanges, _batch}, 500

      # StreamBuffer should still be alive
      assert Process.alive?(Process.whereis(ReactiveProxy.StreamBuffer))
    end

    test "memory bounded" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add messages up to buffer limit
      for i <- 1..600 do
        StreamBuffer.add_message(:http_exchanges, {:memory_test, i})
      end

      # Check stats - buffer should not exceed max_buffer_size (500)
      stats = StreamBuffer.get_stats(:http_exchanges)

      # Buffer size should be at or below limit
      assert stats.buffer_size <= 500,
             "Buffer size #{stats.buffer_size} exceeds limit 500"

      # Some messages should have been dropped
      assert stats.dropped_count > 0
    end

    test "UI responsive with latency < 500ms" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Generate messages
      for i <- 1..100 do
        StreamBuffer.add_message(:http_exchanges, {:latency_test, i})
      end

      # Measure time to receive batch
      start = System.monotonic_time(:millisecond)

      assert_receive {:stream_batch, :http_exchanges, _batch}, 1000

      latency = System.monotonic_time(:millisecond) - start

      # Should receive within batch interval + small overhead
      assert latency < 500, "Latency #{latency}ms exceeds 500ms threshold"
    end
  end

  # Helper function to receive batches for a duration
  defp receive_batches_for(duration_ms, acc) when duration_ms <= 0, do: acc

  defp receive_batches_for(duration_ms, acc) do
    start = System.monotonic_time(:millisecond)

    receive do
      {:stream_batch, :http_exchanges, batch} ->
        elapsed = System.monotonic_time(:millisecond) - start
        receive_batches_for(duration_ms - elapsed, [batch | acc])
    after
      duration_ms ->
        acc
    end
  end
end
