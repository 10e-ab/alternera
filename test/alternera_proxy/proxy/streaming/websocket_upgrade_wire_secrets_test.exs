defmodule AlterneraProxy.Proxy.Streaming.WebSocketUpgradeWireSecretsTest do
  @moduledoc """
  The upgrade request leaves the proxy in `WebSocketUpgrade`: a secret
  reference a pipeline step stamped into it with the exchange's token is
  resolved at the write (`Pipelines.WireSecrets`), in the query and a
  header; one without the token goes out as written.

  async: false — the tenant and its variables are read by the upgrade's
  own process, which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Proxy.Streaming.WebSocketUpgrade

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    {proxy_inbound, client} = socket_pair()
    {:ok, upstream_listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, upstream_port} = :inet.port(upstream_listener)

    on_exit(fn ->
      for sock <- [proxy_inbound, client, upstream_listener], do: :gen_tcp.close(sock)
    end)

    %{
      proxy_inbound: proxy_inbound,
      client: client,
      upstream_listener: upstream_listener,
      upstream_port: upstream_port
    }
  end

  test "reach the upstream as the value, in the query and a header", ctx do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    token = WireSecrets.new_token()
    ref = WireSecrets.stamp("TOKEN", token)

    headers_block =
      "Host: 127.0.0.1:#{ctx.upstream_port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <>
        "Authorization: Bearer #{ref}\r\n" <>
        "X-Client: {{secret.TOKEN}}\r\n\r\n"

    target = "/ws?key=%7B%7Bsecret.TOKEN.#{token}%7D%7D"

    parsed = %{
      raw: "GET #{target} HTTP/1.1\r\n" <> headers_block,
      method: "GET",
      target: target,
      version: "HTTP/1.1",
      headers_block: headers_block,
      headers: [
        {"host", "127.0.0.1:#{ctx.upstream_port}"},
        {"upgrade", "websocket"},
        {"connection", "Upgrade"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"},
        {"authorization", "Bearer #{ref}"},
        {"x-client", "{{secret.TOKEN}}"}
      ],
      host: "127.0.0.1",
      port: ctx.upstream_port,
      secret_token: token
    }

    state = %{
      inbound_socket: ctx.proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: tenant.id,
      upstream_scheme: :http,
      ws_drain_timeout_ms: 100
    }

    task = run_upgrade_in_owner_task(state, parsed)

    {:ok, upstream_sock} = :gen_tcp.accept(ctx.upstream_listener, 5_000)
    head = read_until_double_crlf(upstream_sock, <<>>, 5_000)
    assert head =~ "GET /ws?key=s3cr3t-value HTTP/1.1\r\n"
    assert head =~ "Authorization: Bearer s3cr3t-value\r\n"
    assert head =~ "X-Client: {{secret.TOKEN}}\r\n"
    refute head =~ token

    :ok =
      :gen_tcp.send(
        upstream_sock,
        "HTTP/1.1 101 Switching Protocols\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n"
      )

    assert read_until_double_crlf(ctx.client, <<>>, 5_000) =~ "101 Switching Protocols"
    :ok = :gen_tcp.close(ctx.client)
    assert :ok = await_owner_task(task, 5_000)
  end

  # A pair of loopback sockets: the proxy's inbound side and the client's.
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

  defp read_until_double_crlf(sock, acc, timeout_ms) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        binary_part(acc, 0, pos + 4)

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, chunk} -> read_until_double_crlf(sock, acc <> chunk, timeout_ms)
          {:error, reason} -> raise "recv failed: #{inspect(reason)} acc=#{inspect(acc)}"
        end
    end
  end

  # The relay calls `controlling_process` on the inbound socket, so the
  # process running the upgrade must own it first (see `WebSocketUpgradeTest`).
  defp run_upgrade_in_owner_task(state, parsed) do
    parent = self()
    ref = make_ref()
    go_ref = make_ref()

    pid =
      spawn(fn ->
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
