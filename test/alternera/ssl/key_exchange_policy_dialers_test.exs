defmodule Alternera.SSL.KeyExchangePolicyDialersTest do
  @moduledoc """
  A tenant with Require enforced, dialing a server that has no post-quantum
  group, through the HTTP/2 and WebSocket dialers: each names the policy as
  the reason in the 502 body, as the HTTP/1.1 dialer does. The policy comes
  from the tenant's settings, the way the proxy reads it; the explicit TLS
  options only turn verification off for the test's own certificate.
  """
  use ExUnit.Case, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.Proxy.Streaming.H2Connector
  alias Alternera.Proxy.Streaming.WebSocketUpgrade
  alias Alternera.Proxy.UpstreamFailure
  alias Alternera.Settings

  @key "dGhlIHNhbXBsZSBub25jZQ=="

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)
    tenant = Alternera.TestHelpers.create_tenant(%{})

    {:ok, tenant} =
      Tenant.update(
        tenant,
        %{key_exchange_upstream: :require, key_exchange_upstream_report_only: false},
        authorize?: false
      )

    Settings.update_tenant_settings(tenant.id, tenant)

    %{server_config: server_config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        },
        client_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        }
      })

    classical_server =
      Keyword.take(server_config, [:cert, :key, :cacerts]) ++
        [supported_groups: [:x25519, :secp256r1]]

    %{tenant: tenant, port: serve(classical_server)}
  end

  test "an HTTP/2 dial is refused with the policy named", %{tenant: tenant, port: port} do
    assert {:error, reason} =
             H2Connector.open("localhost", port, :https,
               tenant_id: tenant.id,
               reverse_trusted?: true,
               connect_timeout_ms: 2_000,
               tls_opts: [verify: :verify_none]
             )

    assert UpstreamFailure.dial_failure_body("localhost", port, reason) =~
             "offered only a post-quantum key exchange"
  end

  # `supported_groups: []` is what Require hands `:ssl` on a runtime
  # without ML-KEM; the dial must fail closed and say so.
  test "an HTTP/2 dial on a runtime with no hybrid group says so", %{
    tenant: tenant,
    port: port
  } do
    assert {:error, reason} =
             H2Connector.open("localhost", port, :https,
               tenant_id: tenant.id,
               reverse_trusted?: true,
               connect_timeout_ms: 2_000,
               tls_opts: [verify: :verify_none, supported_groups: []]
             )

    assert UpstreamFailure.dial_failure_body("localhost", port, reason) =~
             "runtime offers no post-quantum key exchange"
  end

  test "a WebSocket upgrade answers 502 with the policy named", %{tenant: tenant, port: port} do
    {proxy_inbound, client} = socket_pair()

    state = %{
      inbound_socket: proxy_inbound,
      inbound_transport: :tcp,
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      upstream_scheme: :https,
      upstream_tls_opts: [verify: :verify_none],
      ws_drain_timeout_ms: 100
    }

    assert {:error, {:upstream_connect, _}} =
             WebSocketUpgrade.upgrade_and_relay(state, parsed_ws_get("localhost", port))

    response = recv_all(client, 2_000)
    assert response =~ "HTTP/1.1 502"
    assert response =~ "offered only a post-quantum key exchange"
  end

  defp serve(server_opts) do
    {:ok, listen} = :ssl.listen(0, server_opts ++ [active: false, reuseaddr: true])
    {:ok, {_, port}} = :ssl.sockname(listen)

    Alternera.TestHelpers.spawn_link_in_tree(fn ->
      {:ok, socket} = :ssl.transport_accept(listen, 5_000)
      _ = :ssl.handshake(socket, 5_000)
      Process.sleep(500)
    end)

    port
  end

  defp socket_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    {:ok, server} = :gen_tcp.accept(listener, 5_000)
    :gen_tcp.close(listener)
    {server, client}
  end

  defp parsed_ws_get(host, port) do
    headers_block =
      "Host: #{host}:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{@key}\r\nSec-WebSocket-Version: 13\r\n\r\n"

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
        {"sec-websocket-key", @key},
        {"sec-websocket-version", "13"}
      ],
      host: host,
      port: port
    }
  end

  defp recv_all(sock, timeout_ms) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, chunk} -> recv_rest(sock, chunk)
      {:error, _} -> <<>>
    end
  end

  defp recv_rest(sock, acc) do
    case :gen_tcp.recv(sock, 0, 100) do
      {:ok, chunk} -> recv_rest(sock, acc <> chunk)
      {:error, _} -> acc
    end
  end
end
