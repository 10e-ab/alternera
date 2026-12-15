defmodule Alternera.Proxy.Streaming.WebSocketUpgradeTerminationTest do
  @moduledoc """
  Feature 038 on `Streaming.WebSocketUpgrade`: the upgrade exchange it records
  carries an explicit termination — `delivered` for the 101 (and for any
  upstream response forwarded verbatim), and who/why for the synthesized
  refusals — so that a NULL termination always means "pre-feature row".

  Harness mirrors `websocket_upgrade_test.exs` (loopback socket pair as the
  inbound side, a loopback listener as the upstream) with a REAL tenant so
  the recorder actually writes a row.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.WebSocketUpgrade
  alias Alternera.TrafficRepo

  @key "dGhlIHNhbXBsZSBub25jZQ=="

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)
    tenant = Alternera.TestHelpers.create_tenant(%{})

    {proxy_inbound, client} = socket_pair()
    {:ok, upstream_listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, upstream_port} = :inet.port(upstream_listener)

    on_exit(fn ->
      _ = try_close(proxy_inbound)
      _ = try_close(client)
      _ = try_close(upstream_listener)
    end)

    %{
      tenant: tenant,
      proxy_inbound: proxy_inbound,
      client: client,
      upstream_listener: upstream_listener,
      upstream_port: upstream_port
    }
  end

  test "a 101 upgrade records delivered", ctx do
    parsed = make_parsed_ws_get("127.0.0.1", ctx.upstream_port, @key)
    state = make_state(ctx.proxy_inbound, ctx.tenant)
    relay = run_upgrade_in_owner_task(state, parsed)

    {:ok, upstream_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
    _ = read_until_double_crlf(upstream_sock, 5_000)

    :ok =
      :gen_tcp.send(
        upstream_sock,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
          "Connection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
      )

    head = read_until_double_crlf(ctx.client, 5_000)
    assert String.starts_with?(head, "HTTP/1.1 101")

    row = fetch_row(ctx.tenant.id)
    assert row.status_code == 101
    assert is_nil(row.termination)
    assert row.termination_phase == nil
    assert row.termination_reason == nil

    :ok = :gen_tcp.close(ctx.client)
    assert :ok = await_owner_task(relay, 5_000)
  end

  test "an upstream non-101 forwarded verbatim records delivered", ctx do
    parsed = make_parsed_ws_get("127.0.0.1", ctx.upstream_port, @key)
    state = make_state(ctx.proxy_inbound, ctx.tenant)
    relay = run_upgrade_in_owner_task(state, parsed)

    {:ok, upstream_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
    _ = read_until_double_crlf(upstream_sock, 5_000)

    :ok =
      :gen_tcp.send(upstream_sock, "HTTP/1.1 426 Upgrade Required\r\nContent-Length: 0\r\n\r\n")

    data = recv_all(ctx.client, 2_000)
    assert data =~ "HTTP/1.1 426"
    _ = await_owner_task(relay, 5_000)

    row = fetch_row(ctx.tenant.id)
    assert row.status_code == 426
    assert is_nil(row.termination)
  end

  test "a malformed handshake records proxy_refused / request_framing", ctx do
    parsed = %{
      raw:
        "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:#{ctx.upstream_port}\r\n" <>
          "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n",
      # The door's parsed request always carries its method; the exchange is
      # recorded under it.
      method: "GET",
      headers: [
        {"host", "127.0.0.1:#{ctx.upstream_port}"},
        {"upgrade", "websocket"},
        {"connection", "Upgrade"},
        {"sec-websocket-version", "13"}
      ],
      host: "127.0.0.1",
      port: ctx.upstream_port
    }

    state = make_state(ctx.proxy_inbound, ctx.tenant)
    assert {:error, :invalid_ws_request} = WebSocketUpgrade.upgrade_and_relay(state, parsed)
    assert recv_all(ctx.client, 1_000) =~ "HTTP/1.1 400"

    row = fetch_row(ctx.tenant.id)
    assert row.status_code == 400
    assert row.termination == "proxy_refused"
    assert row.termination_phase == "awaiting_response_head"
    assert row.termination_reason == "request_framing"
  end

  test "an unreachable upstream records upstream_aborted / upstream_unreachable", ctx do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, dead_port} = :inet.port(l)
    :ok = :gen_tcp.close(l)

    parsed = make_parsed_ws_get("127.0.0.1", dead_port, @key)
    state = make_state(ctx.proxy_inbound, ctx.tenant)

    assert {:error, {:upstream_connect, _}} = WebSocketUpgrade.upgrade_and_relay(state, parsed)
    assert recv_all(ctx.client, 1_000) =~ "HTTP/1.1 502"

    row = fetch_row(ctx.tenant.id)
    assert row.status_code == 502
    assert row.termination == "upstream_aborted"
    assert row.termination_phase == "awaiting_response_head"
    assert row.termination_reason == "upstream_unreachable"
  end

  # The upgrade records the trace the door put on `parsed`
  # (from the client's `traceparent`), as the other recording paths do.
  test "the upgrade exchange records the request's trace", ctx do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, dead_port} = :inet.port(l)
    :ok = :gen_tcp.close(l)

    trace_id = Uniq.UUID.uuid7()

    parsed =
      "127.0.0.1"
      |> make_parsed_ws_get(dead_port, @key)
      |> Map.put(:trace_id, trace_id)

    state = make_state(ctx.proxy_inbound, ctx.tenant)

    assert {:error, {:upstream_connect, _}} = WebSocketUpgrade.upgrade_and_relay(state, parsed)
    assert recv_all(ctx.client, 1_000) =~ "HTTP/1.1 502"

    assert fetch_row(ctx.tenant.id).status_code == 502

    {:ok, %{rows: [[stored]]}} =
      TrafficRepo.query("SELECT trace_id FROM http_exchanges WHERE tenant_id = $1", [
        Ecto.UUID.dump!(ctx.tenant.id)
      ])

    assert Ecto.UUID.load!(stored) == trace_id
  end

  # ── helpers (mirroring websocket_upgrade_test.exs) ──────────────────

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, disp, phase, reason]]}} ->
        %{
          status_code: status,
          termination: disp,
          termination_phase: phase,
          termination_reason: reason
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    Alternera.TestHelpers.spawn_link_in_tree(fn ->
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

  defp make_state(proxy_inbound, tenant) do
    %{
      inbound_socket: proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      upstream_scheme: :http,
      ws_drain_timeout_ms: 100
    }
  end

  defp make_parsed_ws_get(host, port, key) do
    headers_block =
      "Host: #{host}:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n\r\n"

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
        {"sec-websocket-key", key},
        {"sec-websocket-version", "13"}
      ],
      host: host,
      port: port
    }
  end

  defp read_until_double_crlf(sock, timeout_ms, acc \\ <<>>) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        binary_part(acc, 0, pos + 4)

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, chunk} -> read_until_double_crlf(sock, timeout_ms, acc <> chunk)
          {:error, reason} -> raise "recv failed: #{inspect(reason)} acc=#{inspect(acc)}"
        end
    end
  end

  defp recv_all(sock, timeout_ms) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, chunk} -> do_recv_all(sock, chunk)
      {:error, _} -> <<>>
    end
  end

  defp do_recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 100) do
      {:ok, chunk} -> do_recv_all(sock, acc <> chunk)
      {:error, _} -> acc
    end
  end

  defp try_close(sock) do
    :gen_tcp.close(sock)
  catch
    _, _ -> :ok
  end

  defp run_upgrade_in_owner_task(state, parsed) do
    parent = self()
    ref = make_ref()
    go_ref = make_ref()

    pid =
      Alternera.TestHelpers.spawn_in_tree(fn ->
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

  defp await_owner_task({_pid, ref}, timeout_ms) do
    receive do
      {^ref, result} -> result
    after
      timeout_ms -> flunk("upgrade task did not complete within #{timeout_ms}ms")
    end
  end
end
