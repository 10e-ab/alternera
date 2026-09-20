defmodule ReactiveProxy.Proxy.Streaming.H2HolderUploadTcpBackpressureTest do
  @moduledoc """
  `open_stream/4`'s `:ack_sends` — the holder reports request DATA as WRITTEN,
  which is what `H2HolderCodec` credits its client on.

  The case the report exists for: an upstream that leaves its H2 windows wide
  open but stops reading its TCP socket. The send window never runs out, so
  the holder never raises `:flow_paused`; it blocks in `send`, and whatever
  its owner keeps casting piles up in its mailbox, where none of the holder's
  own caps can see it. Measured before the codec held its credit: 6,400 casts
  of 16 KiB left 6,366 of them (99.5 MiB) queued behind one blocked write.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2ConnectionHolder

  @max_window 2_147_483_647

  defp loopback_pair_with_holder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, peer_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    holder_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    holder_opts =
      [
        upstream_socket: holder_sock,
        tenant_id: "test-tenant",
        host: "upstream.example",
        port: 443,
        scheme: :https,
        defer_activate: true,
        idle_close_ms: 60_000
      ] ++ opts

    {:ok, holder} = H2ConnectionHolder.start_link(holder_opts)
    :ok = :gen_tcp.controlling_process(holder_sock, holder)
    :ok = H2ConnectionHolder.activate(holder)

    {holder, peer_sock}
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp open_upload_stream(holder, opts) do
    H2ConnectionHolder.open_stream(
      holder,
      [{":method", "POST"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
      false,
      opts
    )
  end

  defp sum_data_sent(ref, acc \\ 0) do
    receive do
      {:h2_stream, ^ref, {:data_sent, n}} -> sum_data_sent(ref, acc + n)
    after
      300 -> acc
    end
  end

  defp read_all(sock, acc \\ 0) do
    case :gen_tcp.recv(sock, 0, 500) do
      {:ok, bytes} -> read_all(sock, acc + byte_size(bytes))
      {:error, :timeout} -> acc
    end
  end

  setup do
    {holder, peer} = loopback_pair_with_holder(peer_settings: [initial_window_size: @max_window])

    # Lift the connection-level send window too.
    :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, 0, <<0::1, @max_window - 65_535::31>>))
    Process.sleep(50)

    %{holder: holder, peer: peer}
  end

  test "an upstream that stops reading: only what was written is reported",
       %{holder: holder, peer: peer} do
    {:ok, handle} = open_upload_stream(holder, ack_sends: true)
    ref = handle.ref

    chunk = :binary.copy(<<0>>, 16_384)
    total = 1_600 * byte_size(chunk)

    # The peer reads nothing; 25 MiB is far beyond what the loopback socket
    # buffers take, so the holder ends up blocked in `send`.
    for _ <- 1..1_600, do: H2ConnectionHolder.send_data_async(handle, chunk)

    reported_while_blocked = sum_data_sent(ref)

    assert {:current_function, {:prim_inet, :send, _}} = Process.info(holder, :current_function)
    assert reported_while_blocked < total
    refute_received {:h2_stream, ^ref, :flow_paused}

    # The peer drains: every byte gets written, and reported exactly once.
    assert read_all(peer) > total
    assert reported_while_blocked + sum_data_sent(ref) == total
  end

  test "window-blocked bytes are reported when a WINDOW_UPDATE drains them" do
    {holder, peer} =
      loopback_pair_with_holder(peer_settings: [initial_window_size: 256, max_frame_size: 16_384])

    {:ok, handle} = open_upload_stream(holder, ack_sends: true)
    ref = handle.ref
    sid = handle.upstream_stream_id

    H2ConnectionHolder.send_data_async(handle, :binary.copy(<<0>>, 1_024))

    assert_receive {:h2_stream, ^ref, {:data_sent, 256}}, 500
    assert_receive {:h2_stream, ^ref, :flow_paused}, 500
    refute_receive {:h2_stream, ^ref, {:data_sent, _}}, 100

    :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, sid, <<0::1, 1_024::31>>))

    assert_receive {:h2_stream, ^ref, {:data_sent, 768}}, 500
    assert_receive {:h2_stream, ^ref, :flow_resumed}, 500
  end

  test "without :ack_sends the owner gets no write reports", %{holder: holder} do
    {:ok, handle} = open_upload_stream(holder, [])
    ref = handle.ref

    H2ConnectionHolder.send_data_async(handle, "hello")

    refute_receive {:h2_stream, ^ref, {:data_sent, _}}, 200
  end
end
