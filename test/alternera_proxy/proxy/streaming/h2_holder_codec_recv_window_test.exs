defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecRecvWindowTest do
  @moduledoc """
  The receive windows `H2HolderCodec` gives a client are enforced (finding
  H2-5 of `docs/PROXY_SECURITY_REVIEW.md`).

  The codec holds back WINDOW_UPDATE to pace an upload to what the upstream
  takes. That only bounds what the proxy buffers if DATA past the window is
  refused: a stream that overruns its own window is reset, a connection that
  overruns the shared one is ended, both with FLOW_CONTROL_ERROR (RFC 9113
  §6.9.1).

  Same shims as `h2_holder_codec_backpressure_test.exs`: the codec's state on
  one end of a loopback socket, frames fed to its handler directly.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H2HolderCodec
  alias AlterneraProxy.Proxy.Streaming.Recording.Accumulator

  @rst_stream 0x3
  @goaway 0x7
  @flow_control_error 0x3
  # What the codec advertises for a stream and lifts the connection to.
  @window 4 * 1024 * 1024
  @payload :binary.copy(<<0>>, 40_000)
  @frames_in_window div(@window, 40_000)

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

    state = H2HolderCodec.test_init_state(codec_sock, tenant_id: nil, idle_timeout_ms: 60_000)

    %{state: state, client: client}
  end

  # A same-protocol stream: its DATA is cast to the holder (this process) and
  # its stream credit waits for `{:data_sent, n}`; the connection is credited
  # on receipt.
  defp with_holder_stream(state, sid) do
    ref = make_ref()
    handle = %{holder: self(), upstream_stream_id: sid, ref: ref}
    entry = %{ref: ref, handle: handle, rec: %Accumulator{}}

    state = %{
      state
      | streams: Map.put(state.streams, sid, entry),
        stream_by_ref: Map.put(state.stream_by_ref, ref, sid),
        highest_inbound_sid: max(state.highest_inbound_sid, sid)
    }

    {state, ref}
  end

  # A bridged stream: neither level is credited until the translator
  # acknowledges the bytes, and this stand-in never does. The codec kills a
  # stream's translator when it closes, so it is not the test process.
  defp with_bridge_stream(state, sid) do
    translator = spawn(fn -> Process.sleep(:infinity) end)

    entry = %{
      ref: nil,
      handle: nil,
      rec: %Accumulator{},
      bridge_translator: %{pid: translator},
      inbound_done?: false
    }

    %{
      state
      | streams: Map.put(state.streams, sid, entry),
        highest_inbound_sid: max(state.highest_inbound_sid, sid)
    }
  end

  defp feed(state, sid, frames) do
    Enum.reduce(1..frames, state, fn _, state ->
      H2HolderCodec.test_handle_inbound_frame(
        state,
        {:data, sid, false, @payload, byte_size(@payload)}
      )
    end)
  end

  test "a stream that overruns its window is reset; the connection goes on",
       %{state: state, client: client} do
    {state, _ref} = with_holder_stream(state, 1)
    {state, _ref} = with_holder_stream(state, 3)

    state = feed(state, 1, @frames_in_window)

    assert Map.has_key?(state.streams, 1)
    refute {@rst_stream, 1, @flow_control_error} in drain_frames(client)

    state = feed(state, 1, 1)

    assert {@rst_stream, 1, @flow_control_error} in drain_frames(client)
    refute Map.has_key?(state.streams, 1)
    assert state.open?

    # The other stream is untouched and still takes DATA.
    state = feed(state, 3, 1)
    assert Map.has_key?(state.streams, 3)

    assert drain_frames(client)
           |> Enum.all?(fn {type, _, _} -> type not in [@rst_stream, @goaway] end)
  end

  test "a connection that overruns the shared window is ended",
       %{state: state, client: client} do
    state = state |> with_bridge_stream(1) |> with_bridge_stream(3)

    # Half the connection's window on each stream: neither stream is over.
    state = feed(state, 1, div(@frames_in_window, 2))
    state = feed(state, 3, div(@frames_in_window, 2))

    assert state.open?
    assert drain_frames(client) == []

    state = feed(state, 3, 1)

    assert {@goaway, 0, @flow_control_error} in drain_frames(client)
    refute state.open?
  end

  test "a client that waits for its credit is never refused",
       %{state: state, client: client} do
    {state, ref} = with_holder_stream(state, 1)

    # Three windows' worth, each frame reported written before the next.
    state =
      Enum.reduce(1..(@frames_in_window * 3), state, fn _, state ->
        state
        |> feed(1, 1)
        |> H2HolderCodec.test_handle_holder_stream_event(ref, {:data_sent, byte_size(@payload)})
      end)

    assert Map.has_key?(state.streams, 1)
    assert state.open?

    assert drain_frames(client)
           |> Enum.all?(fn {type, _, _} -> type not in [@rst_stream, @goaway] end)
  end

  # Every frame the codec wrote, as `{type, sid, error_code_or_nil}`.
  defp drain_frames(sock, acc \\ []) do
    case :gen_tcp.recv(sock, 0, 200) do
      {:ok, data} -> drain_frames(sock, [acc, data])
      {:error, _} -> parse_frames(IO.iodata_to_binary(acc))
    end
  end

  defp parse_frames(<<len::24, type::8, _flags::8, _r::1, sid::31, rest::binary>>)
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), tail::binary>> = rest
    [{type, sid, error_code(type, payload)} | parse_frames(tail)]
  end

  defp parse_frames(_), do: []

  defp error_code(@rst_stream, <<code::32>>), do: code
  defp error_code(@goaway, <<_last::32, code::32, _debug::binary>>), do: code
  defp error_code(_type, _payload), do: nil
end
