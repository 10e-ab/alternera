defmodule Alternera.Integration.ConnectFailedInnerHandshakeTest do
  @moduledoc """
  A `CONNECT` on the plain leg whose inner TLS handshake fails is closed
  (TLS-7 in `docs/PROXY_SECURITY_REVIEW.md`).

  The tenant asked for the host to be intercepted. A client that answered
  the `200` with bytes that are not a handshake used to be handed a blind
  tunnel to the upstream: unrecorded, past the rules, and the client's to
  ask for at will. The TLS leg already closed; the plain leg now does too.

  The harness is the one of `connect_internal_no_blind_tunnel_test.exs`:
  `Connect.handle_connect_request/3` on the server end of a loopback pair,
  with a listener standing in for the upstream that reports a dial.
  """

  # async: false — the leaf is minted by the node-wide certificate manager,
  # which reads the tenant's CA through the shared sandbox connection.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers, only: [create_tenant: 0]

  alias Alternera.Proxy.Connect
  alias Alternera.SSL.TenantCaProvisioner

  @moduletag :integration
  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant()
    {:ok, _ca} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    on_exit(fn -> File.rm_rf(Path.join("priv/ssl/tenants", tenant.id)) end)

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()

    acceptor =
      spawn(fn ->
        case :gen_tcp.accept(listener, 10_000) do
          {:ok, sock} ->
            send(test_pid, :upstream_accepted)
            _ = :gen_tcp.recv(sock, 0, 2_000)
            :gen_tcp.close(sock)

          {:error, _} ->
            :ok
        end
      end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
    end)

    %{tenant: tenant, port: port}
  end

  # A TLS record header (handshake, TLS 1.2) wrapping bytes that are no
  # ClientHello: the proxy commits to the inner handshake and it fails.
  @not_a_client_hello <<0x16, 0x03, 0x03, 0x00, 0x10>> <> :binary.copy(<<0xAA>>, 16)

  # A first byte that is neither TLS nor the start of an HTTP method.
  @unknown_protocol <<0x00, "not tls and not http", 0x00>>

  for {name, bytes} <- [
        {"bytes dressed as a handshake", @not_a_client_hello},
        {"a protocol the proxy does not know", @unknown_protocol}
      ] do
    test "#{name}: the tunnel is closed and the upstream is not dialed", ctx do
      client = connect(ctx.tenant.id, ctx.port)

      assert {:ok, response} = :gen_tcp.recv(client, 0, 5_000)
      assert response =~ ~r{^HTTP/1\.1 200}

      :ok = :gen_tcp.send(client, unquote(bytes))

      assert closed?(client), "the tunnel stayed open after the inner handshake failed"
      refute_receive :upstream_accepted, 500
    end
  end

  # The tunnel still opens (the user's decision: a CONNECT is not refused for
  # a certificate the proxy cannot make), and it is counted for the alert.
  test "a leaf that cannot be made is passed through and counted for the alert", ctx do
    [ca_key] = Path.wildcard("priv/ssl/tenants/#{ctx.tenant.id}/certificates/cert-*/ca-key.pem")
    File.write!(ca_key, "not a key")

    client = connect(ctx.tenant.id, ctx.port)
    assert {:ok, response} = :gen_tcp.recv(client, 0, 10_000)
    assert response =~ ~r{^HTTP/1\.1 200}
    assert_receive :upstream_accepted, 2_000

    assert [{{{:host, "127.0.0.1"}, _minute}, 1}] = uninspected(ctx.tenant.id)
  end

  test "a tenant with no CA passes through and is not counted", ctx do
    bare = create_tenant()
    client = connect(bare.id, ctx.port)
    assert {:ok, "HTTP/1.1 200" <> _} = :gen_tcp.recv(client, 0, 10_000)
    assert uninspected(bare.id) == []
  end

  defp uninspected(tenant_id) do
    tenant_id
    |> Alternera.CallCounts.uninspected(Alternera.CallCounts.minute_now() - 5)
    |> Enum.to_list()
  end

  # The peer may send a TLS alert before it closes.
  defp closed?(client) do
    case :gen_tcp.recv(client, 0, 5_000) do
      {:error, :closed} -> true
      {:ok, _alert} -> closed?(client)
      {:error, _other} -> false
    end
  end

  defp connect(tenant_id, port) do
    {:ok, pair_listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, pair_port} = :inet.port(pair_listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, pair_port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(pair_listener, 1_000)
    :gen_tcp.close(pair_listener)

    request_data = %{
      method: "CONNECT",
      uri: "127.0.0.1:#{port}",
      headers: [{"Host", "127.0.0.1:#{port}"}],
      client_ip: "127.0.0.1",
      user_id: nil,
      auth_info: %{method: "basic", tenant_id: tenant_id, record_exchange: false}
    }

    handler =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :go -> Connect.handle_connect_request(server, request_data, 0)
        end
      end)

    :ok = :gen_tcp.controlling_process(server, handler)
    send(handler, :go)
    client
  end
end
