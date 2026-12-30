defmodule Alternera.Proxy.Streaming.H2HolderCodecBackpressureTest do
  @moduledoc """
  Same-protocol (H2→H2) request-upload backpressure.

  The codec casts a stream's request DATA to the upstream holder and holds the
  STREAM's WINDOW_UPDATE until the holder reports the bytes written to the
  upstream socket (`{:data_sent, n}`). The client's upload rate is thereby
  chained to what the upstream takes — whether the upstream throttles with H2
  windows (the bytes sit in the holder's `pending`) or by not reading its TCP
  socket (the holder blocks in `send` and the casts sit in its mailbox, where
  no cap inside the holder can see them). The connection-level window is
  credited on receipt, so the client's other streams keep flowing.

  Drives the private request-frame / holder-event handlers via the codec's
  `@doc false` test shims over a loopback socket — no live upstream required.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H2FlowControl
  alias Alternera.Proxy.Streaming.H2HolderCodec
  alias Alternera.Proxy.Streaming.Recording.Accumulator

  @window_update 0x8
  # Above `H2FlowControl.window_update_to_send/2`'s threshold (a thirty-second
  # of the 4 MiB windows the codec gives a client = 131,072) so a single DATA
  # frame is enough to trigger a WINDOW_UPDATE.
  @payload :binary.copy(<<0>>, 140_000)

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {:codec_sock, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    codec_sock =
      receive do
        {:codec_sock, s} -> s
      after
        1_000 -> flunk("no accept")
      end

    on_exit(fn ->
      :gen_tcp.close(client)
      :gen_tcp.close(codec_sock)
    end)

    # A same-protocol holder stream (sid 1). The handle points at the test
    # process, so the codec's `send_data_async` casts land in our mailbox.
    ref = make_ref()
    handle = %{holder: self(), upstream_stream_id: 1, ref: ref}

    state =
      H2HolderCodec.test_init_state(codec_sock, tenant_id: nil, idle_timeout_ms: 60_000)

    state = %{
      state
      | streams: Map.put(state.streams, 1, %{ref: ref, handle: handle, rec: %Accumulator{}}),
        stream_by_ref: Map.put(state.stream_by_ref, ref, 1)
    }

    %{state: state, ref: ref, client: client}
  end

  test "DATA is cast to the holder; only the connection is credited on receipt",
       %{state: state, client: client} do
    _state = feed_data(state, 1)

    assert_received {:"$gen_cast", {:send_data_async, 1, @payload, false}}

    frames = drain_frames(client)

    assert {@window_update, 0} in frames,
           "connection-level WINDOW_UPDATE must flow on receipt"

    refute {@window_update, 1} in frames,
           "stream-level WINDOW_UPDATE must wait for the holder's {:data_sent, _}"
  end

  test "{:data_sent, n} credits the stream with what the holder wrote",
       %{state: state, ref: ref, client: client} do
    state = feed_data(state, 1)
    refute {@window_update, 1} in drain_frames(client)

    state =
      H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data_sent, byte_size(@payload)})

    assert [{@window_update, 1, increment}] = drain_window_updates(client)
    assert increment == byte_size(@payload)
    assert state.streams[1].held_bytes == 0
  end

  test "a report larger than what is held credits no more than was held",
       %{state: state, ref: ref, client: client} do
    state = feed_data(state, 1)
    _ = drain_frames(client)

    state = H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data_sent, 1_000_000})

    assert [{@window_update, 1, increment}] = drain_window_updates(client)
    assert increment == byte_size(@payload)
    assert state.streams[1].held_bytes == 0
  end

  test "bytes credited while they were buffered for inspection are not credited again",
       %{state: state, ref: ref, client: client} do
    prefix = 150_000
    state = put_in(state.streams[1][:precredited_bytes], prefix)
    state = feed_data(state, 1)
    _ = drain_frames(client)

    # The holder reports the prefix first: nothing to release.
    state = H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data_sent, prefix})
    assert drain_window_updates(client) == []
    assert state.streams[1].held_bytes == byte_size(@payload)

    _state =
      H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data_sent, byte_size(@payload)})

    assert [{@window_update, 1, increment}] = drain_window_updates(client)
    assert increment == byte_size(@payload)
  end

  test "padding never reaches the holder, so it is credited on receipt",
       %{state: state, client: client} do
    padded = byte_size(@payload) + 140_000

    _state =
      H2HolderCodec.test_handle_inbound_frame(state, {:data, 1, false, @payload, padded})

    assert [{@window_update, 0, ^padded}, {@window_update, 1, 140_000}] =
             drain_window_updates(client)
  end

  test "a stream the codec consumes itself is credited on receipt",
       %{state: state, client: client} do
    state = put_in(state.streams[1][:mock_served?], true)
    _state = feed_data(state, 1)

    frames = drain_frames(client)
    assert {@window_update, 0} in frames
    assert {@window_update, 1} in frames
  end

  describe "response DATA of one upstream read for several streams" do
    setup %{state: state} do
      # A second holder stream, and send windows towards the client for both.
      ref2 = make_ref()
      handle2 = %{holder: self(), upstream_stream_id: 3, ref: ref2}

      flow =
        Enum.reduce([1, 3], state.flow, fn sid, flow ->
          {:ok, flow} =
            H2FlowControl.apply_window_update(flow, sid, 65_535)

          flow
        end)

      state = %{
        state
        | flow: flow,
          streams: Map.put(state.streams, 3, %{ref: ref2, handle: handle2, rec: %Accumulator{}}),
          stream_by_ref: Map.put(state.stream_by_ref, ref2, 3)
      }

      %{state: state, ref2: ref2}
    end

    test "goes to the client in order and is acked to the holder in one cast",
         %{state: state, ref: ref, ref2: ref2, client: client} do
      state =
        H2HolderCodec.test_handle_holder_streams(state, [
          {ref, {:data, "first", false}},
          {ref2, {:data, "second", false}}
        ])

      assert state.cork == nil
      assert state.cork_acks == %{}

      {:ok, bytes} = :gen_tcp.recv(client, 0, 1_000)

      assert bytes ==
               <<5::24, 0, 0, 0::1, 1::31, "first", 6::24, 0, 0, 0::1, 3::31, "second">>

      assert_received {:"$gen_cast", {:ack_recv_many, acks}}
      assert Enum.sort(acks) == [{1, 5}, {3, 6}]
      refute_received {:"$gen_cast", {:ack_recv, _, _}}
    end

    test "waits for the upstream events behind it and goes out in one write",
         %{state: state, ref: ref, ref2: ref2, client: client} do
      send(self(), {:h2_stream, ref, {:data, "first", false}})
      send(self(), {:h2_stream, ref2, {:data, "second", false}})
      before = writes(state)

      state = state |> H2HolderCodec.test_step() |> H2HolderCodec.test_step()
      assert writes(state) == before
      refute_received {:"$gen_cast", _}

      # No message waits: the write, and then the acks.
      state = H2HolderCodec.test_step(state)
      assert state.cork == nil
      assert writes(state) == before + 1

      assert {:ok, <<5::24, 0, 0, 1::32, "first", 6::24, 0, 0, 3::32, "second">>} =
               :gen_tcp.recv(client, 0, 1_000)

      assert_received {:"$gen_cast", {:ack_recv_many, acks}}
      assert Enum.sort(acks) == [{1, 5}, {3, 6}]
    end

    test "is written before any other message is handled",
         %{state: state, ref: ref, client: client} do
      send(self(), {:h2_stream, ref, {:data, "ready", false}})
      send(self(), {:tcp, state.inbound_socket, ping("waiting!")})

      state = H2HolderCodec.test_step(state)
      before = writes(state)
      state = H2HolderCodec.test_step(state)

      # The response, then the PING's own answer.
      assert writes(state) == before + 2

      assert {:ok, <<5::24, 0, 0, 1::32, "ready", 8::24, 6, 1, 0::32, "waiting!">>} =
               :gen_tcp.recv(client, 31, 1_000)
    end

    test "passes 64 KiB in no write", %{state: state, ref: ref, ref2: ref2, client: client} do
      bytes = :binary.copy("x", 40_000)
      send(self(), {:h2_stream, ref, {:data, bytes, false}})
      send(self(), {:h2_stream, ref2, {:data, bytes, false}})
      state = put_in(state.flow.connection_send, 1_000_000)
      before = writes(state)

      state = state |> H2HolderCodec.test_step() |> H2HolderCodec.test_step()
      assert writes(state) > before
      state = H2HolderCodec.test_step(state)
      assert state.cork == nil

      {:ok, received} = :gen_tcp.recv(client, 80_000, 1_000)
      assert byte_size(received) == 80_000
    end

    test "waits for no more than 64 upstream events that send nothing",
         %{state: state, ref: ref} do
      send(self(), {:h2_stream, ref, {:data, "ready", false}})
      for _ <- 1..100, do: send(self(), {:h2_stream, ref, :flow_paused})
      before = writes(state)

      state = Enum.reduce(1..63, state, fn _, state -> H2HolderCodec.test_step(state) end)
      assert writes(state) == before

      state = H2HolderCodec.test_step(state)
      assert writes(state) == before + 1
    end

    test "is written before a phase the loop waits for",
         %{state: state, ref: ref, client: client} do
      send(self(), {:h2_stream, ref, {:data, "ready", false}})
      state = H2HolderCodec.test_step(state)
      # As many phases pending as may be: the next one is waited for.
      pending = Map.new(1..32, &{make_ref(), 100 + &1})
      state = %{state | phase_monitors: pending}

      # The phase itself reads what the client has got by then.
      {state, seen} =
        H2HolderCodec.test_start_phase(
          state,
          3,
          fn -> :gen_tcp.recv(client, 14, 1_000) end,
          fn state, outcome -> {state, outcome} end
        )

      assert seen == {:ok, {:ok, <<5::24, 0, 0, 1::32, "ready">>}}
      # Still in, for what the event goes on to send.
      assert state.cork == []
    end

    test "is written when a later event crashes its handler",
         %{state: state, ref: ref, ref2: ref2, client: client} do
      send(self(), {:h2_stream, ref, {:data, "ready", false}})
      send(self(), {:h2_stream, ref2, {:data, :no_binary, false}})

      _state = state |> H2HolderCodec.test_step() |> H2HolderCodec.test_step()

      assert {:ok, <<5::24, 0, 0, 1::32, "ready">>} = :gen_tcp.recv(client, 0, 1_000)
      assert_received {:"$gen_cast", {:ack_recv_many, [{1, 5}]}}
    end

    test "is not written twice when the handler wrote before it crashed",
         %{state: state, ref: ref, ref2: ref2, client: client} do
      state = put_in(state.flow.connection_send, 1_000_000)
      bytes = :binary.copy("x", 40_000)
      send(self(), {:h2_stream, ref, {:data, "ready", false}})

      send(
        self(),
        {:h2_streams,
         [
           {ref, {:data, bytes, false}},
           {ref2, {:data, bytes, false}},
           {ref2, {:data, :no_binary, false}}
         ]}
      )

      _state = state |> H2HolderCodec.test_step() |> H2HolderCodec.test_step()

      # "ready" and the first 40,000 bytes (three frames), once.
      assert {:ok, <<5::24, 0, 0, 1::32, "ready", _rest::binary>>} =
               :gen_tcp.recv(client, 14 + 40_000 + 3 * 9, 1_000)

      assert {:error, :timeout} = :gen_tcp.recv(client, 0, 100)
    end

    test "is not written to a client that has closed the connection",
         %{state: state, ref: ref} do
      Alternera.LogLevelHelpers.raise_module_level(H2HolderCodec, :warning)
      send(self(), {:h2_stream, ref, {:data, "too late", false}})
      # In this order: closing takes the socket's own message out of the mailbox.
      :gen_tcp.close(state.inbound_socket)
      send(self(), {:tcp_closed, state.inbound_socket})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          state = state |> H2HolderCodec.test_step() |> H2HolderCodec.test_step()
          refute state.open?
          assert state.cork == nil
        end)

      refute log =~ "inbound send failed"
    end

    test "one event alone is written and acked as ever", %{state: state, ref: ref, client: client} do
      _state = H2HolderCodec.test_handle_holder_stream_event(state, ref, {:data, "alone", false})

      assert {:ok, <<5::24, 0, 0, 0::1, 1::31, "alone">>} = :gen_tcp.recv(client, 0, 1_000)
      assert_received {:"$gen_cast", {:ack_recv, 1, 5}}
    end

    test "a piece larger than one write arrives whole", %{state: state, ref: ref, client: client} do
      # 200,000 bytes within a 1 MiB window: four writes of at most 64 KiB.
      {:ok, flow} =
        H2FlowControl.apply_window_update(state.flow, 0, 1_000_000)

      {:ok, flow} =
        H2FlowControl.apply_window_update(flow, 1, 1_000_000)

      body = :crypto.strong_rand_bytes(200_000)

      _state =
        H2HolderCodec.test_handle_holder_stream_event(
          %{state | flow: flow},
          ref,
          {:data, body, false}
        )

      assert client |> recv_data_payload(200_000, <<>>, <<>>) == body
      acked = collect_acks(0)
      assert acked == 200_000
    end
  end

  describe "merge_data_frames/2" do
    test "joins consecutive DATA frames of one stream, END_STREAM closing the run" do
      frames = [
        {:data, 1, false, "ab", 2},
        {:data, 1, false, "cd", 2},
        {:data, 1, true, "ef", 2},
        {:data, 3, false, "x", 1}
      ]

      assert H2HolderCodec.test_merge_data_frames(frames) == [
               {:data, 1, true, "abcdef", 6},
               {:data, 3, false, "x", 1}
             ]
    end

    test "joins padded frames, adding their flow sizes; an empty frame or another frame of the stream closes the run" do
      frames = [
        {:data, 1, false, "ab", 2},
        # Padded: flow size past the payload.
        {:data, 1, false, "cd", 10},
        {:data, 1, false, "", 0},
        {:data, 1, false, "ef", 2},
        {:window_update, 1, 100},
        {:data, 1, false, "gh", 2},
        {:data, 3, false, "ij", 2}
      ]

      assert H2HolderCodec.test_merge_data_frames(frames) == [
               {:data, 1, false, "abcd", 12},
               {:data, 1, false, "", 0},
               {:data, 1, false, "ef", 2},
               {:window_update, 1, 100},
               {:data, 1, false, "gh", 2},
               {:data, 3, false, "ij", 2}
             ]
    end

    # One-byte frames alternated between two streams used to stay one frame
    # each: every one a message to the bridge translator, a cast to the
    # holder or an entry in a pending decision's queue.
    test "joins a stream's frames across a read when other streams' frames come between" do
      frames =
        for n <- 1..2_000 do
          if rem(n, 2) == 1,
            do: {:data, 1, false, "a", 1},
            else: {:data, 3, false, "b", 2}
        end

      frames = frames ++ [{:data, 3, true, "c", 1}]

      assert H2HolderCodec.test_merge_data_frames(frames) == [
               {:data, 1, false, :binary.copy("a", 1_000), 1_000},
               {:data, 3, true, :binary.copy("b", 1_000) <> "c", 2_001}
             ]
    end

    test "a frame for the connection, or the stream's own HEADERS, closes the runs" do
      frames = [
        {:data, 1, false, "a", 1},
        {:data, 3, false, "b", 1},
        {:ping, false, <<0::64>>},
        {:data, 1, false, "c", 1},
        {:data, 3, false, "d", 1},
        {:headers, 3, true, true, <<>>},
        {:data, 1, false, "e", 1},
        {:data, 3, false, "f", 1}
      ]

      assert H2HolderCodec.test_merge_data_frames(frames) == [
               {:data, 1, false, "a", 1},
               {:data, 3, false, "b", 1},
               {:ping, false, <<0::64>>},
               {:data, 1, false, "ce", 2},
               {:data, 3, false, "d", 1},
               {:headers, 3, true, true, <<>>},
               {:data, 3, false, "f", 1}
             ]
    end

    test "stops a joined frame at 64 KiB" do
      chunk = :binary.copy(<<0>>, 16_384)
      frames = for _ <- 1..6, do: {:data, 1, false, chunk, 16_384}

      assert [{:data, 1, false, first, 65_536}, {:data, 1, false, second, 32_768}] =
               H2HolderCodec.test_merge_data_frames(frames)

      assert byte_size(first) == 65_536 and byte_size(second) == 32_768
    end
  end

  # Each WINDOW_UPDATE for a stream whose decision ran used to be queued as
  # an entry of its own, with no count and no sum: a client could grow the
  # queue by one cell a frame for as long as the decision took.
  describe "WINDOW_UPDATE while a stream's decision is pending" do
    setup %{state: state} do
      task = spawn(fn -> Process.sleep(:infinity) end)

      pending = %{
        pid: task,
        token: make_ref(),
        timer: Process.send_after(self(), :never, 60_000),
        monitor: Process.monitor(task),
        queue: [],
        bytes: 0
      }

      entry = Map.put(state.streams[1], :pending_decision, pending)
      %{state: %{state | streams: Map.put(state.streams, 1, entry)}}
    end

    test "the increments add up to one credit, and the queue does not grow", %{state: state} do
      state =
        Enum.reduce(1..10_000, state, fn _, state ->
          H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 1, 1})
        end)

      pending = state.streams[1].pending_decision
      assert pending.queue == []
      assert pending.window_credit == 10_000
    end

    test "a credit past 2^31-1 resets the stream with FLOW_CONTROL_ERROR",
         %{state: state, client: client} do
      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 1, 2_000_000_000})
      assert Map.has_key?(state.streams, 1)

      state = H2HolderCodec.test_handle_inbound_frame(state, {:window_update, 1, 200_000_000})
      refute Map.has_key?(state.streams, 1)
      assert state.open?
      assert {0x3, 1} in drain_frames(client)
    end
  end

  # The payload of the DATA frames the client is sent, until `want` bytes.
  defp recv_data_payload(_client, want, _buf, acc) when byte_size(acc) >= want, do: acc

  defp recv_data_payload(client, want, buf, acc) do
    case buf do
      <<len::24, 0, _flags, _::1, _sid::31, payload::binary-size(len), rest::binary>> ->
        recv_data_payload(client, want, rest, acc <> payload)

      _ ->
        {:ok, more} = :gen_tcp.recv(client, 0, 1_000)
        recv_data_payload(client, want, buf <> more, acc)
    end
  end

  defp collect_acks(total) do
    receive do
      {:"$gen_cast", {:ack_recv, 1, n}} -> collect_acks(total + n)
    after
      0 -> total
    end
  end

  # ── Adaptive-budget SETTINGS re-advertisement (StreamBudget governor) ──────

  describe "apply_stream_budget_update/2 (adaptive MAX_CONCURRENT_STREAMS)" do
    test "a budget update below the configured ceiling re-advertises a lower limit",
         %{state: state, client: client} do
      ceiling = state.inbound_max_streams
      assert ceiling > 5, "test assumes the default inbound ceiling is > 5"

      state = H2HolderCodec.test_apply_stream_budget_update(state, 5)

      assert state.advertised_max_streams == 5
      assert 5 in drain_max_streams(client), "expected a SETTINGS frame lowering the limit to 5"
    end

    test "the codec starts BELOW the ceiling (conservative initial), not at it",
         %{state: state} do
      assert state.advertised_max_streams < state.inbound_max_streams,
             "initial advertised MAX_CONCURRENT_STREAMS must start below the ceiling (start-low)"
    end

    test "an update above the ceiling is capped at the ceiling (growth stops there)",
         %{state: state, client: client} do
      ceiling = state.inbound_max_streams

      state = H2HolderCodec.test_apply_stream_budget_update(state, ceiling + 1000)

      assert state.advertised_max_streams == ceiling
      assert ceiling in drain_max_streams(client), "growth to the ceiling should re-advertise it"
    end

    test "a redundant update at the current value sends no new SETTINGS",
         %{state: state, client: client} do
      state = H2HolderCodec.test_apply_stream_budget_update(state, 7)
      assert 7 in drain_max_streams(client)

      _state = H2HolderCodec.test_apply_stream_budget_update(state, 7)
      assert drain_max_streams(client) == []
    end

    test "lowering then restoring re-advertises each time", %{state: state, client: client} do
      ceiling = state.inbound_max_streams

      state = H2HolderCodec.test_apply_stream_budget_update(state, 3)
      assert 3 in drain_max_streams(client)

      state = H2HolderCodec.test_apply_stream_budget_update(state, ceiling)
      assert ceiling in drain_max_streams(client)
      assert state.advertised_max_streams == ceiling
    end
  end

  defp feed_data(state, sid) do
    H2HolderCodec.test_handle_inbound_frame(
      state,
      {:data, sid, false, @payload, byte_size(@payload)}
    )
  end

  # Every WINDOW_UPDATE the codec wrote, as `{type, sid, increment}`.
  defp drain_window_updates(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, bytes} -> drain_window_updates(sock, acc <> bytes)
      {:error, _} -> parse_window_updates(acc)
    end
  end

  defp parse_window_updates(
         <<4::24, @window_update::8, _flags::8, _r::1, sid::31, _::1, inc::31, rest::binary>>
       ),
       do: [{@window_update, sid, inc} | parse_window_updates(rest)]

  defp parse_window_updates(<<len::24, _type::8, _flags::8, _r::1, _sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<_payload::binary-size(^len), tail::binary>> = rest
    parse_window_updates(tail)
  end

  defp parse_window_updates(_), do: []

  # Read the SETTINGS frames the codec wrote and return every advertised
  # MAX_CONCURRENT_STREAMS (id 0x3) value.
  defp drain_max_streams(sock, acc \\ []) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, data} -> drain_max_streams(sock, [acc, data])
      {:error, _} -> parse_max_streams(IO.iodata_to_binary(acc))
    end
  end

  defp parse_max_streams(<<len::24, type::8, _flags::8, _r::1, _sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest
    vals = if type == 0x4, do: settings_id_values(payload, 0x3), else: []
    vals ++ parse_max_streams(tail)
  end

  defp parse_max_streams(_), do: []

  defp settings_id_values(<<id::16, val::32, rest::binary>>, want) do
    tail = settings_id_values(rest, want)
    if id == want, do: [val | tail], else: tail
  end

  defp settings_id_values(_, _), do: []

  # Read whatever frames the codec wrote to the inbound socket, parse to
  # {type, stream_id} pairs. Only WINDOW_UPDATE frames are emitted on this path.
  defp drain_frames(sock, acc \\ []) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, data} -> drain_frames(sock, [acc, data])
      {:error, _} -> parse_frames(IO.iodata_to_binary(acc))
    end
  end

  defp parse_frames(<<len::24, type::8, _flags::8, _r::1, sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<_payload::binary-size(^len), tail::binary>> = rest
    [{type, sid} | parse_frames(tail)]
  end

  defp parse_frames(_), do: []

  defp writes(state) do
    {:ok, [send_cnt: count]} = :inet.getstat(state.inbound_socket, [:send_cnt])
    count
  end

  defp ping(payload), do: <<8::24, 6, 0, 0::32, payload::binary>>
end
