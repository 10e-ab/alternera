defmodule Alternera.Proxy.Streaming.WebSocketTelemetryTest do
  @moduledoc """
  Feature 033 (T003) — emission tests for the WebSocket relay telemetry
  added by contract C1 (`specs/033-metrics-rework/contracts/
  telemetry_events.md`).

  The WebSocket path (`WebSocketUpgrade` + `WebSocketRelay`) was entirely
  uninstrumented: a proxy relaying thousands of WS messages produced zero
  metrics. These tests drive a real upgrade + relay over a loopback socket
  pair (same harness shape as `websocket_upgrade_test.exs`) and assert the
  five new events:

    * `streaming.websocket.upgrade.stop`    — duration_us, tenant_id
    * `streaming.websocket.upgrade.failed`  — duration_us, reason, status
    * `streaming.websocket.session.start`   — tenant_id, session_id
    * `streaming.websocket.session.stop`    — bytes per direction, close_reason
    * `streaming.websocket.message`         — %{count: 1, bytes: n}, direction

  DataCase because the frame-recorder path (which carries the `message`
  events) needs a real tenant and a WS session row. The handlers are global,
  so every assertion takes only this test's tenant's events (`only:`).
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Alternera.TelemetryHelpers

  alias Alternera.Proxy.Streaming.WebSocketUpgrade

  @upgrade_stop [:alternera, :streaming, :websocket, :upgrade, :stop]
  @upgrade_failed [:alternera, :streaming, :websocket, :upgrade, :failed]
  @session_start [:alternera, :streaming, :websocket, :session, :start]
  @session_stop [:alternera, :streaming, :websocket, :session, :stop]
  @message [:alternera, :streaming, :websocket, :message]

  @all_events [@upgrade_stop, @upgrade_failed, @session_start, @session_stop, @message]

  setup do
    ref = attach(@all_events)
    tenant = create_tenant(%{})
    %{ref: ref, tenant: tenant, only: %{tenant_id: tenant.id}}
  end

  describe "successful upgrade + relay" do
    setup :ws_loopback

    test "emits upgrade.stop, session.start/stop and per-message events", ctx do
      parsed = ws_get(ctx.upstream_host, ctx.upstream_port)
      state = proxy_state(ctx.proxy_inbound, ctx.tenant.id)

      task = run_upgrade_in_owner(state, parsed)

      {:ok, upstream} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      _ = read_head(upstream, 5_000)
      :ok = :gen_tcp.send(upstream, ws_101_head())

      head = read_head(ctx.client, 5_000)
      assert String.starts_with?(head, "HTTP/1.1 101 Switching Protocols\r\n")

      # ── upgrade.stop: the 101 branch ────────────────────────────────
      assert {%{duration_us: upgrade_us}, upgrade_meta} =
               assert_event(ctx.ref, @upgrade_stop, only: ctx.only)

      assert is_integer(upgrade_us) and upgrade_us >= 0
      assert upgrade_meta.tenant_id == ctx.tenant.id
      assert upgrade_meta.direction_mode == :forward

      # ── session.start: before the relay takes over ──────────────────
      assert {_measurements, start_meta} = assert_event(ctx.ref, @session_start, only: ctx.only)
      assert start_meta.tenant_id == ctx.tenant.id
      assert is_binary(start_meta.session_id)

      # Relay is live — one masked client frame up, one server frame down.
      client_frame = masked_text_frame("hello")
      :ok = :gen_tcp.send(ctx.client, client_frame)
      assert {:ok, ^client_frame} = :gen_tcp.recv(upstream, byte_size(client_frame), 2_000)

      server_frame = <<0x81, 0x04, "pong"::binary>>
      :ok = :gen_tcp.send(upstream, server_frame)
      assert {:ok, ^server_frame} = :gen_tcp.recv(ctx.client, byte_size(server_frame), 2_000)

      # ── message: one per completed message, per direction ───────────
      # The relay sends a frame on before it feeds the recorder that emits
      # this, so the event can trail the bytes the test just read; a loaded
      # CI runner took longer than the default 1 s. The directions are two
      # processes, so either event may come first: both are taken as they come,
      # since a wait for one direction would throw the other's event away.
      messages =
        for _ <- 1..2, do: assert_event(ctx.ref, @message, timeout: 5_000, only: ctx.only)

      assert messages |> Enum.map(fn {_, meta} -> meta.direction end) |> Enum.sort() ==
               [:c2u, :u2c]

      Enum.each(messages, fn {measurements, meta} ->
        assert measurements.count == 1
        assert is_integer(measurements.bytes) and measurements.bytes > 0
        assert meta.tenant_id == ctx.tenant.id
      end)

      # ── session.stop: after the relay returns ───────────────────────
      :ok = :gen_tcp.close(ctx.client)
      assert :ok = await_owner(task, 5_000)

      assert {stop_measurements, stop_meta} =
               assert_event(ctx.ref, @session_stop, timeout: 5_000, only: ctx.only)

      assert is_integer(stop_measurements.duration_us) and stop_measurements.duration_us >= 0
      assert stop_measurements.bytes_c2u == byte_size(client_frame)
      assert stop_measurements.bytes_u2c == byte_size(server_frame)
      assert stop_meta.tenant_id == ctx.tenant.id
      assert stop_meta.session_id == start_meta.session_id
      assert stop_meta.close_reason != nil
    end
  end

  describe "refused upgrade" do
    setup :ws_loopback

    test "a malformed handshake emits upgrade.failed with reason and status", ctx do
      # No Sec-WebSocket-Key ⇒ 400, upstream never contacted.
      parsed = ws_get_without_key(ctx.upstream_host, ctx.upstream_port)
      state = proxy_state(ctx.proxy_inbound, ctx.tenant.id)

      assert {:error, :invalid_ws_request} = WebSocketUpgrade.upgrade_and_relay(state, parsed)

      assert {%{duration_us: duration_us}, meta} =
               assert_event(ctx.ref, @upgrade_failed, only: ctx.only)

      assert is_integer(duration_us) and duration_us >= 0
      assert meta.tenant_id == ctx.tenant.id
      assert meta.status == 400
      assert meta.reason == :invalid_ws_request

      refute_event(ctx.ref, @upgrade_stop, only: ctx.only)
      refute_event(ctx.ref, @session_start, only: ctx.only)
    end

    test "an upstream that declines the upgrade emits upgrade.failed", ctx do
      parsed = ws_get(ctx.upstream_host, ctx.upstream_port)
      state = proxy_state(ctx.proxy_inbound, ctx.tenant.id)

      task = run_upgrade_in_owner(state, parsed)

      {:ok, upstream} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
      _ = read_head(upstream, 5_000)

      :ok =
        :gen_tcp.send(
          upstream,
          "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )

      assert {:error, {:upstream_status, 200}} = await_owner(task, 5_000)

      assert {_measurements, meta} =
               assert_event(ctx.ref, @upgrade_failed, timeout: 5_000, only: ctx.only)

      assert meta.tenant_id == ctx.tenant.id
      assert meta.status == 200
      assert meta.reason == :upstream_status
    end
  end

  # ── harness ───────────────────────────────────────────────────────────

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

  defp proxy_state(proxy_inbound, tenant_id) do
    %{
      inbound_socket: proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: tenant_id,
      upstream_scheme: :http,
      ws_drain_timeout_ms: 100
    }
  end

  defp ws_get(host, port) do
    headers_block =
      "Host: #{host}:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
        "Sec-WebSocket-Version: 13\r\n\r\n"

    %{
      raw: "GET /ws HTTP/1.1\r\n" <> headers_block,
      method: "GET",
      target: "/ws",
      version: "HTTP/1.1",
      headers_block: headers_block,
      headers: [
        {"host", "#{host}:#{port}"},
        {"upgrade", "websocket"},
        {"connection", "Upgrade"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"}
      ],
      host: host,
      port: port
    }
  end

  defp ws_get_without_key(host, port) do
    parsed = ws_get(host, port)

    headers_block =
      "Host: #{host}:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Version: 13\r\n\r\n"

    %{
      parsed
      | raw: "GET /ws HTTP/1.1\r\n" <> headers_block,
        headers_block: headers_block,
        headers: Enum.reject(parsed.headers, fn {k, _} -> k == "sec-websocket-key" end)
    }
  end

  defp ws_101_head do
    "HTTP/1.1 101 Switching Protocols\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Connection: Upgrade\r\n" <>
      "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
  end

  # A client→server frame MUST be masked (RFC 6455 §5.3) or the frame
  # recorder discards it — and with it the `message` event under test.
  defp masked_text_frame(payload) do
    mask = <<0x01, 0x02, 0x03, 0x04>>
    masked = mask_payload(payload, mask, 0, <<>>)
    <<0x81, 0x80 + byte_size(payload), mask::binary, masked::binary>>
  end

  defp mask_payload(<<>>, _mask, _i, acc), do: acc

  defp mask_payload(<<byte, rest::binary>>, mask, i, acc) do
    key = :binary.at(mask, rem(i, 4))
    mask_payload(rest, mask, i + 1, acc <> <<Bitwise.bxor(byte, key)>>)
  end

  defp read_head(sock, timeout_ms), do: do_read_head(sock, <<>>, timeout_ms)

  defp do_read_head(sock, acc, timeout_ms) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        binary_part(acc, 0, pos + 4)

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, chunk} -> do_read_head(sock, acc <> chunk, timeout_ms)
          {:error, reason} -> raise "recv failed: #{inspect(reason)} acc=#{inspect(acc)}"
        end
    end
  end

  defp try_close(sock) do
    :gen_tcp.close(sock)
  catch
    _, _ -> :ok
  end

  # `WebSocketRelay.relay/3` calls `controlling_process` on the inbound
  # socket, so the invoking process must already own it.
  defp run_upgrade_in_owner(state, parsed) do
    parent = self()
    ref = make_ref()
    go_ref = make_ref()

    # In the test's tree, so the sandbox connection reaches the upgrade and
    # the relay and recorder it starts.
    callers = Alternera.ScopedEnv.caller_chain()

    pid =
      spawn(fn ->
        Process.put(:"$callers", callers)

        receive do
          {^go_ref, :go} -> :ok
        after
          5_000 -> exit(:no_go_signal)
        end

        send(parent, {ref, WebSocketUpgrade.upgrade_and_relay(state, parsed)})
      end)

    :ok = :gen_tcp.controlling_process(state.inbound_socket, pid)
    send(pid, {go_ref, :go})

    {pid, ref}
  end

  defp await_owner({_pid, ref}, timeout_ms) do
    receive do
      {^ref, result} -> result
    after
      timeout_ms -> flunk("upgrade task did not complete within #{timeout_ms}ms")
    end
  end
end
