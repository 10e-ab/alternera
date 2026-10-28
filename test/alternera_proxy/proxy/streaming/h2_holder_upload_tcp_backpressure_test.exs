defmodule AlterneraProxy.Proxy.Streaming.H2HolderUploadTcpBackpressureTest do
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

  alias AlterneraProxy.Proxy.Streaming.{H2ConnectionHolder, H2HpackCodecPair}

  @max_window 2_147_483_647

  # `:socket_opts` go to both ends (an accepted socket takes the listener's).
  defp loopback_pair_with_holder(opts) do
    {socket_opts, opts} = Keyword.pop(opts, :socket_opts, [])
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true] ++ socket_opts)
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, peer_sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false] ++ socket_opts)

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

  # The peer lifts the connection send window to its maximum, and the test
  # waits until the holder has APPLIED it. Sending the WINDOW_UPDATE is not
  # enough: the holder reads it as a `{:tcp, ...}` message, which joins its
  # mailbox whenever the VM polls the socket, and on a loaded runner that can
  # be after all 1,600 casts of an upload. The holder then handles them on
  # the default 65,535-byte connection window: it writes that much, buffers
  # the rest up to `@max_pending_send_per_stream` (16 MiB), and at the cast
  # past it resets the upload with `:send_queue_overflow`. The window update
  # lands on a connection with nothing left to send, and the holder sits
  # idle in `gen_server:loop` instead of blocked in a send (CI, at least four
  # times between 2026-10-13 and 2026-10-15; reproduced on Linux and macOS by
  # sending the update after the casts).
  defp lift_connection_window(holder, peer) do
    :ok = :gen_tcp.send(peer, encode_frame(0x8, 0, 0, <<0::1, @max_window - 65_535::31>>))
    await_connection_window(holder, @max_window)
  end

  defp await_connection_window(holder, window, wait_ms \\ 5_000) do
    case :sys.get_state(holder).flow.connection_send do
      ^window ->
        :ok

      _ when wait_ms > 0 ->
        Process.sleep(5)
        await_connection_window(holder, window, wait_ms - 5)

      other ->
        flunk("the holder never applied the connection WINDOW_UPDATE: window #{other}")
    end
  end

  # Once its socket buffers are full the holder blocks in a `send`, which
  # may be a moment after the reports stop.
  defp await_blocked_in_send(holder, wait_ms \\ 5_000) do
    case Process.info(holder, :current_function) do
      {:current_function, {:prim_inet, :send, _}} ->
        :ok

      _ when wait_ms > 0 ->
        Process.sleep(10)
        await_blocked_in_send(holder, wait_ms - 10)

      other ->
        {:messages, messages} = Process.info(self(), :messages)

        events =
          for {:h2_stream, _ref, event} <- messages, not match?({:data_sent, _}, event), do: event

        flunk(
          "the holder never blocked in a send: #{inspect(other)}; stream events: #{inspect(events)}"
        )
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
    lift_connection_window(holder, peer)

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

    await_blocked_in_send(holder)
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

  # D-14 (spec 047): an upstream that, like Bandit, writes from the process
  # that reads its connection and reads nothing until the write is done. A
  # holder blocked in `send` on an upload must still read what the upstream
  # writes, or each write waits on the other until a send timeout takes the
  # connection, and every stream on it, down. The socket buffers are pinned
  # small (macOS would grow them past what the test writes) and each answer
  # stays inside the 4 MiB stream window the holder grants, so the upstream
  # needs no WINDOW_UPDATE to finish its write.
  @downloads 3
  @frames_per_download 64

  test "an upstream writing while the holder is blocked in a send: both writes finish" do
    {holder, peer} =
      loopback_pair_with_holder(
        peer_settings: [initial_window_size: @max_window],
        local_initial_window_size: 4_194_304,
        grow_conn_window: true,
        conn_window_target: 16_777_216,
        # `linger` 0: a failing run closes with bytes still queued, and
        # a lingering close would hold the VM's exit.
        socket_opts: [sndbuf: 32_768, recbuf: 32_768, linger: {true, 0}]
      )

    lift_connection_window(holder, peer)

    downloads =
      for _ <- 1..@downloads do
        {:ok, handle} =
          H2ConnectionHolder.open_stream(
            holder,
            [{":method", "GET"}, {":scheme", "https"}, {":authority", "x"}, {":path", "/"}],
            true
          )

        handle
      end

    {:ok, upload} = open_upload_stream(holder, ack_sends: true)

    chunk = :binary.copy(<<0>>, 16_384)
    for _ <- 1..1_600, do: H2ConnectionHolder.send_data_async(upload, chunk)
    _ = sum_data_sent(upload.ref)
    await_blocked_in_send(holder)

    upstream =
      Task.async(fn ->
        # Frame by frame, as Bandit writes: one large `send` is queued in
        # the port whole and never blocks; the writes after it do.
        frames = Enum.flat_map(downloads, &answer(&1.upstream_stream_id, chunk))
        {Enum.each(frames, &(:ok = :gen_tcp.send(peer, &1))), read_all(peer)}
      end)

    result = Task.yield(upstream, 5_000) || Task.shutdown(upstream, :brutal_kill)
    assert result, "the upstream's write never finished: the holder stopped reading"
    {:ok, {:ok, received}} = result

    assert received > 1_600 * byte_size(chunk)

    for %{ref: ref} <- downloads,
        do: assert(downloaded(ref) == @frames_per_download * byte_size(chunk))
  end

  defp answer(sid, chunk) do
    {:ok, block, _hpack} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [{":status", "200"}])

    body =
      for i <- 1..@frames_per_download,
          do: encode_frame(0x0, if(i == @frames_per_download, do: 0x1, else: 0x0), sid, chunk)

    [encode_frame(0x1, 0x4, sid, block) | body]
  end

  defp downloaded(ref, acc \\ 0) do
    receive do
      {:h2_stream, ^ref, {:data, payload, true}} -> acc + byte_size(payload)
      {:h2_stream, ^ref, {:data, payload, false}} -> downloaded(ref, acc + byte_size(payload))
    after
      2_000 -> flunk("a download stopped at #{acc} bytes")
    end
  end

  test "without :ack_sends the owner gets no write reports", %{holder: holder} do
    {:ok, handle} = open_upload_stream(holder, [])
    ref = handle.ref

    H2ConnectionHolder.send_data_async(handle, "hello")

    refute_receive {:h2_stream, ^ref, {:data_sent, _}}, 200
  end
end
