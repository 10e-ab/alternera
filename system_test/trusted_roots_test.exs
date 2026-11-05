# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.TrustedRootsTest do
  @moduledoc """
  The trust store end to end: a certificate taken out of a tenant's trust
  stops that tenant's upstream HTTPS traffic at once, including over a
  connection the proxy already holds open, and putting it back lets the
  traffic through again. Requests go to the proxy in absolute form
  (`GET https://…`), so the proxy dials and verifies the upstream itself;
  a CONNECT from a tenant with no active CA would be an unverified tunnel.

    * A local upstream (TestServer) under its own CA, uploaded as the
      tenant's custom CA: blocking that CA, or the server's own
      certificate, for the tenant refuses the dial (502); unblocking lets
      it through.
    * A public HTTPS site in the default "Verify with trusted roots" mode:
      turning off, for the tenant, the root of the host's store that its
      chain ends at refuses the dial; turning it back on lets it through.
      Needs outbound network; skipped when the site cannot be reached.

  The harness holds tenant keys only, so it uses the tenant's own routes
  (`/tenants/:tenant_id/trusted-roots`); the installation's switches run
  the same code (`AlterneraProxy.SSL.TrustStore`) and are covered by the
  unit and LiveView tests.

  Run with: ./system_test/run_system_test.sh system_test/trusted_roots_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @api "http://127.0.0.1:#{@phoenix_port}/api"
  @public_host "example.com"
  @proxy_host String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1"))
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    tenant = SystemTestHelper.get_system_test_tenant()
    original_skip_hosts = tenant.ssl_skip_verification_hostnames || []
    original_mode = tenant.ssl_verification_mode || :verify_peer

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: to_string(original_mode),
        ssl_skip_verification_hostnames: original_skip_hosts
      })
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    %{tenant: tenant, api_key: SystemTestHelper.get_system_test_api_key()}
  end

  describe "a tenant's custom CA" do
    setup %{tenant: tenant, api_key: api_key} do
      TestServer.start(scheme: :https)

      suite = TestServer.x509_suite()
      [ca_der | _] = suite.cacerts
      ca_pem = :public_key.pem_encode([{:Certificate, ca_der, :not_encrypted}])

      ca_id =
        mcp_call(
          "create_upstream_ca_cert",
          %{name: "Trusted roots system test CA", cert_pem: ca_pem},
          api_key
        )
        |> Map.fetch!("id")

      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer_custom_ca",
          ssl_skip_verification_hostnames: []
        })

      on_exit(fn ->
        clear_tenant_blocklist(tenant.id, api_key)
        mcp_call("delete_upstream_ca_cert", %{certificate_id: ca_id}, api_key)
      end)

      Process.sleep(300)
      %{ca_pem: ca_pem, leaf_der: X509.Certificate.to_der(suite.valid)}
    end

    test "blocking the CA stops the traffic, unblocking lets it through", ctx do
      %{tenant: tenant, api_key: api_key, ca_pem: ca_pem} = ctx
      url = through_twice()

      # Through first, so the proxy holds a verified connection open.
      assert {:ok, 200} = proxy_get(url)

      id = block_for_tenant(tenant.id, api_key, ca_pem)
      assert_refused(url)

      unblock_for_tenant(tenant.id, api_key, id)
      assert {:ok, 200} = proxy_get(url)
    end

    test "blocking the server's own certificate stops the traffic", ctx do
      %{tenant: tenant, api_key: api_key, leaf_der: leaf_der} = ctx
      url = through_twice()
      fingerprint = :sha256 |> :crypto.hash(leaf_der) |> Base.encode16(case: :lower)

      assert {:ok, 200} = proxy_get(url)

      id = block_for_tenant(tenant.id, api_key, fingerprint)
      assert_refused(url)

      unblock_for_tenant(tenant.id, api_key, id)
      assert {:ok, 200} = proxy_get(url)
    end
  end

  describe "the host's roots, verify with trusted roots" do
    setup %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: []
        })

      Process.sleep(300)
      :ok
    end

    @tag :external_network
    test "turning off the root a site's chain ends at stops the traffic", ctx do
      %{tenant: tenant, api_key: api_key} = ctx
      url = "https://#{@public_host}/"

      with {:ok, status} when status in 200..399 <- reachable(url),
           [_ | _] = anchors <- anchoring_roots(@public_host, tenant.id, api_key) do
        on_exit(fn ->
          for fp <- anchors, do: set_trusted(tenant.id, api_key, fp, true)
        end)

        for fp <- anchors, do: set_trusted(tenant.id, api_key, fp, false)
        assert_refused(url)

        for fp <- anchors, do: set_trusted(tenant.id, api_key, fp, true)

        assert {:ok, status} = proxy_get(url)
        assert status in 200..399
      else
        {:error, reason} ->
          Logger.info(
            "[trusted_roots] #{@public_host} unreachable (#{inspect(reason)}); skipping the root check"
          )

        [] ->
          flunk("no root of the proxy host's store anchors #{@public_host}'s chain")

        {:ok, status} ->
          flunk("#{@public_host} answered #{status} through the proxy before any change")
      end
    end
  end

  ## ── helpers ───────────────────────────────────────────────────────────

  # Two requests reach the server, before and after the block; the refused
  # one between them never gets past the handshake.
  defp through_twice do
    for _ <- 1..2,
        do: TestServer.add("/trusted-roots", via: :get, to: &Plug.Conn.send_resp(&1, 200, "ok"))

    TestServer.url("/trusted-roots")
  end

  defp assert_refused(url) do
    assert {:ok, 502} = proxy_get(url),
           "Expected 502 once the certificate is out of trust"
  end

  # The public site may be down or the machine offline: one try straight
  # through the proxy decides whether the root check runs at all.
  defp reachable(url) do
    case proxy_get(url) do
      {:ok, status} when status in 200..399 -> {:ok, status}
      {:ok, status} -> {:error, {:status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  # An absolute-form `GET https://…` to the proxy, not a CONNECT: a CONNECT
  # from a tenant with no active CA is a passthrough tunnel the proxy never
  # verifies, while this makes the proxy dial and verify the upstream itself.
  defp proxy_get(url) do
    uri = URI.parse(url)
    tcp_opts = [:binary, active: false] ++ TestIdentity.bind_opts(:primary)

    with {:ok, socket} <- :gen_tcp.connect(@proxy_host, @proxy_port, tcp_opts, 10_000) do
      request =
        "GET #{url} HTTP/1.1\r\n" <>
          "Host: #{uri.authority}\r\n" <>
          "Connection: close\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <>
          "\r\n"

      :ok = :gen_tcp.send(socket, request)
      response = recv_all(socket, <<>>)
      :gen_tcp.close(socket)

      case Regex.run(~r"\AHTTP/1\.[01] (\d{3})", response) do
        [_, code] -> {:ok, String.to_integer(code)}
        nil -> {:error, {:no_status_line, binary_part(response, 0, min(byte_size(response), 80))}}
      end
    end
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 20_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, _closed_or_timeout} -> acc
    end
  end

  # The roots of this machine's store that the site's chain ends at, as
  # fingerprints the tenant view lists (the proxy reads the same host
  # store when it runs on this machine). A cross-signed chain can end at
  # more than one root, so every issuer of a presented certificate counts.
  defp anchoring_roots(host, tenant_id, api_key) do
    chain = presented_chain(host)
    roots = :public_key.cacerts_get()

    anchors =
      for {:cert, der, _otp} <- roots,
          Enum.any?(chain, &:public_key.pkix_is_issuer(&1, der)),
          into: MapSet.new(),
          do: :sha256 |> :crypto.hash(der) |> Base.encode16(case: :lower)

    listed =
      tenant_view(tenant_id, api_key)
      |> Map.fetch!("roots")
      |> Enum.filter(& &1["trusted"])
      |> MapSet.new(& &1["fingerprint"])

    anchors |> MapSet.intersection(listed) |> MapSet.to_list()
  end

  # The certificates the site presents, collected as OTP verifies them
  # against this machine's store.
  defp presented_chain(host) do
    parent = self()

    verify_fun =
      {fn
         cert, :valid, state -> send(parent, {:chain_cert, cert}) && {:valid, state}
         cert, :valid_peer, state -> send(parent, {:chain_cert, cert}) && {:valid, state}
         _cert, {:extension, _}, state -> {:unknown, state}
         _cert, reason, _state -> {:fail, reason}
       end, nil}

    {:ok, socket} =
      :ssl.connect(
        String.to_charlist(host),
        443,
        [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          server_name_indication: String.to_charlist(host),
          verify_fun: verify_fun
        ],
        10_000
      )

    :ssl.close(socket)
    collect_chain([])
  end

  defp collect_chain(acc) do
    receive do
      {:chain_cert, cert} -> collect_chain([cert | acc])
    after
      0 -> acc
    end
  end

  defp tenant_view(tenant_id, api_key) do
    %{status: 200, body: body} =
      Req.get!("#{@api}/tenants/#{tenant_id}/trusted-roots", headers: headers(api_key))

    body
  end

  defp set_trusted(tenant_id, api_key, fingerprint, trusted) do
    %{status: 201} =
      Req.post!("#{@api}/tenants/#{tenant_id}/trusted-roots/trust",
        headers: headers(api_key),
        body: Jason.encode!(%{data: %{fingerprint: fingerprint, trusted: trusted}})
      )

    Process.sleep(200)
  end

  defp block_for_tenant(tenant_id, api_key, certificate) do
    %{status: 201, body: %{"id" => id}} =
      Req.post!("#{@api}/tenants/#{tenant_id}/trusted-roots/blocked",
        headers: headers(api_key),
        body: Jason.encode!(%{data: %{certificate: certificate, note: "system test"}})
      )

    Process.sleep(200)
    id
  end

  defp unblock_for_tenant(tenant_id, api_key, id) do
    %{status: 200} =
      Req.delete!("#{@api}/tenants/#{tenant_id}/trusted-roots/blocked/#{id}",
        headers: headers(api_key)
      )

    Process.sleep(200)
  end

  defp clear_tenant_blocklist(tenant_id, api_key) do
    for %{"id" => id, "note" => "system test"} <- tenant_view(tenant_id, api_key)["blocked"] do
      unblock_for_tenant(tenant_id, api_key, id)
    end
  end

  defp headers(api_key),
    do: [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]

  defp mcp_call(tool, arguments, api_key) do
    %{status: 200, body: %{"result" => %{"content" => [%{"text" => text} | _]} = result}} =
      Req.post!("http://127.0.0.1:#{@phoenix_port}/mcp",
        json: %{
          jsonrpc: "2.0",
          id: System.unique_integer([:positive]),
          method: "tools/call",
          params: %{name: tool, arguments: %{input: arguments}}
        },
        headers: [{"authorization", "Bearer #{api_key}"}]
      )

    if result["isError"], do: raise("#{tool} failed: #{text}")

    case Jason.decode(text) do
      {:ok, parsed} -> parsed
      {:error, _} -> text
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
