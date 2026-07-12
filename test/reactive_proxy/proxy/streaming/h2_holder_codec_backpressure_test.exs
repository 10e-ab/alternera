defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecBackpressureTest do
  @moduledoc """
  W2.3 — same-protocol (H2→H2) request-upload backpressure.

  When the upstream holder can't push a stream's request DATA (its upstream send
  window is exhausted) it emits `:flow_paused`. The codec must then WITHHOLD that
  stream's inbound WINDOW_UPDATE so the client's send window drains and it
  throttles the upload — instead of crediting on receipt and letting a fast
  uploader flood the holder's `pending_send` to the RST abort ceiling. The
  connection-level window keeps flowing (only the paused stream throttles), and
  `:flow_resumed` flushes the credit that accumulated while paused.

  Drives the private request-frame / holder-event handlers via the codec's
  `@doc false` test shims over a loopback socket — no live upstream required.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec

  @window_update 0x8
  # Above `H2FlowControl.window_update_to_send/2`'s threshold (½ the RFC default
  # window = 32,767) so a single DATA frame is enough to trigger a WINDOW_UPDATE.
  @flow_size 40_000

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

    # A bare same-protocol holder stream (sid 1): no bridge_translator, no
    # handle — the DATA arm runs the flow accounting (record_recv / withhold)
    # and then drops the payload, which is exactly the path under test.
    ref = make_ref()

    state =
      H2HolderCodec.test_init_state(codec_sock, tenant_id: nil, idle_timeout_ms: 60_000)

    state = %{
      state
      | streams: Map.put(state.streams, 1, %{ref: ref}),
        stream_by_ref: Map.put(state.stream_by_ref, ref, 1)
    }

    %{state: state, ref: ref, client: client}
  end

  test "unpaused stream credits its WINDOW_UPDATE on receipt", %{state: state, client: client} do
    _state = feed_data(state, 1)

    frames = drain_frames(client)
    assert {@window_update, 0} in frames, "connection-level WINDOW_UPDATE expected"
    assert {@window_update, 1} in frames, "stream-level WINDOW_UPDATE expected when not paused"
  end

  test "flow_paused withholds the stream WINDOW_UPDATE but keeps crediting the connection",
       %{state: state, ref: ref, client: client} do
    state = H2HolderCodec.test_handle_holder_stream_event(state, ref, :flow_paused)
    assert MapSet.member?(state.holder_flow_paused, 1)

    _state = feed_data(state, 1)

    frames = drain_frames(client)

    assert {@window_update, 0} in frames,
           "connection-level WINDOW_UPDATE must still flow while a single stream is paused"

    refute {@window_update, 1} in frames,
           "stream-level WINDOW_UPDATE must be withheld while the holder is flow-paused"
  end

  test "flow_resumed flushes the credit that accumulated while paused",
       %{state: state, ref: ref, client: client} do
    state = H2HolderCodec.test_handle_holder_stream_event(state, ref, :flow_paused)
    state = feed_data(state, 1)

    # Nothing credited to the stream yet.
    refute {@window_update, 1} in drain_frames(client)

    state = H2HolderCodec.test_handle_holder_stream_event(state, ref, :flow_resumed)
    refute MapSet.member?(state.holder_flow_paused, 1)

    assert {@window_update, 1} in drain_frames(client),
           "resume must flush the stream WINDOW_UPDATE withheld during the pause"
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
    H2HolderCodec.test_handle_inbound_frame(state, {:data, sid, false, <<>>, @flow_size})
  end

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
end
