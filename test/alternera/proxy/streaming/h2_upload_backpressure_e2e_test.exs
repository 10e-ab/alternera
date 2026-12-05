defmodule Alternera.Proxy.Streaming.H2UploadBackpressureE2ETest do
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
  use ExUnit.Case, async: true

  alias Alternera.H2TestClient
  alias Alternera.Proxy.Streaming.{H2FrameRouter, H2HolderRegistry, H2HpackCodecPair}

  @max_window 2_147_483_647
  @stream_window 4 * 1024 * 1024
  @frame 16_384
  # A WINDOW_UPDATE goes out past a thirty-second of the 4 MiB window
  # (`H2FlowControl.pace_connection_credit/2`), so up to that much can be
  # drained and not yet credited.
  @uncredited_at_most div(@stream_window, 32) + 1

  setup do
    # Private ownership: the codec runs in the test's tree, and the holder
    # it dials through takes on its `$callers`.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # The tenant id is unique to the test, so its holder is its own: kill
    # the holders working for this test, which the stalled upstream would
    # otherwise keep waiting.
    test_pid = self()

    on_exit(fn ->
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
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

  # A compliant uploader: sends 16 KiB DATA frames on `sid` for as long as both
  # of its send windows allow, applying the WINDOW_UPDATEs it is sent, and
  # stops when it has been out of window for `quiet_ms` (stalled) or has sent
  # `cap` bytes (never throttled). How much the socket buffers between the
  # holder and the upstream absorb differs by platform (a few hundred KiB on
  # macOS, megabytes on Linux), so the test asserts on the windows, not on a
  # byte count.
  defp upload_until_stalled(conn, sid, cap, quiet_ms) do
    up = %{conn: conn, sid: sid, sent: 0, stream_credit: 0, conn_credit: 0}
    do_upload(up, cap, quiet_ms)
  end

  defp stream_window(up), do: @stream_window - up.sent + up.stream_credit
  defp conn_window(up), do: @stream_window - up.sent + up.conn_credit

  defp do_upload(%{sent: sent} = up, cap, _quiet_ms) when sent >= cap, do: up

  defp do_upload(up, cap, quiet_ms) do
    if min(stream_window(up), conn_window(up)) >= @frame do
      data = H2TestClient.encode_frame(0x0, 0, up.sid, :binary.copy(<<0>>, @frame))
      :ok = :gen_tcp.send(up.conn.sock, data)
      do_upload(apply_credit(%{up | sent: up.sent + @frame}, 0), cap, quiet_ms)
    else
      case apply_credit(up, quiet_ms) do
        ^up -> up
        credited -> do_upload(credited, cap, quiet_ms)
      end
    end
  end

  # Apply whatever WINDOW_UPDATEs arrive within `wait_ms`.
  defp apply_credit(up, wait_ms) do
    case :gen_tcp.recv(up.conn.sock, 0, wait_ms) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(up.conn.router, bytes)
        sid = up.sid

        Enum.reduce(frames, %{up | conn: %{up.conn | router: router}}, fn
          {:window_update, 0, inc}, acc -> %{acc | conn_credit: acc.conn_credit + inc}
          {:window_update, ^sid, inc}, acc -> %{acc | stream_credit: acc.stream_credit + inc}
          _other, acc -> acc
        end)

      {:error, :timeout} ->
        up
    end
  end

  # Apply WINDOW_UPDATEs until `done?` holds, or until 1s passes with none
  # arriving — returning as soon as the credit is in rather than waiting out
  # a quiet period on every run.
  defp apply_credit_until(up, done?) do
    if done?.(up) do
      up
    else
      case apply_credit(up, 1_000) do
        ^up -> up
        credited -> apply_credit_until(credited, done?)
      end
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

    # Credited on receipt, this upload never stalls and runs into the cap.
    cap = 64 * 1024 * 1024
    up = upload_until_stalled(conn, 1, cap, 1_000)

    assert up.sent < cap,
           "the client was never throttled: #{up.sent} bytes sent while the upstream read nothing"

    # Stalled on the STREAM window: what the client sent and was not credited
    # for is (within a frame) the whole 4 MiB window — the bound on what one
    # upload can have on its way to a holder that cannot write.
    assert stream_window(up) < @frame

    # The connection was credited on receipt, up to what is still under the
    # WINDOW_UPDATE threshold, so other streams on it can keep uploading.
    assert conn_window(up) > @stream_window - @uncredited_at_most

    send(upstream, :drain)
    sent = up.sent
    assert_receive {:upstream_read, ^sent}, 15_000

    # Everything written, so (up to the threshold again) everything credited.
    up = apply_credit_until(up, &(stream_window(&1) > @stream_window - @uncredited_at_most))
    assert stream_window(up) > @stream_window - @uncredited_at_most
  end
end
