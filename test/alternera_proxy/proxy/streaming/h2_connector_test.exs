defmodule AlterneraProxy.Proxy.Streaming.H2ConnectorTest do
  @moduledoc """
  Regression test for the TCP_NODELAY socket option on upstream HTTP/2
  connections.

  Without nodelay, Nagle's algorithm coalesces HTTP/2's many small control
  frames (WINDOW_UPDATE, SETTINGS_ACK, PING) with the next outbound write
  and waits for the peer's delayed-ACK (~40 ms on Linux). For large-body
  downloads where the proxy must send a WINDOW_UPDATE every ~32 KB, this
  caps throughput at roughly 0.85 MB/s. The plaintext and TLS connect
  paths both must opt in to TCP_NODELAY.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.{H2Connector, H2FrameRouter}

  describe "tcp_connect_options/0" do
    test "includes nodelay: true so the kernel disables Nagle on the upstream socket" do
      opts = H2Connector.tcp_connect_options()

      assert Keyword.get(opts, :nodelay) == true,
             "H2 upstream TCP socket must set TCP_NODELAY; got #{inspect(opts)}"

      # End-to-end: actually open a connection with these options and ask
      # the kernel what it applied. A unit assertion on the list above
      # protects against accidental removal; this assertion protects
      # against the option silently being rejected by the kernel (e.g.
      # if the option name changed across Erlang/OTP releases).
      {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen_sock)

      {:ok, client_sock} = :gen_tcp.connect(~c"127.0.0.1", port, opts, 1_000)

      try do
        assert {:ok, [nodelay: true]} = :inet.getopts(client_sock, [:nodelay])
      after
        :gen_tcp.close(client_sock)
        :gen_tcp.close(listen_sock)
      end
    end
  end

  describe "tls_connect_base_options/1" do
    test "includes nodelay: true for the same reason as the plaintext path" do
      opts = H2Connector.tls_connect_base_options("example.test")

      assert Keyword.get(opts, :nodelay) == true,
             "H2 upstream TLS socket must set TCP_NODELAY; got #{inspect(opts)}"
    end

    test "advertises h2 first with an http/1.1 fallback in ALPN" do
      opts = H2Connector.tls_connect_base_options("example.test")

      # h2 must be the first (preferred) entry — this connector only speaks
      # h2, and verify_alpn_h2/2 rejects anything else, engaging the H2→H1
      # bridge fallback. http/1.1 is advertised as a second choice because
      # some TLS frontends (Azure App Service with HTTP/2 disabled) answer an
      # h2-ONLY offer with a fatal protocol_version alert, killing the
      # handshake before the fallback can engage.
      assert Keyword.get(opts, :alpn_advertised_protocols) == [<<"h2">>, <<"http/1.1">>]
    end
  end

  describe "initial SETTINGS frame" do
    # Without an advertised SETTINGS_INITIAL_WINDOW_SIZE, the peer assumes
    # the RFC default of 65,535 for every stream it sends us — capping
    # single-stream download throughput at ~65_535/RTT (~3.3 MB/s at 20 ms)
    # no matter how large the holder grows the CONNECTION-level window.
    test "advertises SETTINGS_INITIAL_WINDOW_SIZE = 4 MiB (mirrors the holder's connection-window target)" do
      parent = self()

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 2_000)
        :gen_tcp.close(listener)

        # Preface is exactly 24 bytes; the client SETTINGS frame follows.
        {:ok, _preface} = :gen_tcp.recv(sock, 24, 2_000)
        {:ok, settings} = read_client_settings(sock, H2FrameRouter.new())
        send(parent, {:client_settings, settings})

        # Complete the handshake so open/4 returns: server SETTINGS + ACK.
        :ok = :gen_tcp.send(sock, encode_frame(0x4, 0, 0, <<>>))
        :ok = :gen_tcp.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
        Process.sleep(2_000)
      end)

      assert {:ok, socket, _peer_settings, _extra, _trailing, _leftover, _tcp_us} =
               H2Connector.open("127.0.0.1", port, :http,
                 connect_timeout_ms: 2_000,
                 handshake_timeout_ms: 2_000
               )

      assert_receive {:client_settings, settings}, 2_000

      advertised = Keyword.get(settings, :initial_window_size)

      # The window now tracks MemoryPressure's effective_window_bytes tier,
      # clamped to [65_535, 4 MiB] — assert the clamp, not a fixed value.
      assert advertised >= 65_535
      assert advertised <= 4_194_304
      assert H2Connector.initial_stream_recv_window() in 65_535..4_194_304

      # Every PUSH_PROMISE is refused anyway (`H2ConnectionHolder`), so say
      # so: left at the RFC default of 1, an origin may send them at will and
      # each still costs an HPACK decode and a RST_STREAM.
      assert Keyword.get(settings, :enable_push) == 0

      # F14: the cleartext check for an HTTP/1.x answer (`recv_handshake/4`)
      # holds at any point of the handshake only because a frame header
      # starting with "HTTP/1." declares a length over 4 MiB, past the
      # 16 KiB default this frame leaves in force. Advertising a larger
      # SETTINGS_MAX_FRAME_SIZE would let a real frame start that way.
      refute Keyword.has_key?(settings, :max_frame_size),
             "a larger SETTINGS_MAX_FRAME_SIZE breaks the h2c HTTP/1.x check in recv_handshake/4"

      :gen_tcp.close(socket)
    end
  end

  describe "frames batched after peer SETTINGS (W8.5)" do
    test "PING / GOAWAY / WINDOW_UPDATE riding the SETTINGS batch are returned for replay, not discarded" do
      # Pre-fix only WINDOW_UPDATE(0) was recovered (as a credit sum); a PING
      # went unanswered and a GOAWAY was missed entirely — the holder treated
      # a connection the peer was already shutting down as healthy.
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      ping_payload = <<1, 2, 3, 4, 5, 6, 7, 8>>

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 2_000)
        :gen_tcp.close(listener)
        {:ok, _preface} = :gen_tcp.recv(sock, 24, 2_000)
        {:ok, _settings} = read_client_settings(sock, H2FrameRouter.new())

        # One TCP write: SETTINGS + PING + WINDOW_UPDATE(0) + GOAWAY(NO_ERROR)
        # + the ACK for the client's SETTINGS.
        batch =
          encode_frame(0x4, 0, 0, <<>>) <>
            encode_frame(0x6, 0, 0, ping_payload) <>
            encode_frame(0x8, 0, 0, <<0::1, 1000::31>>) <>
            encode_frame(0x7, 0, 0, <<0::1, 0::31, 0::32>>) <>
            encode_frame(0x4, 0x1, 0, <<>>)

        :ok = :gen_tcp.send(sock, batch)
        Process.sleep(2_000)
      end)

      assert {:ok, socket, _peer_settings, extra, trailing, _leftover, _tcp_us} =
               H2Connector.open("127.0.0.1", port, :http,
                 connect_timeout_ms: 2_000,
                 handshake_timeout_ms: 2_000
               )

      assert {:ping, false, ping_payload} in trailing
      assert {:window_update, 0, 1000} in trailing
      assert Enum.any?(trailing, &match?({:goaway, _, _, _}, &1))

      # The post-SETTINGS WINDOW_UPDATE rides `trailing` (replayed through the
      # holder's normal frame handling) — it must NOT also be pre-credited, or
      # the send window inflates past what the peer granted.
      assert extra == 0

      :gen_tcp.close(socket)
    end
  end

  describe "peer SETTINGS read — handshake deadline" do
    # A peer that streams non-SETTINGS frames (PING / WINDOW_UPDATE) faster than
    # the per-recv timeout would keep `read_until_settings` looping forever,
    # because each recv returns bytes and the per-recv idle timeout never fires.
    # The handshake_timeout must bound the TOTAL read, not each recv.
    test "bails with :settings_timeout when the peer floods PINGs and never sends SETTINGS" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      server =
        spawn(fn ->
          {:ok, sock} = :gen_tcp.accept(listener, 2_000)
          :gen_tcp.close(listener)
          # Consume the proxy's 24-byte preface; ignore its SETTINGS frame. Then
          # flood PING (type 0x6, stream 0, 8-byte opaque) forever — never our
          # own SETTINGS — until the proxy closes the socket post-timeout.
          _ = :gen_tcp.recv(sock, 24, 2_000)
          flood_ping(sock)
        end)

      task =
        Task.async(fn ->
          H2Connector.open("127.0.0.1", port, :http,
            connect_timeout_ms: 2_000,
            handshake_timeout_ms: 600
          )
        end)

      # With the deadline, open/4 returns in ~handshake_timeout_ms. Bound the
      # wait generously so a regression (the old per-recv loop) surfaces as a
      # timeout here instead of hanging the whole suite.
      result = Task.yield(task, 4_000) || Task.shutdown(task, :brutal_kill)

      assert {:ok, {:error, :settings_timeout}} = result,
             "expected open/4 to bail with :settings_timeout under a PING flood; got: #{inspect(result)}"

      Process.exit(server, :kill)
    end
  end

  # F14: a cleartext dial has no ALPN, so an HTTP/1.1-only origin answers
  # the h2c preface as a malformed request. The connector names that, so the
  # codec can bridge the stream and `H2AlpnCache` remember the origin.
  describe "a cleartext origin that answers the preface with HTTP/1.1" do
    test "fails the dial as :h2c_answered_http1" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      server =
        spawn(fn ->
          {:ok, sock} = :gen_tcp.accept(listener, 2_000)
          :gen_tcp.close(listener)
          _ = :gen_tcp.recv(sock, 24, 2_000)
          :ok = :gen_tcp.send(sock, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
          Process.sleep(2_000)
        end)

      assert {:error, :h2c_answered_http1} =
               H2Connector.open("127.0.0.1", port, :http,
                 connect_timeout_ms: 2_000,
                 handshake_timeout_ms: 2_000
               )

      Process.exit(server, :kill)
    end

    test "recognises the status line when it arrives split across reads" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      server =
        spawn(fn ->
          {:ok, sock} = :gen_tcp.accept(listener, 2_000)
          :gen_tcp.close(listener)
          _ = :gen_tcp.recv(sock, 24, 2_000)
          :ok = :gen_tcp.send(sock, "HTT")
          Process.sleep(100)
          :ok = :gen_tcp.send(sock, "P/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
          Process.sleep(2_000)
        end)

      assert {:error, :h2c_answered_http1} =
               H2Connector.open("127.0.0.1", port, :http,
                 connect_timeout_ms: 2_000,
                 handshake_timeout_ms: 2_000
               )

      Process.exit(server, :kill)
    end
  end

  defp flood_ping(sock) do
    case :gen_tcp.send(sock, encode_frame(0x6, 0, 0, <<0::64>>)) do
      :ok ->
        Process.sleep(20)
        flood_ping(sock)

      _ ->
        :ok
    end
  end

  defp read_client_settings(sock, router) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} ->
        {:ok, frames, new_router} = H2FrameRouter.feed(router, bytes)

        case Enum.find(frames, &match?({:settings, false, _}, &1)) do
          {:settings, false, kw} -> {:ok, kw}
          nil -> read_client_settings(sock, new_router)
        end

      err ->
        err
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # The feature-026 "reverse-trusted SSRF bypass" describe block lived here.
  # It empties the VM-global `:ssrf_connect_allowlist`, which is incompatible
  # with `async: true`, so it now lives in `h2_connector_ssrf_test.exs`
  # (`async: false`).
end
