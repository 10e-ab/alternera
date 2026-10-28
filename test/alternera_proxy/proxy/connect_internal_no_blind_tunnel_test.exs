defmodule AlterneraProxy.Proxy.ConnectInternalNoBlindTunnelTest do
  @moduledoc """
  A CONNECT from one of the proxy's own clients (`method: "internal"`: probes,
  token fetches, replay through the proxy) is always intercepted, because
  those clients do not verify the certificate inside the tunnel. When no leaf
  can be minted for the host, an ordinary client's CONNECT falls back to a
  blind tunnel; an internal client's must not, since its unverified TLS would
  then run against whatever answers at the upstream's address. It is refused.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.Connect

  # No such tenant, so no active CA: minting answers `{:error, :no_active_ca}`.
  @tenant_without_ca "00000000-0000-0000-0000-000000000000"

  setup do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    test_pid = self()

    acceptor =
      spawn(fn ->
        case :gen_tcp.accept(listener, 5_000) do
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

    %{port: port}
  end

  test "an internal client is refused with 502 and the upstream is not dialed", %{port: port} do
    client = connect_as(port, "internal")

    assert {:ok, response} = :gen_tcp.recv(client, 0, 2_000)
    assert response =~ "HTTP/1.1 502"
    refute_receive :upstream_accepted, 300
  end

  test "an ordinary client still gets the blind tunnel", %{port: port} do
    client = connect_as(port, "basic")

    assert {:ok, response} = :gen_tcp.recv(client, 0, 2_000)
    assert response =~ ~r{^HTTP/1\.1 200}
    assert_receive :upstream_accepted, 1_000
  end

  # Runs `Connect.handle_connect_request/3` on the server end of a loopback
  # pair, as the accept worker's handler does, and returns the client end.
  defp connect_as(port, method) do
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
      auth_info: %{method: method, tenant_id: @tenant_without_ca, record_exchange: false}
    }

    handler =
      AlterneraProxy.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :go -> Connect.handle_connect_request(server, request_data, 0)
        end
      end)

    :ok = :gen_tcp.controlling_process(server, handler)
    send(handler, :go)
    client
  end
end
