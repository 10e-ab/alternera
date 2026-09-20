defmodule ReactiveProxy.Proxy.Streaming.H2UploadBackpressureE2ETest do
  @moduledoc """
  Codec + holder, end to end: an H2 client uploads through the proxy to an
  upstream that opens its H2 windows all the way and then stops reading its
  TCP socket.

  The upstream's send window never runs out, so the holder never raises
  `:flow_paused`; it blocks in `send`. The client must be throttled all the
  same: its STREAM credit follows what the holder has written, and stops when
  the holder does. The CONNECTION credit is given on receipt, so the client's
  other streams are not stalled behind this upload.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.H2TestClient
  alias ReactiveProxy.Proxy.Streaming.{H2FrameRouter, H2HolderRegistry, H2HpackCodecPair}

  @max_window 2_147_483_647
  @stream_window 4 * 1024 * 1024
  @frame 16_384

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()

    on_exit(fn ->
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(&Process.exit(&1, :kill))
    end)

    :ok
  end

  # An h2c upstream: answers the preface with wide-open windows, then reads
  # NOTHING until told to `:drain`, after which it reports the DATA payload
  # bytes it has read every time the socket goes quiet.
  defp start_stalled_upstream do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, recbuf: 16_384])

    {:ok, port} = :inet.port(listener)
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)

        :ok =
          :gen_tcp.send(sock, [
            H2TestClient.encode_frame(0x4, 0, 0, <<0x4::16, @max_window::32>>),
            H2TestClient.encode_frame(0x8, 0, 0, <<0::1, @max_window - 65_535::31>>),
            H2TestClient.encode_frame(0x4, 0x1, 0, <<>>)
          ])

        receive do
          :drain -> :ok
        end

        # The client preface is not a frame; skip it before parsing.
        {:ok, <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", rest::binary>>} =
          recv_at_least(sock, 24, <<>>)

        drain_upstream(sock, H2FrameRouter.new(), rest, 0, parent)
      end)

    {pid, port}
  end

  defp recv_at_least(_sock, n, acc) when byte_size(acc) >= n, do: {:ok, acc}

  defp recv_at_least(sock, n, acc) do
    {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
    recv_at_least(sock, n, acc <> bytes)
  end

  defp drain_upstream(sock, router, bytes, total, parent) do
    {:ok, frames, router} = H2FrameRouter.feed(router, bytes)

    total =
      Enum.reduce(frames, total, fn
        {:data, _sid, _es?, payload, _flow}, acc -> acc + byte_size(payload)
        _other, acc -> acc
      end)

    case :gen_tcp.recv(sock, 0, 300) do
      {:ok, more} ->
        drain_upstream(sock, router, more, total, parent)

      {:error, :timeout} ->
        send(parent, {:upstream_read, total})
        drain_upstream(sock, router, <<>>, total, parent)

      {:error, _closed} ->
        send(parent, {:upstream_read, total})
    end
  end

  # Sum the WINDOW_UPDATE increments the client receives until the socket has
  # been quiet for `quiet_ms`: `{connection, stream}`.
  defp collect_credit(conn, sid, quiet_ms, acc \\ {0, 0}) do
    case :gen_tcp.recv(conn.sock, 0, quiet_ms) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(conn.router, bytes)

        acc =
          Enum.reduce(frames, acc, fn
            {:window_update, 0, inc}, {c, s} -> {c + inc, s}
            {:window_update, ^sid, inc}, {c, s} -> {c, s + inc}
            _other, acc -> acc
          end)

        collect_credit(%{conn | router: router}, sid, quiet_ms, acc)

      {:error, :timeout} ->
        {conn, acc}
    end
  end

  test "a stalled upstream stops the client's stream credit, not the connection's" do
    {upstream, port} = start_stalled_upstream()
    tenant_id = "upload-bp-#{System.unique_integer([:positive])}"
    conn = H2TestClient.connect(tenant_id)

    {:ok, hb, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/upload"},
        {"content-type", "application/octet-stream"}
      ])

    :ok = :gen_tcp.send(conn.sock, H2TestClient.encode_frame(0x1, 0x4, 1, hb))

    # Exactly one stream window: all a compliant client may send uncredited.
    data = H2TestClient.encode_frame(0x0, 0, 1, :binary.copy(<<0>>, @frame))
    :ok = :gen_tcp.send(conn.sock, :binary.copy(data, div(@stream_window, @frame)))

    {conn, {conn_credit, stream_credit}} = collect_credit(conn, 1, 1_000)

    # Received in full, so the connection got (nearly) all of it back — the
    # remainder is whatever is still under the WINDOW_UPDATE threshold.
    assert conn_credit > @stream_window - 65_535

    # The stream got back only what the holder could push into the socket
    # buffers of an upstream that reads nothing.
    assert stream_credit < div(@stream_window, 2),
           "stream credited #{stream_credit} of #{@stream_window} bytes while the upstream read nothing"

    send(upstream, :drain)
    assert_receive {:upstream_read, @stream_window}, 10_000

    {_conn, {_conn_credit, late_stream_credit}} = collect_credit(conn, 1, 1_000)
    assert stream_credit + late_stream_credit > @stream_window - 65_535
  end
end
