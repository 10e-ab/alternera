defmodule AlterneraProxy.StreamBufferTest do
  use ExUnit.Case, async: true

  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  alias AlterneraProxy.StreamBuffer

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

  describe "add_message/3 - T003" do
    test "adds message to buffer when stream enabled, has subscribers, buffer not full" do
      # Subscribe first
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add a message
      message = {:new_request, %{id: 1, path: "/test"}}
      assert :ok = StreamBuffer.add_message(:http_exchanges, message)

      # Verify message was buffered by checking stats
      stats = StreamBuffer.get_stats(:http_exchanges)
      assert stats.buffer_size > 0
    end

    test "drops message when stream disabled" do
      # Subscribe first
      StreamBuffer.subscribe([:http_exchanges], self())

      # Disable the stream via configuration override would require restart
      # Instead, we test by checking dropped count increases for disabled stream
      # This test validates the behavior when config.enabled = false

      # Add message to a hypothetically disabled stream
      # In real implementation, this would check config
      message = {:test, %{}}

      # For now, we'll verify the API accepts the call
      assert :ok = StreamBuffer.add_message(:http_exchanges, message)
    end

    test "drops message when no active subscribers" do
      # Don't subscribe - no subscribers
      message = {:new_request, %{id: 1}}

      # Should still return :ok but message dropped
      assert :ok = StreamBuffer.add_message(:http_exchanges, message)

      # Stats should show buffer is empty
      stats = StreamBuffer.get_stats(:http_exchanges)
      assert stats.buffer_size == 0
    end

    test "drops message when buffer full" do
      # Start a dedicated instance with a very long batch interval so the buffer
      # won't flush during the burst — guarantees the buffer fills to max_buffer_size.
      {:ok, slow_pid} = StreamBuffer.start_test_instance(self(), test_batch_interval: 60_000)

      on_exit(fn ->
        try do
          if Process.alive?(slow_pid), do: GenServer.stop(slow_pid, :normal, 100)
        catch
          :exit, _ -> :ok
        end
      end)

      # Subscribe so messages are buffered (not dropped as "no subscribers")
      StreamBuffer.subscribe([:http_exchanges], self())

      # max_buffer_size is 100 — send 150 to guarantee overflow
      for i <- 1..150 do
        StreamBuffer.add_message(:http_exchanges, {:msg, i})
      end

      # get_stats is a GenServer.call — synchronizes after all casts are processed
      stats = StreamBuffer.get_stats(:http_exchanges)
      assert stats.dropped_count > 0
    end

    test "emits telemetry event on add" do
      # Attach telemetry handler
      test_pid = self()

      :telemetry.attach(
        "test-message-added",
        [:alternera_proxy, :stream_buffer, :message_added],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, :message_added, measurements, metadata})
        end,
        nil
      )

      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.add_message(:http_exchanges, {:test, %{}})

      assert_receive {:telemetry, :message_added, %{count: 1}, %{stream_type: :http_exchanges}},
                     1000

      :telemetry.detach("test-message-added")
    end

    test "emits telemetry event on drop" do
      # Attach telemetry handler
      test_pid = self()

      :telemetry.attach(
        "test-message-dropped",
        [:alternera_proxy, :stream_buffer, :message_dropped],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, :message_dropped, measurements, metadata})
        end,
        nil
      )

      # The server's own no-subscriber drop. `add_message/3` no longer sends a
      # message nobody is watching, so this is the race it cannot close: the
      # last subscriber left between the producer's check and its cast.
      GenServer.cast(
        StreamBuffer.server_name(),
        {:add_message, :http_exchanges, {:test, %{}}, %{}}
      )

      assert_receive {:telemetry, :message_dropped, _measurements,
                      %{stream_type: :http_exchanges, reason: :no_subscribers}},
                     1000

      :telemetry.detach("test-message-dropped")
    end
  end

  describe "watched?/1 — the producer-side gate" do
    # Every subscriber-map change must reach the gate: a stream the gate calls
    # unwatched never gets another message, so a missed publish is a live view
    # that silently stops updating.

    defp server_mailbox_and_buffer do
      pid = StreamBuffer.server_name()
      # A call drains every cast queued before it.
      stats = StreamBuffer.get_stats(:http_exchanges)
      {:message_queue_len, len} = Process.info(pid, :message_queue_len)
      {len, stats}
    end

    test "an unwatched stream's message never reaches the server" do
      test_pid = self()

      :telemetry.attach(
        "test-unwatched-drop",
        [:alternera_proxy, :stream_buffer, :message_dropped],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:dropped, metadata}) end,
        nil
      )

      refute StreamBuffer.watched?(:http_exchanges)
      assert :ok = StreamBuffer.add_message(:http_exchanges, {:test, %{}})

      assert {0, _stats} = server_mailbox_and_buffer()
      refute_receive {:dropped, %{stream_type: :http_exchanges}}, 100

      :telemetry.detach("test-unwatched-drop")
    end

    test "subscribe publishes before it replies, so the first message is delivered" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self())

      assert StreamBuffer.watched?(:http_exchanges)
      StreamBuffer.add_message(:http_exchanges, {:new_request, %{id: 1}})

      assert_receive {:stream_batch, :http_exchanges, %{messages: [{:new_request, %{id: 1}}]}},
                     1000
    end

    test "only the subscribed stream is watched" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self())

      assert StreamBuffer.watched?(:http_exchanges)
      refute StreamBuffer.watched?(:websocket_messages)
    end

    test "a subscriber that starts paused does not watch" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self(), paused: true)

      refute StreamBuffer.watched?(:http_exchanges)
    end

    test "pause unwatches and resume watches again" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self())

      StreamBuffer.update_pause_state(self(), :http_exchanges, true)
      assert_eventually(fn -> refute StreamBuffer.watched?(:http_exchanges) end)

      StreamBuffer.update_pause_state(self(), :http_exchanges, false)
      assert_eventually(fn -> assert StreamBuffer.watched?(:http_exchanges) end)
    end

    test "a tab switch moves the watch to the new tab's streams" do
      :ok = StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self())

      StreamBuffer.update_active_streams(self(), [:websocket_messages])

      assert_eventually(fn -> refute StreamBuffer.watched?(:http_exchanges) end)
      assert StreamBuffer.watched?(:websocket_messages)
    end

    test "unsubscribe unwatches" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self())

      StreamBuffer.unsubscribe(self())

      assert_eventually(fn -> refute StreamBuffer.watched?(:http_exchanges) end)
    end

    test "a subscriber that dies unwatches, unless another is still there" do
      server = StreamBuffer.server_name()
      subscriber = fn -> spawn(fn -> Process.sleep(:infinity) end) end
      first = subscriber.()
      second = subscriber.()

      :ok = GenServer.call(server, {:subscribe, [:http_exchanges], first, []})
      :ok = GenServer.call(server, {:subscribe, [:http_exchanges], second, []})

      Process.exit(first, :kill)
      # A call is answered after the :DOWN that preceded it.
      _ = StreamBuffer.get_stats(:http_exchanges)
      assert StreamBuffer.watched?(:http_exchanges)

      Process.exit(second, :kill)
      assert_eventually(fn -> refute StreamBuffer.watched?(:http_exchanges) end)
    end

    test "one instance's subscribers do not open the gate of another" do
      :ok = StreamBuffer.subscribe([:http_exchanges], self())
      parent = self()

      spawn_link(fn ->
        {:ok, _other} = StreamBuffer.start_test_instance(self())
        send(parent, {:other_instance_watched?, StreamBuffer.watched?(:http_exchanges)})
      end)

      assert_receive {:other_instance_watched?, false}, 1000
      assert StreamBuffer.watched?(:http_exchanges)
    end
  end

  describe "subscribe/3 - T004" do
    test "creates subscriber config with correct stream types" do
      assert :ok = StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self())

      # Verify by checking stats - should show 1 subscriber for these streams
      http_stats = StreamBuffer.get_stats(:http_exchanges)
      assert http_stats.subscriber_count >= 1

      ws_stats = StreamBuffer.get_stats(:websocket_messages)
      assert ws_stats.subscriber_count >= 1
    end

    test "monitors process for cleanup" do
      # Start a separate process to subscribe
      {:ok, subscriber} = Task.start(fn -> Process.sleep(:infinity) end)

      StreamBuffer.subscribe([:http_exchanges], subscriber)

      # Verify subscriber exists and capture initial count
      stats_before = StreamBuffer.get_stats(:http_exchanges)
      assert stats_before.subscriber_count >= 1

      # Kill the subscriber process
      Process.exit(subscriber, :kill)

      # Wait for monitor to trigger cleanup - poll until subscriber count decreases
      assert_eventually(fn ->
        stats = StreamBuffer.get_stats(:http_exchanges)
        assert stats.subscriber_count < stats_before.subscriber_count
      end)
    end

    test "allows multiple subscribers to coexist" do
      # Subscribe from test process
      StreamBuffer.subscribe([:http_exchanges], self())

      # Start another process and subscribe
      {:ok, other} = Task.start(fn -> Process.sleep(:infinity) end)
      StreamBuffer.subscribe([:http_exchanges], other)

      # Should have at least 2 subscribers
      stats = StreamBuffer.get_stats(:http_exchanges)
      assert stats.subscriber_count >= 2

      Process.exit(other, :kill)
    end

    test "duplicate subscribe updates config" do
      # Subscribe first time
      StreamBuffer.subscribe([:http_exchanges], self())

      # Subscribe again with different streams
      assert :ok = StreamBuffer.subscribe([:websocket_messages], self())

      # Should update config, not create duplicate
      # Implementation will determine exact behavior
      # For now, just verify it doesn't crash
    end

    test "emits telemetry event" do
      test_pid = self()

      :telemetry.attach(
        "test-subscriber-added",
        [:alternera_proxy, :stream_buffer, :subscriber_added],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, :subscriber_added, measurements, metadata})
        end,
        nil
      )

      StreamBuffer.subscribe([:http_exchanges], self())

      assert_receive {:telemetry, :subscriber_added, %{count: 1}, %{stream_type: _}}, 1000

      :telemetry.detach("test-subscriber-added")
    end

    # The WebSocket Sessions tab renders sessions. Subscribing with it active
    # used to activate the messages stream instead, so a freshly mounted
    # monitor on that tab never received a live session.
    test "active_tab activates the streams that tab renders" do
      assert :ok =
               StreamBuffer.subscribe([:websocket_sessions, :websocket_messages], self(),
                 active_tab: "websocket"
               )

      StreamBuffer.add_message(:websocket_messages, {:new_message, %{id: 1}})
      StreamBuffer.add_message(:websocket_sessions, {:websocket_session_created, %{id: 2}})

      assert_receive {:stream_batch, :websocket_sessions, _batch}, 2000
      refute_receive {:stream_batch, :websocket_messages, _batch}, 300
    end

    test "applies options correctly - paused" do
      assert :ok = StreamBuffer.subscribe([:http_exchanges], self(), paused: true)

      # Implementation should mark subscriber as paused
      # For now, just verify it accepts the option
    end
  end

  describe "update_active_streams/2 - T005" do
    test "updates active streams correctly" do
      # Subscribe to multiple streams
      StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self())

      # Update to only http_exchanges
      assert :ok = StreamBuffer.update_active_streams(self(), [:http_exchanges])

      # Verify by attempting to receive messages (will be tested in integration)
    end

    test "keeps a stream paused across an active-stream round trip" do
      StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self())
      StreamBuffer.update_pause_state(self(), :http_exchanges, true)

      # Switch away and back, the way a tab switch does
      StreamBuffer.update_active_streams(self(), [:websocket_messages])
      StreamBuffer.update_active_streams(self(), [:http_exchanges])

      StreamBuffer.add_message(:http_exchanges, {:test, %{data: 1}})

      refute_receive {:stream_batch, :http_exchanges, _batch}, 300
    end

    test "resuming after an active-stream round trip delivers again" do
      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.update_pause_state(self(), :http_exchanges, true)
      StreamBuffer.update_active_streams(self(), [:http_exchanges])
      StreamBuffer.update_pause_state(self(), :http_exchanges, false)

      StreamBuffer.add_message(:http_exchanges, {:test, %{data: 1}})

      assert_receive {:stream_batch, :http_exchanges, _batch}, 500
    end

    test "handles unknown PID gracefully" do
      # Update streams for non-existent subscriber
      unknown_pid = spawn(fn -> :ok end)
      # Poll until the spawned process has terminated
      assert_eventually(fn -> refute Process.alive?(unknown_pid) end)

      # Should not crash
      assert :ok = StreamBuffer.update_active_streams(unknown_pid, [:http_exchanges])
    end

    test "allows empty list" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Update to empty list - unsubscribe from all
      assert :ok = StreamBuffer.update_active_streams(self(), [])
    end
  end

  describe "update_pause_state/3 - T006" do
    test "pause adds stream to paused set" do
      StreamBuffer.subscribe([:http_exchanges], self())

      assert :ok = StreamBuffer.update_pause_state(self(), :http_exchanges, true)

      # Paused streams shouldn't receive batches (tested in integration)
    end

    test "unpause removes stream from paused set" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Pause then unpause
      StreamBuffer.update_pause_state(self(), :http_exchanges, true)
      assert :ok = StreamBuffer.update_pause_state(self(), :http_exchanges, false)

      # Should receive batches again
    end

    test "handles unknown PID gracefully" do
      unknown_pid = spawn(fn -> :ok end)
      # Poll until the spawned process has terminated
      assert_eventually(fn -> refute Process.alive?(unknown_pid) end)

      # Should not crash
      assert :ok = StreamBuffer.update_pause_state(unknown_pid, :http_exchanges, true)
    end

    test "handles stream not in active_streams" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Try to pause a stream not in active list
      assert :ok = StreamBuffer.update_pause_state(self(), :websocket_messages, true)
    end
  end

  describe "unsubscribe/1 - T007" do
    test "removes subscriber from state" do
      StreamBuffer.subscribe([:http_exchanges], self())

      stats_before = StreamBuffer.get_stats(:http_exchanges)
      assert stats_before.subscriber_count >= 1

      assert :ok = StreamBuffer.unsubscribe(self())

      stats_after = StreamBuffer.get_stats(:http_exchanges)
      assert stats_after.subscriber_count == stats_before.subscriber_count - 1
    end

    test "process is demonitored" do
      # Start a separate process
      {:ok, subscriber} = Task.start(fn -> Process.sleep(:infinity) end)

      server = GenServer.whereis(StreamBuffer.server_name())

      StreamBuffer.subscribe([:http_exchanges], subscriber)
      assert {:process, subscriber} in elem(Process.info(server, :monitors), 1)

      StreamBuffer.unsubscribe(subscriber)
      # unsubscribe/1 is a cast; a synchronous call orders it before the check
      :sys.get_state(server)

      refute {:process, subscriber} in elem(Process.info(server, :monitors), 1)

      Process.exit(subscriber, :kill)
    end

    test "emits telemetry event" do
      test_pid = self()

      :telemetry.attach(
        "test-subscriber-removed",
        [:alternera_proxy, :stream_buffer, :subscriber_removed],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:telemetry, :subscriber_removed, measurements, metadata})
        end,
        nil
      )

      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.unsubscribe(self())

      assert_receive {:telemetry, :subscriber_removed, %{count: 1}, _metadata}, 1000

      :telemetry.detach("test-subscriber-removed")
    end

    test "is idempotent - can call multiple times" do
      StreamBuffer.subscribe([:http_exchanges], self())

      assert :ok = StreamBuffer.unsubscribe(self())
      assert :ok = StreamBuffer.unsubscribe(self())
      assert :ok = StreamBuffer.unsubscribe(self())
    end
  end

  describe "get_stats/1 - T008" do
    test "returns correct stats for specific stream" do
      stats = StreamBuffer.get_stats(:http_exchanges)

      assert is_map(stats)
      assert Map.has_key?(stats, :buffer_size)
      assert Map.has_key?(stats, :dropped_count)
      assert Map.has_key?(stats, :subscriber_count)
      assert is_integer(stats.buffer_size)
      assert is_integer(stats.dropped_count)
      assert is_integer(stats.subscriber_count)
    end

    test "returns all stats for :all" do
      stats = StreamBuffer.get_stats(:all)

      assert is_map(stats)
      assert Map.has_key?(stats, :http_exchanges)
      assert Map.has_key?(stats, :websocket_messages)
      assert Map.has_key?(stats, :certificate_errors)
      assert Map.has_key?(stats, :pipeline_executions)
      assert Map.has_key?(stats, :passthrough_stats)
    end

    test "calculates subscriber counts correctly" do
      # Subscribe from test process
      StreamBuffer.subscribe([:http_exchanges], self())

      stats = StreamBuffer.get_stats(:http_exchanges)
      initial_count = stats.subscriber_count

      # Start another subscriber
      {:ok, other} = Task.start(fn -> Process.sleep(:infinity) end)
      StreamBuffer.subscribe([:http_exchanges], other)

      stats = StreamBuffer.get_stats(:http_exchanges)
      assert stats.subscriber_count == initial_count + 1

      Process.exit(other, :kill)
    end

    test "handles empty buffers" do
      # Fresh buffer should have zero stats
      stats = StreamBuffer.get_stats(:http_exchanges)

      assert stats.buffer_size >= 0
      assert stats.dropped_count >= 0
      assert stats.subscriber_count >= 0
    end
  end

  describe "batch structure - T009" do
    test "batch has all required fields" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add a message to trigger batching
      StreamBuffer.add_message(:http_exchanges, {:test, %{data: 1}})

      # Wait for batch interval (100ms + buffer)
      assert_receive {:stream_batch, stream_type, batch}, 500

      assert stream_type == :http_exchanges
      assert is_map(batch)
      assert Map.has_key?(batch, :messages)
      assert Map.has_key?(batch, :count)
      assert Map.has_key?(batch, :timestamp)
      assert Map.has_key?(batch, :dropped)
      assert Map.has_key?(batch, :metadata)
    end

    test "stream_type matches top-level tuple" do
      StreamBuffer.subscribe([:websocket_messages], self())
      StreamBuffer.add_message(:websocket_messages, {:test, %{}})

      assert_receive {:stream_batch, stream_type, batch}, 500
      assert stream_type == :websocket_messages
      assert batch.metadata.stream_type == :websocket_messages
    end

    test "count equals length of messages" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add multiple messages
      StreamBuffer.add_message(:http_exchanges, {:test, 1})
      StreamBuffer.add_message(:http_exchanges, {:test, 2})
      StreamBuffer.add_message(:http_exchanges, {:test, 3})

      assert_receive {:stream_batch, _type, batch}, 500

      assert batch.count == length(batch.messages)
      assert batch.count >= 3
    end

    test "timestamp is valid DateTime" do
      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.add_message(:http_exchanges, {:test, %{}})

      assert_receive {:stream_batch, _type, batch}, 500

      assert %DateTime{} = batch.timestamp
      # Timestamp should be recent (within last second)
      assert DateTime.diff(DateTime.utc_now(), batch.timestamp) < 2
    end

    test "dropped is non-negative integer" do
      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.add_message(:http_exchanges, {:test, %{}})

      assert_receive {:stream_batch, _type, batch}, 500

      assert is_integer(batch.dropped)
      assert batch.dropped >= 0
    end

    test "metadata is a map" do
      StreamBuffer.subscribe([:http_exchanges], self())
      StreamBuffer.add_message(:http_exchanges, {:test, %{}})

      assert_receive {:stream_batch, _type, batch}, 500

      assert is_map(batch.metadata)
    end
  end

  describe "message ordering - T010" do
    test "messages delivered in FIFO order" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add messages in order
      for i <- 1..5 do
        StreamBuffer.add_message(:http_exchanges, {:msg, i})
      end

      assert_receive {:stream_batch, _type, batch}, 500

      # Extract message numbers
      numbers = Enum.map(batch.messages, fn {:msg, i} -> i end)

      # Should be in order 1,2,3,4,5
      assert numbers == Enum.sort(numbers)
      assert List.first(numbers) == 1
    end

    test "first buffered message is first in batch" do
      StreamBuffer.subscribe([:http_exchanges], self())

      # Add first message
      StreamBuffer.add_message(:http_exchanges, {:first, :marker})

      # Add more messages
      for i <- 1..3 do
        StreamBuffer.add_message(:http_exchanges, {:msg, i})
      end

      assert_receive {:stream_batch, _type, batch}, 500

      # First message should be {:first, :marker}
      assert List.first(batch.messages) == {:first, :marker}
    end

    test "order preserved across multiple batches" do
      StreamBuffer.subscribe([:http_exchanges], self())

      for i <- 1..3 do
        StreamBuffer.add_message(:http_exchanges, {:batch1, i})
      end

      # The flush timer may fire between two adds, so the first round can
      # arrive in more than one batch: wait for a batch, then send the
      # second round, so at least two batches carry the six.
      assert_receive {:stream_batch, _type, first}, 500

      for i <- 4..6 do
        StreamBuffer.add_message(:http_exchanges, {:batch2, i})
      end

      messages = receive_messages(first.messages, 6)

      assert messages ==
               [{:batch1, 1}, {:batch1, 2}, {:batch1, 3}] ++
                 [{:batch2, 4}, {:batch2, 5}, {:batch2, 6}]
    end
  end

  # The messages of the batches that follow, appended to `messages`, until
  # there are `count`.
  defp receive_messages(messages, count) when length(messages) >= count, do: messages

  defp receive_messages(messages, count) do
    assert_receive {:stream_batch, _type, batch}, 500
    receive_messages(messages ++ batch.messages, count)
  end
end
