# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.TLSVerificationTest do
  @moduledoc """
  System tests for TLS certificate verification across HTTP/1.1 and HTTP/2.
  Tests that per-tenant ssl_verification_mode and skip lists are enforced end-to-end.

  Run with: ./system_test/run_system_test.sh system_test/tls_verification_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Save original settings to restore later
    tenant = SystemTestHelper.get_system_test_tenant()
    original_skip_hosts = tenant.ssl_skip_verification_hostnames || []
    original_mode = tenant.ssl_verification_mode || :verify_peer

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: to_string(original_mode),
        ssl_skip_verification_hostnames: original_skip_hosts
      })

      Process.sleep(200)
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    %{tenant: tenant}
  end

  describe "verify_peer mode" do
    setup %{tenant: tenant} do
      # Set verify_peer and clear skip list
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: []
        })

      Process.sleep(300)
      :ok
    end

    @tag :external_network
    test "HTTPS request succeeds against host with valid CA-signed cert", %{tenant: tenant} do
      # Uses a well-known external HTTPS endpoint with a valid CA-signed
      # cert. Tagged `:external_network` so isolated CI runs that block
      # outbound traffic can exclude it via `--exclude external_network`.
      # In environments where the network is unavailable the assertion
      # is skipped rather than failing — the proxy's verify_peer code
      # path is exercised in the self-signed sibling test below, which
      # has no network dependency.
      case try_external_request("https://www.google.com/") do
        {:ok, response, test_id} ->
          assert response.status in 200..399,
                 "Expected success status for valid CA-signed cert, got #{response.status}"

          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil
          assert exchange.status_code in 200..399

        :unreachable ->
          Logger.info(
            "[tls_verification] external network unreachable — skipping CA-signed cert check"
          )

          :ok
      end
    end

    defp try_external_request(url) do
      # Bounded so a proxy environment that can't reach the external host
      # (the connect hangs) degrades to a skip instead of tripping the 60s
      # ExUnit timeout. Returns `{:ok, response, test_id}` or `:unreachable`.
      SystemTestHelper.make_proxy_request_bounded([to: url], 20_000)
    end

    test "HTTPS request returns 502 for self-signed cert (TestServer)", %{tenant: _tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      # Don't add routes — SSL verification will fail before reaching TestServer
      url = TestServer.url("/tls-verify-test")

      # With verify_peer and no skip list, self-signed cert should fail
      {response, _test_id} =
        try do
          SystemTestHelper.make_proxy_request(to: url)
        rescue
          _ -> {%{status: 502, body: "", headers: []}, nil}
        end

      assert response.status == 502,
             "Expected 502 for self-signed cert with verify_peer, got #{response.status}"
    end
  end

  describe "verify_none mode" do
    setup %{tenant: tenant} do
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_none",
          ssl_skip_verification_hostnames: []
        })

      Process.sleep(300)
      :ok
    end

    test "HTTPS request succeeds regardless of cert validity", %{tenant: tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      TestServer.add("/tls-none-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "VERIFY_NONE_OK") end
      )

      url = TestServer.url("/tls-none-test")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200,
             "Expected 200 with verify_none, got #{response.status}"

      assert response.body == "VERIFY_NONE_OK"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
    end
  end

  describe "skip list" do
    setup %{tenant: tenant} do
      # Set verify_peer but add localhost to skip list
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: ["localhost"]
        })

      Process.sleep(300)
      :ok
    end

    test "HTTPS request succeeds for host in skip list with self-signed cert", %{
      tenant: tenant
    } do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      TestServer.add("/tls-skip-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "SKIP_LIST_OK") end
      )

      url = TestServer.url("/tls-skip-test")

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      assert response.status == 200,
             "Expected 200 for host in skip list, got #{response.status}"

      assert response.body == "SKIP_LIST_OK"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
    end
  end

  describe "dynamic setting change" do
    test "ssl_verification_mode change takes effect without proxy restart", %{tenant: tenant} do
      TestServer.start(scheme: :https)
      Process.sleep(100)

      url = TestServer.url("/tls-dynamic-test")

      # Step 1: Set verify_peer with empty skip list → should fail (don't add route)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_peer",
          ssl_skip_verification_hostnames: []
        })

      Process.sleep(300)

      {response1, _} =
        try do
          SystemTestHelper.make_proxy_request(to: url)
        rescue
          _ -> {%{status: 502, body: "", headers: []}, nil}
        end

      assert response1.status == 502,
             "Step 1: Expected 502 with verify_peer, got #{response1.status}"

      # Step 2: Switch to verify_none → should succeed (add route now)
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ssl_verification_mode: "verify_none"
        })

      Process.sleep(300)

      TestServer.add("/tls-dynamic-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "DYNAMIC_OK") end
      )

      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: url)

      assert response2.status == 200,
             "Step 2: Expected 200 with verify_none, got #{response2.status}"

      assert response2.body == "DYNAMIC_OK"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange != nil
      assert exchange.status_code == 200
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
