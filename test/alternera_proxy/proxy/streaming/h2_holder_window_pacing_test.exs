defmodule AlterneraProxy.Proxy.Streaming.H2HolderWindowPacingTest do
  @moduledoc """
  How often the holder returns stream window to an upstream.

  Bandit 1.14 resets a stream that has 100 unread messages with
  ENHANCE_YOUR_CALM, and its stream process reads a WINDOW_UPDATE only between
  `send_data` calls, one each, or while its send window is exhausted. An
  upstream that writes chunks larger than the holder's credit, slower than the
  holder drains them, falls behind on those frames without ever blocking. So
  the holder may send few enough updates per window for that count to stay far
  below the limit: `H2FlowControl.pace_stream_credit/1`.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.{
    H2ConnectionHolder,
    H2Connector,
    H2FrameRouter,
    H2HpackCodecPair
  }

  @window 4_194_304

  defmodule ChunkedPlug do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, {chunk_bytes, chunks}) do
      chunk = :binary.copy(<<"x">>, chunk_bytes)
      conn = Plug.Conn.send_chunked(conn, 200)

      Enum.reduce(1..chunks, conn, fn _n, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, chunk)
        # Slower than the holder drains, so the send window never runs out.
        Process.sleep(1)
        conn
      end)
    end
  end

  defp start_upstream(chunk_bytes, chunks) do
    {:ok, server} =
      Bandit.start_link(
        plug: {ChunkedPlug, {chunk_bytes, chunks}},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp start_holder(port) do
    assert {:ok, socket, peer_settings, extra, trailing, leftover, _tcp_us} =
             H2Connector.open("127.0.0.1", port, :http,
               connect_timeout_ms: 2_000,
               handshake_timeout_ms: 2_000,
               stream_recv_window: @window
             )

    {:ok, holder} =
      H2ConnectionHolder.start_link(
        upstream_socket: socket,
        tenant_id: "test-tenant",
        host: "127.0.0.1",
        port: port,
        scheme: :http,
        peer_settings: peer_settings,
        init_conn_send_extra: extra,
        init_pending_frames: trailing,
        init_router_bytes: leftover,
        defer_activate: true,
        grow_conn_window: true,
        local_initial_window_size: @window,
        conn_window_target: 4 * @window,
        idle_close_ms: 60_000
      )

    :ok = :gen_tcp.controlling_process(socket, holder)
    :ok = H2ConnectionHolder.activate(holder)
    holder
  end

  # Takes each frame as it lands and acks it, as the codec does towards a fast
  # client.
  defp drain(handle, ref, bytes) do
    receive do
      {:h2_stream, ^ref, {:headers, _headers, _end?}} ->
        drain(handle, ref, bytes)

      {:h2_stream, ^ref, {:data, data, true}} ->
        H2ConnectionHolder.ack_recv(handle, byte_size(data))
        {:ok, bytes + byte_size(data)}

      {:h2_stream, ^ref, {:data, data, false}} ->
        H2ConnectionHolder.ack_recv(handle, byte_size(data))
        drain(handle, ref, bytes + byte_size(data))

      {:h2_stream, ^ref, other} ->
        {:ended, other, bytes}
    after
      30_000 -> {:timeout, bytes}
    end
  end

  defp get(holder) do
    H2ConnectionHolder.open_stream(
      holder,
      [{":method", "GET"}, {":scheme", "http"}, {":authority", "127.0.0.1"}, {":path", "/"}],
      true
    )
  end

  describe "against a real Bandit upstream" do
    for {chunk_bytes, chunks} <- [{65_536, 400}, {1_048_576, 25}] do
      test "a paced response of #{chunks} chunks of #{chunk_bytes} bytes arrives whole" do
        holder = unquote(chunk_bytes) |> start_upstream(unquote(chunks)) |> start_holder()

        assert {:ok, %{ref: ref} = handle} = get(holder)
        assert drain(handle, ref, 0) == {:ok, unquote(chunk_bytes) * unquote(chunks)}
      end
    end
  end

  describe "the frames an upstream sees" do
    test "a window of DATA earns at most 32 stream WINDOW_UPDATEs, and the rest stays owed" do
      {holder, peer} = holder_with_peer()

      assert {:ok, %{upstream_stream_id: sid, ref: ref} = handle} = get(holder)

      {:ok, block, _hpack} =
        H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [{":status", "200"}])

      :ok = :gen_tcp.send(peer, frame(0x1, 0x4, sid, block))
      assert_receive {:h2_stream, ^ref, {:headers, _headers, false}}, 1_000

      payload = :binary.copy(<<"x">>, 16_384)

      for _n <- 1..div(@window, 16_384) do
        :ok = :gen_tcp.send(peer, frame(0x0, 0, sid, payload))
        assert_receive {:h2_stream, ^ref, {:data, ^payload, false}}, 1_000
        H2ConnectionHolder.ack_recv(handle, 16_384)
      end

      increments = for {:window_update, ^sid, n} <- frames(peer, H2FrameRouter.new(), []), do: n

      assert length(increments) in 1..32

      # What is still owed stays below one update's threshold, so the upstream
      # is never left waiting on bytes the consumer has taken.
      assert @window - Enum.sum(increments) <= div(@window, 32)
    end
  end

  # The holder on one end of a loopback pair, the test on the other as the
  # upstream.
  defp holder_with_peer do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    {:ok, peer} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, socket} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    {:ok, holder} =
      H2ConnectionHolder.start_link(
        upstream_socket: socket,
        tenant_id: "test-tenant",
        host: "upstream.example",
        port: 443,
        scheme: :https,
        defer_activate: true,
        local_initial_window_size: @window,
        idle_close_ms: 60_000
      )

    :ok = :gen_tcp.controlling_process(socket, holder)
    :ok = H2ConnectionHolder.activate(holder)
    {holder, peer}
  end

  defp frames(peer, router, acc) do
    case :gen_tcp.recv(peer, 0, 300) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
        frames(peer, router, acc ++ frames)

      {:error, :timeout} ->
        acc
    end
  end

  defp frame(type, flags, sid, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>
  end
end
