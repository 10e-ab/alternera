defmodule Alternera.Proxy.Streaming.WebSocketUpgradeTest do
  @moduledoc """
  Feature 024 T104 — unit tests for `Streaming.WebSocketUpgrade`.

  These tests stand up a loopback `:gen_tcp` listener as the
  "upstream" target. The proxy-side state is built by hand with a
  paired inbound socket so each test can drive the inbound client and
  the upstream server directly. No live `rp024` proxy is required.

  Coverage:
    * 101 handshake succeeds → bytes relay end-to-end
    * malformed request (missing Sec-WebSocket-Key) → 400 inbound
    * upstream returns 200 (refuses upgrade) → 502 inbound
    * upstream connect fails → 502 inbound
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.WebSocketUpgrade
  alias Alternera.Test.MtlsFixtures

  describe "successful 101 handshake" do
    setup :ws_loopback

    test "writes upstream's 101 head verbatim to inbound and relays frames", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      state = make_state(ctx.proxy_inbound)

      # Run upgrade_and_relay in a spawned process and transfer the
      # inbound socket to it first — `WebSocketRelay.relay/3` calls
      # `controlling_process` on both sockets and that requires the
      # caller to be the current owner. The upstream socket is opened
      # by `upgrade_and_relay` itself, so ownership of that one is
      # automatic.
      relay_task = run_upgrade_in_owner_task(state, parsed)

      # Accept the upstream-side connection and answer with a 101.
      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)

      # Read the full request head the proxy forwarded.
      _ = read_until_double_crlf(upstream_server_sock, 5_000)

      # Send a minimal 101.
      :ok =
        :gen_tcp.send(
          upstream_server_sock,
          "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
        )

      # The proxy must forward that 101 head to the inbound client.
      head = read_until_double_crlf(ctx.client, 5_000)
      assert String.starts_with?(head, "HTTP/1.1 101 Switching Protocols\r\n")
      assert head =~ "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="

      # Now the relay is live — push a frame each way and verify they
      # arrive byte-equal.
      client_frame = <<0x81, 0x05, "hello"::binary>>
      :ok = :gen_tcp.send(ctx.client, client_frame)

      assert {:ok, ^client_frame} =
               :gen_tcp.recv(upstream_server_sock, byte_size(client_frame), 2_000)

      server_frame = <<0x81, 0x04, "pong"::binary>>
      :ok = :gen_tcp.send(upstream_server_sock, server_frame)
      assert {:ok, ^server_frame} = :gen_tcp.recv(ctx.client, byte_size(server_frame), 2_000)

      # Close client → relay tears down both sockets and returns :ok.
      :ok = :gen_tcp.close(ctx.client)
      assert :ok = await_owner_task(relay_task, 5_000)
    end
  end

  # The TLS dial is TCP to the address the SSRF guard answered with, then
  # the TLS upgrade on that socket.
  describe "TLS upstream" do
    setup :proxy_inbound_only

    # The fixture server's certificate is signed by the fixture CA, which no
    # trust store of this machine holds.
    defp fixture_tls_listener do
      fx = MtlsFixtures.fixtures()

      {:ok, listener} =
        :ssl.listen(0,
          certs_keys: [%{cert: fx.server.cert_der, key: fx.server.key}],
          verify: :verify_none,
          active: false,
          mode: :binary,
          reuseaddr: true
        )

      on_exit(fn -> :ssl.close(listener) end)
      {:ok, {_addr, port}} = :ssl.sockname(listener)
      {listener, port}
    end

    # TLS-7 in docs/PROXY_SECURITY_REVIEW.md: a dial with no tenant has no
    # verification policy to read, and used to go out with verify_none.
    test "with no tenant, a certificate that cannot be verified is refused with a 502", ctx do
      {listener, port} = fixture_tls_listener()

      parsed = make_parsed_ws_get("127.0.0.1", port, "dGhlIHNhbXBsZSBub25jZQ==")
      state = %{make_state(ctx.proxy_inbound) | upstream_scheme: :https}
      relay_task = run_upgrade_in_owner_task(state, parsed)

      {:ok, accepted} = :ssl.transport_accept(listener, 5_000)
      assert {:error, {:tls_alert, _alert}} = :ssl.handshake(accepted, 5_000)

      head = read_until_double_crlf(ctx.client, 5_000)
      assert String.starts_with?(head, "HTTP/1.1 502 ")

      _ = await_owner_task(relay_task, 5_000)
    end

    test "connects, upgrades to TLS and relays the 101 and frames", ctx do
      {listener, port} = fixture_tls_listener()

      parsed = make_parsed_ws_get("127.0.0.1", port, "dGhlIHNhbXBsZSBub25jZQ==")

      state =
        ctx.proxy_inbound
        |> make_state()
        |> Map.merge(%{upstream_scheme: :https, upstream_tls_opts: [verify: :verify_none]})

      relay_task = run_upgrade_in_owner_task(state, parsed)

      {:ok, accepted} = :ssl.transport_accept(listener, 5_000)
      {:ok, upstream} = :ssl.handshake(accepted, 5_000)

      assert ssl_read_head(upstream, <<>>) =~ "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="

      :ok =
        :ssl.send(
          upstream,
          "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
        )

      head = read_until_double_crlf(ctx.client, 5_000)
      assert String.starts_with?(head, "HTTP/1.1 101 Switching Protocols\r\n")

      client_frame = <<0x81, 0x05, "hello"::binary>>
      :ok = :gen_tcp.send(ctx.client, client_frame)
      assert {:ok, ^client_frame} = :ssl.recv(upstream, byte_size(client_frame), 2_000)

      server_frame = <<0x81, 0x04, "pong"::binary>>
      :ok = :ssl.send(upstream, server_frame)
      assert {:ok, ^server_frame} = :gen_tcp.recv(ctx.client, byte_size(server_frame), 2_000)

      :ok = :gen_tcp.close(ctx.client)
      assert :ok = await_owner_task(relay_task, 5_000)
    end

    # F50: OTP's client ticket store belongs to the node and picks a ticket
    # by SNI alone, so a resuming dial would take over a session another
    # tenant made with its client certificate or its own trust settings
    # (`UpstreamTlsResumption`). A plain `:ssl` client that resumes leaves a
    # ticket for this listener first; the upgrade's dial must not use it.
    test "does not resume a TLS session another client left a ticket for", ctx do
      fx = MtlsFixtures.fixtures()

      {:ok, listener} =
        :ssl.listen(0,
          certs_keys: [%{cert: fx.server.cert_der, key: fx.server.key}],
          verify: :verify_none,
          versions: [:"tlsv1.3"],
          session_tickets: :stateless,
          active: false,
          mode: :binary,
          reuseaddr: true
        )

      on_exit(fn -> :ssl.close(listener) end)
      {:ok, {_addr, port}} = :ssl.sockname(listener)

      resuming_client = fn ->
        task =
          Task.async(fn ->
            {:ok, tcp} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

            {:ok, socket} =
              :ssl.connect(
                tcp,
                [
                  verify: :verify_none,
                  server_name_indication: ~c"127.0.0.1",
                  versions: [:"tlsv1.3", :"tlsv1.2"],
                  session_tickets: :auto
                ],
                5_000
              )

            # The answer comes after the tickets on the wire, so they are stored.
            {:ok, "ready"} = :ssl.recv(socket, 5, 5_000)
            :ssl.close(socket)
          end)

        {:ok, accepted} = :ssl.transport_accept(listener, 5_000)
        {:ok, server_side} = :ssl.handshake(accepted, 5_000)
        resumed = :ssl.connection_information(server_side, [:session_resumption])
        :ok = :ssl.send(server_side, "ready")
        Task.await(task, 5_000)
        :ssl.close(server_side)
        resumed
      end

      assert {:ok, [session_resumption: false]} = resuming_client.()

      assert {:ok, [session_resumption: true]} = resuming_client.(),
             "the listener did not resume: the test would prove nothing"

      parsed = make_parsed_ws_get("127.0.0.1", port, "dGhlIHNhbXBsZSBub25jZQ==")

      state =
        ctx.proxy_inbound
        |> make_state()
        |> Map.merge(%{upstream_scheme: :https, upstream_tls_opts: [verify: :verify_none]})

      relay_task = run_upgrade_in_owner_task(state, parsed)

      {:ok, accepted} = :ssl.transport_accept(listener, 5_000)
      {:ok, upstream} = :ssl.handshake(accepted, 5_000)

      assert {:ok, [session_resumption: false]} =
               :ssl.connection_information(upstream, [:session_resumption])

      :ssl.close(upstream)
      :ok = :gen_tcp.close(ctx.client)
      _ = await_owner_task(relay_task, 5_000)
    end

    defp ssl_read_head(sock, acc) do
      if String.contains?(acc, "\r\n\r\n") do
        acc
      else
        {:ok, bytes} = :ssl.recv(sock, 0, 5_000)
        ssl_read_head(sock, acc <> bytes)
      end
    end
  end

  describe "malformed handshake" do
    setup :ws_loopback

    test "missing Sec-WebSocket-Key returns 400 inbound, never contacts upstream", ctx do
      # Build a parsed request that LACKS Sec-WebSocket-Key.
      raw =
        "GET /ws HTTP/1.1\r\n" <>
          "Host: #{ctx.upstream_host}:#{ctx.upstream_port}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Version: 13\r\n\r\n"

      parsed = %{
        raw: raw,
        headers: [
          {"host", "#{ctx.upstream_host}:#{ctx.upstream_port}"},
          {"upgrade", "websocket"},
          {"connection", "Upgrade"},
          {"sec-websocket-version", "13"}
        ],
        host: ctx.upstream_host,
        port: ctx.upstream_port
      }

      state = make_state(ctx.proxy_inbound)

      assert {:error, :invalid_ws_request} =
               WebSocketUpgrade.upgrade_and_relay(state, parsed)

      # Inbound got a 400.
      data = recv_all(ctx.client, 1_000)
      assert data =~ "HTTP/1.1 400 Bad Request"

      # Upstream listener still has nothing to accept (give a tiny grace).
      assert {:error, :timeout} =
               :gen_tcp.accept(ctx.upstream_listener, 50)
    end
  end

  describe "upstream refuses upgrade" do
    setup :ws_loopback

    test "non-101 response → upstream's actual response forwarded verbatim (W6.4)", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      state = make_state(ctx.proxy_inbound)

      task = run_upgrade_in_owner_task(state, parsed)

      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      _ = read_until_double_crlf(upstream_server_sock, 5_000)

      # Upstream declines the upgrade with a 401 + auth challenge — the client
      # must see THAT, not a synthetic 500, so it can complete the auth flow.
      :ok =
        :gen_tcp.send(
          upstream_server_sock,
          "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"x\"\r\nContent-Length: 0\r\n\r\n"
        )

      assert {:error, {:upstream_status, 401}} = await_owner_task(task, 5_000)

      data = recv_all(ctx.client, 1_000)
      # The upstream's real response head is forwarded verbatim (status + the
      # WWW-Authenticate header), not replaced by a synthetic 500.
      assert data =~ "HTTP/1.1 401 Unauthorized"
      assert data =~ "WWW-Authenticate: Basic"
    end
  end

  # Past a 101 the two sockets are relayed raw. A 101 to another protocol,
  # or an offer of one beside the WebSocket handshake, gave the client a
  # connection to the upstream no rule, usage plan or recording saw.
  describe "only a WebSocket handshake, only a WebSocket answer" do
    setup :ws_loopback

    defp answer_upgrade(ctx, response) do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      task = run_upgrade_in_owner_task(make_state(ctx.proxy_inbound), parsed)
      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      _ = read_until_double_crlf(upstream_server_sock, 5_000)
      :ok = :gen_tcp.send(upstream_server_sock, response)
      result = await_owner_task(task, 5_000)
      client_got = recv_all(ctx.client, 1_000)
      upstream_after = :gen_tcp.recv(upstream_server_sock, 0, 1_000)
      {result, client_got, upstream_after}
    end

    test "a 101 to another protocol is closed and answered 502", ctx do
      {result, client_got, upstream_after} =
        answer_upgrade(
          ctx,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n"
        )

      assert {:error, {:invalid_switch, {:not_websocket, "h2c"}}} = result
      assert client_got =~ "HTTP/1.1 502"
      refute client_got =~ "101"
      assert {:error, :closed} = upstream_after
    end

    test "a 101 whose Sec-WebSocket-Accept is not the key's is answered 502", ctx do
      {result, client_got, upstream_after} =
        answer_upgrade(
          ctx,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n"
        )

      assert {:error, {:invalid_switch, {:accept_mismatch, _}}} = result
      assert client_got =~ "HTTP/1.1 502"
      assert {:error, :closed} = upstream_after
    end

    test "a head a client could read another way is not relayed", ctx do
      {result, client_got, upstream_after} =
        answer_upgrade(ctx, "HTTP/1.1 403 No\nX-Hidden: 1\r\nContent-Length: 0\r\n\r\n")

      assert {:error, {:upstream_recv, :invalid_response_head}} = result
      assert client_got =~ ~r/\AHTTP\/1\.1 5\d\d/
      refute client_got =~ "X-Hidden"
      assert {:error, :closed} = upstream_after
    end

    test "nor one with a control character in a field", ctx do
      {result, client_got, _upstream_after} =
        answer_upgrade(ctx, "HTTP/1.1 403 No\r\nX-A: 1\nX-Hidden: 1\r\n\r\n")

      assert {:error, {:upstream_recv, :invalid_response_head}} = result
      refute client_got =~ "X-Hidden"
    end

    test "a 101 without Sec-WebSocket-Accept is answered 502", ctx do
      {result, client_got, _upstream_after} =
        answer_upgrade(
          ctx,
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        )

      assert {:error, {:invalid_switch, {:accept_mismatch, nil}}} = result
      assert client_got =~ "HTTP/1.1 502"
    end

    test "the handshake goes upstream with `Connection: Upgrade` and no h2c offer", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      parsed = %{
        parsed
        | headers_block:
            String.replace(
              parsed.headers_block,
              "Connection: Upgrade\r\n",
              "connection: Upgrade, HTTP2-Settings, keep-alive\r\n" <>
                "HTTP2-Settings: AAMAAABkAAQCAAAAAAIAAAAA\r\nKeep-Alive: timeout=5\r\n" <>
                "Connection: TE\r\nTE: trailers\r\n"
            )
      }

      task = run_upgrade_in_owner_task(make_state(ctx.proxy_inbound), parsed)
      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      head = read_until_double_crlf(upstream_server_sock, 5_000)

      assert head =~ "\r\nconnection: Upgrade\r\n"
      assert length(String.split(head, ~r/\r\nconnection:/i)) == 2
      refute head =~ ~r/http2-settings/i
      refute head =~ ~r/keep-alive/i
      refute head =~ ~r/\r\nte:/i
      assert head =~ "Upgrade: websocket\r\n"
      assert head =~ "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

      :ok = :gen_tcp.close(upstream_server_sock)
      _ = await_owner_task(task, 5_000)
    end

    test "a handshake with two Upgrade lines is refused with 400", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      parsed = %{parsed | headers: parsed.headers ++ [{"upgrade", "h2c"}]}

      assert {:error, :invalid_ws_request} =
               WebSocketUpgrade.upgrade_and_relay(make_state(ctx.proxy_inbound), parsed)

      assert recv_all(ctx.client, 1_000) =~ "HTTP/1.1 400 Bad Request"
      assert {:error, :timeout} = :gen_tcp.accept(ctx.upstream_listener, 50)
    end

    test "a handshake whose method is not GET is refused with 400", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      assert {:error, :invalid_ws_request} =
               WebSocketUpgrade.upgrade_and_relay(
                 make_state(ctx.proxy_inbound),
                 %{parsed | method: "DELETE"}
               )

      assert recv_all(ctx.client, 1_000) =~ "HTTP/1.1 400 Bad Request"
      assert {:error, :timeout} = :gen_tcp.accept(ctx.upstream_listener, 50)
    end
  end

  describe "Sec-WebSocket-Version negotiation (W6.8)" do
    setup :ws_loopback

    test "non-13 version is forwarded; upstream's 426 comes back verbatim", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==",
          version: "8"
        )

      state = make_state(ctx.proxy_inbound)
      task = run_upgrade_in_owner_task(state, parsed)

      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      head = read_until_double_crlf(upstream_server_sock, 5_000)

      # The client's version reaches the upstream unchanged — negotiation is
      # the upstream's job, not a proxy-local 400.
      assert head =~ "Sec-WebSocket-Version: 8"

      :ok =
        :gen_tcp.send(
          upstream_server_sock,
          "HTTP/1.1 426 Upgrade Required\r\nSec-WebSocket-Version: 13\r\nContent-Length: 0\r\n\r\n"
        )

      assert {:error, {:upstream_status, 426}} = await_owner_task(task, 5_000)

      data = recv_all(ctx.client, 1_000)
      assert data =~ "HTTP/1.1 426 Upgrade Required"
      assert data =~ "Sec-WebSocket-Version: 13"
    end

    test "missing version header is still refused with 400", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==",
          version: nil
        )

      state = make_state(ctx.proxy_inbound)

      assert {:error, :invalid_ws_request} = WebSocketUpgrade.upgrade_and_relay(state, parsed)

      data = recv_all(ctx.client, 1_000)
      assert data =~ "HTTP/1.1 400 Bad Request"
    end

    test "a handshake that declares a body is refused with 400", ctx do
      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==")

      parsed = %{parsed | headers: [{"content-length", "5"} | parsed.headers]}
      state = make_state(ctx.proxy_inbound)

      assert {:error, :invalid_ws_request} = WebSocketUpgrade.upgrade_and_relay(state, parsed)

      data = recv_all(ctx.client, 1_000)
      assert data =~ "HTTP/1.1 400 Bad Request"
    end
  end

  describe "post-101 carryover seeding (W6.5)" do
    alias Alternera.Proxy.WebSocketFrameRecorder

    test "carryover bytes are handed to the relay, NOT fed in this process" do
      recorder = WebSocketFrameRecorder.new("session-w65", :server_to_client)

      # Upstream coalesced the first half of a text frame with its 101 head.
      frame = <<0x81, 0x05, "hello"::binary>>
      carryover = binary_part(frame, 0, 3)

      opts = WebSocketUpgrade.seed_u2c_carryover([u2c_recorder: recorder], carryover)

      # The recorder is passed through UNTOUCHED: it is fed by the relay's
      # direction process, which is the process that must own any zlib stream
      # the first compressed frame opens.
      assert Keyword.fetch!(opts, :u2c_recorder) == recorder
      assert Keyword.fetch!(opts, :u2c_seed_bytes) == carryover
    end

    test "the relay feeds the seed so the recorder doesn't start mid-frame" do
      test_pid = self()

      recorder =
        WebSocketFrameRecorder.new("session-w65c", :server_to_client,
          record_fun: fn _ref, _dir, type, payload, meta ->
            send(test_pid, {:recorded, type, payload, meta})
          end
        )

      frame = <<0x81, 0x05, "hello"::binary>>
      carryover = binary_part(frame, 0, 3)
      remainder = binary_part(frame, 3, byte_size(frame) - 3)

      # What WebSocketRelay does with :u2c_seed_bytes, inside the direction
      # process: seed first, then the live bytes — the message completes
      # cleanly instead of the recorder mis-parsing from mid-payload.
      seeded = WebSocketFrameRecorder.feed(recorder, carryover)
      refute seeded.dead
      assert seeded.buffer == <<>>
      assert seeded.frame.remaining == 4

      completed = WebSocketFrameRecorder.feed(seeded, remainder)
      refute completed.dead
      assert completed.buffer == <<>>
      assert_receive {:recorded, :text, "hello", %{total_size: 5, truncated?: false}}
    end

    test "a permessage-deflate recorder survives being seeded and then fed elsewhere" do
      # The regression: `seed_*_carryover` used to FEED the recorder in the
      # connection process. A compressed carryover frame opened the zlib
      # stream there, and the relay's direction process then failed every
      # inflate with `:not_on_controlling_process` — the session recorded
      # nothing (216/216 sessions, 2026-08-22).
      test_pid = self()

      recorder =
        WebSocketFrameRecorder.new("session-w65-pmd", :server_to_client,
          pmd: true,
          record_fun: fn _ref, _dir, type, payload, _meta ->
            send(test_pid, {:recorded, type, payload})
          end
        )

      # A complete permessage-deflate text frame: FIN + RSV1 + opcode 1.
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      deflated = z |> :zlib.deflate("hello", :sync) |> IO.iodata_to_binary()
      :ok = :zlib.close(z)
      payload = binary_part(deflated, 0, byte_size(deflated) - 4)
      carryover = <<0xC1, byte_size(payload)::8, payload::binary>>

      opts = WebSocketUpgrade.seed_u2c_carryover([u2c_recorder: recorder], carryover)

      # Feed it where the relay does — in the direction process, not here.
      parent = self()

      spawn_link(fn ->
        fed =
          WebSocketFrameRecorder.feed(
            Keyword.fetch!(opts, :u2c_recorder),
            Keyword.fetch!(opts, :u2c_seed_bytes)
          )

        send(parent, {:fed, fed.dead})
      end)

      assert_receive {:fed, dead}, 2_000
      refute dead, "recording died on the seeded compressed frame"
      assert_receive {:recorded, :text, "hello"}
    end

    test "empty carryover and missing recorder are no-ops" do
      recorder = WebSocketFrameRecorder.new("session-w65b", :server_to_client)

      assert [u2c_recorder: ^recorder] =
               WebSocketUpgrade.seed_u2c_carryover([u2c_recorder: recorder], <<>>)

      assert [] = WebSocketUpgrade.seed_u2c_carryover([], "leftover")
    end
  end

  describe "absolute-form ws:// target from a forward-proxy client" do
    setup :ws_loopback

    test "forwards the upgrade request line to upstream in origin-form", ctx do
      target = "ws://#{ctx.upstream_host}:#{ctx.upstream_port}/websocket/echo?x=1"

      parsed =
        make_parsed_ws_get(ctx.upstream_host, ctx.upstream_port, "dGhlIHNhbXBsZSBub25jZQ==",
          target: target
        )

      state = make_state(ctx.proxy_inbound)
      relay_task = run_upgrade_in_owner_task(state, parsed)

      {:ok, upstream_server_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      head = read_until_double_crlf(upstream_server_sock, 5_000)
      assert String.starts_with?(head, "GET /websocket/echo?x=1 HTTP/1.1\r\n")

      :ok =
        :gen_tcp.send(
          upstream_server_sock,
          "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
        )

      _ = read_until_double_crlf(ctx.client, 5_000)
      :ok = :gen_tcp.close(ctx.client)
      assert :ok = await_owner_task(relay_task, 5_000)
    end
  end

  describe "recorded upstream URLs" do
    # Regression: a forward-proxy client (curl -x ... ws://host:port/path)
    # puts the absolute ws:// URI on the request line. The recorder used to
    # prefix it with scheme://host:port, storing
    # `ws://localhost:18090ws://localhost:18090/websocket/echo`.
    defp url_parsed(target),
      do: %{target: target, host: "localhost", port: 18_090, headers: []}

    test "absolute-form ws:// target records a single, well-formed session URL" do
      parsed = url_parsed("ws://localhost:18090/websocket/echo")

      assert WebSocketUpgrade.websocket_session_url(%{upstream_scheme: :http}, parsed) ==
               "ws://localhost:18090/websocket/echo"
    end

    test "origin-form target is unchanged" do
      parsed = url_parsed("/websocket/echo")

      assert WebSocketUpgrade.websocket_session_url(%{upstream_scheme: :http}, parsed) ==
               "ws://localhost:18090/websocket/echo"
    end

    test "query string is split off the session URL for absolute-form targets" do
      parsed = url_parsed("ws://localhost:18090/websocket/echo?token=abc")

      assert WebSocketUpgrade.websocket_session_url(%{upstream_scheme: :http}, parsed) ==
               "ws://localhost:18090/websocket/echo"
    end

    test "wss://, http(s):// and mixed-case schemes are normalized" do
      for target <- [
            "wss://localhost:18090/websocket/echo",
            "WS://localhost:18090/websocket/echo",
            "http://localhost:18090/websocket/echo",
            "https://localhost:18090/websocket/echo"
          ] do
        assert WebSocketUpgrade.websocket_session_url(
                 %{upstream_scheme: :https},
                 url_parsed(target)
               ) ==
                 "wss://localhost:18090/websocket/echo",
               "target #{inspect(target)}"
      end
    end

    test "absolute-form target with no path records `/`" do
      parsed = url_parsed("ws://localhost:18090")

      assert WebSocketUpgrade.websocket_session_url(%{upstream_scheme: :http}, parsed) ==
               "ws://localhost:18090/"
    end

    test "upgrade exchange row URL is not doubled either" do
      parsed = url_parsed("ws://localhost:18090/websocket/echo")

      assert WebSocketUpgrade.upgrade_exchange_url(%{upstream_scheme: :http}, parsed) ==
               "http://localhost:18090/websocket/echo"
    end
  end

  describe "upstream connect failure" do
    setup :proxy_inbound_only

    test "no listener at upstream port → 502 inbound", ctx do
      # Pick a port nothing is listening on. Listen on 0, get the port,
      # immediately close — the port is then almost certainly free in
      # this PID's window.
      {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, dead_port} = :inet.port(l)
      :ok = :gen_tcp.close(l)

      parsed = make_parsed_ws_get("127.0.0.1", dead_port, "dGhlIHNhbXBsZSBub25jZQ==")
      state = make_state(ctx.proxy_inbound)

      assert {:error, {:upstream_connect, _reason}} =
               WebSocketUpgrade.upgrade_and_relay(state, parsed)

      data = recv_all(ctx.client, 1_000)
      assert data =~ "HTTP/1.1 502 Bad Gateway"
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp ws_loopback(_ctx) do
    {proxy_inbound, client} = socket_pair()
    {:ok, upstream_listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, upstream_port} = :inet.port(upstream_listener)

    on_exit(fn ->
      _ = try_close(proxy_inbound)
      _ = try_close(client)
      _ = try_close(upstream_listener)
    end)

    %{
      proxy_inbound: proxy_inbound,
      client: client,
      upstream_listener: upstream_listener,
      upstream_host: "127.0.0.1",
      upstream_port: upstream_port
    }
  end

  defp proxy_inbound_only(_ctx) do
    {proxy_inbound, client} = socket_pair()

    on_exit(fn ->
      _ = try_close(proxy_inbound)
      _ = try_close(client)
    end)

    %{proxy_inbound: proxy_inbound, client: client}
  end

  # Build a pair of TCP sockets that are connected to each other on
  # loopback. The first returned is the "server side" (the proxy's
  # inbound socket — the side it sends to), the second is the "client
  # side" (driven by the test).
  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
      :gen_tcp.close(listener)
    end)

    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)

    server =
      receive do
        {^ref, s} -> s
      after
        5_000 -> raise "accept timeout"
      end

    {server, client}
  end

  defp make_state(proxy_inbound) do
    %{
      inbound_socket: proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: nil,
      upstream_scheme: :http,
      # Pin the relay half-close grace to a tiny value so teardown (which
      # happens after all frame assertions) doesn't eat the production 2000ms
      # grace on every case. Prod state never sets this key.
      ws_drain_timeout_ms: 100
    }
  end

  defp make_parsed_ws_get(host, port, key, opts \\ []) do
    # `:version` — Sec-WebSocket-Version value; `nil` omits the header
    # entirely (W6.8 coverage). Defaults to "13".
    ws_version = Keyword.get(opts, :version, "13")

    version_line =
      if ws_version, do: "Sec-WebSocket-Version: #{ws_version}\r\n", else: ""

    version_headers =
      if ws_version, do: [{"sec-websocket-version", ws_version}], else: []

    # `headers_block` is everything after the request line (headers + the
    # terminating blank line) — `WebSocketUpgrade.upstream_request_bytes/1`
    # rebuilds the request line in origin-form and prepends it to this.
    headers_block =
      "Host: #{host}:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\n" <>
        version_line <> "\r\n"

    target = Keyword.get(opts, :target, "/ws")
    raw = "GET #{target} HTTP/1.1\r\n" <> headers_block

    %{
      raw: raw,
      method: "GET",
      target: target,
      version: "HTTP/1.1",
      headers_block: headers_block,
      headers:
        [
          {"host", "#{host}:#{port}"},
          {"upgrade", "websocket"},
          {"connection", "Upgrade"},
          {"sec-websocket-key", key}
        ] ++ version_headers,
      host: host,
      port: port
    }
  end

  defp read_until_double_crlf(sock, timeout_ms) do
    do_read_until_double_crlf(sock, <<>>, timeout_ms)
  end

  defp do_read_until_double_crlf(sock, acc, timeout_ms) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        binary_part(acc, 0, pos + 4)

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, chunk} -> do_read_until_double_crlf(sock, acc <> chunk, timeout_ms)
          {:error, reason} -> raise "recv failed: #{inspect(reason)} acc=#{inspect(acc)}"
        end
    end
  end

  # Wait up to `timeout_ms` for the response to *start*, then drain whatever
  # follows with a short idle grace. The peer keeps the socket open on these
  # error paths, so blocking the full `timeout_ms` on the trailing recv (which
  # can never return more data) just added ~1s of dead time per call.
  defp recv_all(sock, timeout_ms) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, chunk} -> do_recv_all(sock, chunk, 100)
      {:error, _} -> <<>>
    end
  end

  defp do_recv_all(sock, acc, timeout_ms) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, chunk} -> do_recv_all(sock, acc <> chunk, timeout_ms)
      {:error, _} -> acc
    end
  end

  defp try_close(sock) do
    :gen_tcp.close(sock)
  catch
    _, _ -> :ok
  end

  # Spawn an owner process for the proxy_inbound socket, transfer it,
  # then run upgrade_and_relay inside that process. Returns a
  # `{pid, ref}` handle the test can await on. We can't use Task.async
  # because Task processes run inside the test PID's monitor — but the
  # caller of `relay/3` (which calls `controlling_process`) needs to be
  # the *current owner* of the socket, which means we must transfer
  # ownership BEFORE the relay invocation.
  defp run_upgrade_in_owner_task(state, parsed) do
    parent = self()
    ref = make_ref()
    go_ref = make_ref()

    pid =
      spawn(fn ->
        # Block until the parent has transferred ownership of the
        # inbound socket. `WebSocketRelay.relay/3` calls
        # `controlling_process` on it inside the upgrade flow, which
        # requires this process to be the current owner.
        receive do
          {^go_ref, :go} -> :ok
        after
          5_000 -> exit(:no_go_signal)
        end

        result = WebSocketUpgrade.upgrade_and_relay(state, parsed)
        send(parent, {ref, result})
      end)

    :ok = :gen_tcp.controlling_process(state.inbound_socket, pid)
    send(pid, {go_ref, :go})

    {pid, ref}
  end

  defp await_owner_task({_pid, ref}, timeout_ms) do
    receive do
      {^ref, result} -> result
    after
      timeout_ms -> flunk("upgrade task did not complete within #{timeout_ms}ms")
    end
  end
end
