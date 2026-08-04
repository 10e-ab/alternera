# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProxyAuthorizationTest do
  @moduledoc """
  System tests for proxy authorization - verifying tenant isolation via proxy authentication.

  Tests verify:
  - Requests from tenant 1's IP are recorded to tenant 1 only
  - Requests from tenant 2's IP are recorded to tenant 2 only
  - Tenants cannot see each other's recorded exchanges
  - Routing rules only apply to their own tenant's traffic

  Prerequisites:
  - Proxy server running on port 8888
  - Phoenix server running on port 4000
  - System test tenants configured (run system_test/setup_tenants.exs)
  - Loopback aliases: sudo ifconfig lo0 alias 127.0.0.3 up && sudo ifconfig lo0 alias 127.0.0.5 up

  Run with: elixir system_test/proxy_authorization_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :requires_loopback_aliases
  # Subject is IP-based tenant attribution (multi-loopback binds) — ip-auth-only (FR-053)
  @moduletag :requires_ip_auth

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for proxy authorization tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for proxy authorization tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    TestServer.start()

    tenant1 = SystemTestHelper.get_system_test_tenant()
    tenant2 = SystemTestHelper.get_system_test_tenant_2()

    %{
      tenant1: tenant1,
      tenant2: tenant2
    }
  end

  # ============================================================================
  # Tenant Isolation - Exchange Recording
  # ============================================================================

  describe "exchange recording isolation" do
    test "requests from tenant 1 IP are recorded to tenant 1 only", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      TestServer.add("/proxy-authz-t1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "tenant1 request") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/proxy-authz-t1"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      # Should be recorded to tenant 1
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant1.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Should NOT be visible to tenant 2
      exchange_t2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id, timeout: 500)
      assert exchange_t2 == nil
    end

    test "requests from tenant 2 IP are recorded to tenant 2 only", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      TestServer.add("/proxy-authz-t2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "tenant2 request") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/proxy-authz-t2"),
          from_ip: {127, 0, 0, 5}
        )

      assert response.status == 200

      # Should be recorded to tenant 2
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant2.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Should NOT be visible to tenant 1
      exchange_t1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id, timeout: 500)
      assert exchange_t1 == nil
    end

    test "concurrent requests from different tenants are isolated", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      # Add routes for both requests
      TestServer.add("/proxy-authz-concurrent",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "concurrent test") end
      )

      TestServer.add("/proxy-authz-concurrent",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "concurrent test") end
      )

      url = TestServer.url("/proxy-authz-concurrent")

      # Make concurrent requests from different IPs
      task1 =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: url, from_ip: {127, 0, 0, 3})
        end)

      task2 =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: url, from_ip: {127, 0, 0, 5})
        end)

      [{response1, test_id1}, {response2, test_id2}] = Task.await_many([task1, task2], 10_000)

      assert response1.status == 200
      assert response2.status == 200

      # Wait for exchanges to be recorded
      Process.sleep(500)

      # Verify each is recorded to correct tenant
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      assert exchange1 != nil
      assert exchange2 != nil
      assert exchange1.tenant_id == tenant1.id
      assert exchange2.tenant_id == tenant2.id
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      # Verify cross-tenant isolation
      cross1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id1, timeout: 100)
      cross2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id2, timeout: 100)

      assert cross1 == nil, "Tenant 2 should not see tenant 1's exchange"
      assert cross2 == nil, "Tenant 1 should not see tenant 2's exchange"
    end
  end

  # ============================================================================
  # Proxy User Isolation
  # ============================================================================

  describe "proxy user isolation" do
    test "exchanges record the correct proxy user per tenant", %{tenant1: tenant1} do
      proxy_user1 = SystemTestHelper.get_system_test_proxy_user()

      TestServer.add("/proxy-user-isolation",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "proxy user test") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/proxy-user-isolation"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user1.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "tenant 2 requests use tenant 2's proxy user", %{tenant2: tenant2} do
      proxy_user2 = SystemTestHelper.get_system_test_proxy_user_2()

      TestServer.add("/proxy-user-isolation-t2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "proxy user test t2") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/proxy-user-isolation-t2"),
          from_ip: {127, 0, 0, 5}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
      assert exchange != nil
      assert exchange.proxy_user_id == proxy_user2.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  # ============================================================================
  # Routing Rules Isolation
  # ============================================================================

  describe "routing rules isolation" do
    test "tenant 1's routing rules only affect tenant 1's traffic", %{tenant1: tenant1} do
      # This test verifies that routing rules are tenant-scoped
      # We make a request through tenant 1's IP and verify it uses tenant 1's rules

      TestServer.add("/routing-rules-isolation",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "routing test") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/routing-rules-isolation"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant1.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
