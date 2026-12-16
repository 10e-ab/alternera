defmodule AlterneraWeb.OnDemandTlsControllerTest do
  @moduledoc """
  The web server's question before it issues a certificate during a
  handshake (`deploy/Caddyfile`, `on_demand_tls { ask }`): only a name this
  installation answers to gets one. Without the gate every name a client
  sent cost a key, a signature and stored files.
  """
  use AlterneraWeb.ConnCase, async: true

  alias AlterneraWeb.OnDemandTlsController

  defp ask(conn, domain), do: get(conn, "/on-demand-tls", %{"domain" => domain})

  defp an_interface_address do
    {:ok, interfaces} = :inet.getifaddrs()

    addresses =
      for {_name, options} <- interfaces,
          {:addr, {a, _, _, _} = address} <- options,
          a != 127,
          do: address

    List.first(addresses)
  end

  test "allows loopback and localhost", %{conn: conn} do
    assert ask(conn, "127.0.0.1").status == 200
    assert ask(conn, "::1").status == 200
    assert ask(conn, "localhost").status == 200
    assert ask(conn, "LOCALHOST").status == 200
  end

  test "allows the endpoint's own host, whatever its case", %{conn: conn} do
    host = AlterneraWeb.Endpoint.config(:url)[:host]

    assert ask(conn, host).status == 200
    assert ask(conn, String.upcase(host)).status == 200
  end

  test "allows an address of one of this host's interfaces", %{conn: conn} do
    case an_interface_address() do
      nil -> :ok
      address -> assert ask(conn, to_string(:inet.ntoa(address))).status == 200
    end
  end

  test "refuses a name the installation does not answer to", %{conn: conn} do
    for name <- ["random-a1b2c3.example", "evil.example.com", "localhost.example.com"] do
      conn = ask(conn, name)

      assert conn.status == 403, "#{inspect(name)} was allowed"
      assert conn.resp_body == ""
    end
  end

  test "refuses an address that is not this host's", %{conn: conn} do
    # TEST-NET-3 and the documentation prefix: never an interface's address.
    assert ask(conn, "203.0.113.77").status == 403
    assert ask(conn, "2001:db8::77").status == 403
  end

  test "a request with no domain is a bad request, and no permission", %{conn: conn} do
    assert get(conn, "/on-demand-tls").status == 400
    assert ask(conn, "").status == 400
  end

  test "allowed?/1 takes only a name" do
    refute OnDemandTlsController.allowed?(nil)
    refute OnDemandTlsController.allowed?(["localhost"])
    refute OnDemandTlsController.allowed?(%{"a" => "localhost"})
  end

  test "is never cached", %{conn: conn} do
    assert get_resp_header(ask(conn, "localhost"), "cache-control") == ["no-store"]
  end
end
