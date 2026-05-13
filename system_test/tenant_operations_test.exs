# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.TenantOperationsTest do
  @moduledoc """
  System tests for tenant-aware operations:

  - Settings cache invalidation API
  - Rate limit counter reset API
  - Connection count reset API
  - Connection quota enforcement (max_concurrent_connections)

  Run with: ./system_test/run_system_test.sh system_test/tenant_operations_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}"

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for API tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    # Clean up any existing exchanges for this tenant
    SystemTestHelper.cleanup_tenant_exchanges(tenant.id)

    on_exit(fn ->
      # Reset connection quota to unlimited
      SystemTestHelper.update_tenant_via_api(tenant.id, %{max_concurrent_connections: nil})

      # Clean up exchanges
      SystemTestHelper.cleanup_tenant_exchanges(tenant.id)
    end)

    %{tenant: tenant}
  end

  describe "POST /api/system/invalidate-settings-cache" do
    test "invalidates settings cache for tenant", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Update a setting
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{
          ignored_hosts: ["test-invalidate.example.com"]
        })

      Process.sleep(100)

      # Now invalidate the cache
      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/invalidate-settings-cache",
          %{tenant_id: tenant.id},
          api_key
        )

      assert response["status"] == "ok"
      assert response["message"] == "Settings cache invalidated"
      assert response["tenant_id"] == tenant.id
    end

    test "returns error for missing tenant_id", %{tenant: _tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/invalidate-settings-cache",
          %{},
          api_key
        )

      assert response["status"] == "error"
      assert response["message"] =~ "Missing required parameter"
    end
  end

  describe "POST /api/system/reset-rate-limits" do
    test "resets rate limit counters for tenant", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Reset counters only (not mode)
      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/reset-rate-limits",
          %{tenant_id: tenant.id, reset_mode: false},
          api_key
        )

      assert response["status"] == "ok"
      assert response["message"] == "Rate limit counters reset"
      assert response["tenant_id"] == tenant.id
      assert response["reset_mode"] == false
    end

    test "resets rate limit counters and mode for tenant", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Full reset including mode
      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/reset-rate-limits",
          %{tenant_id: tenant.id, reset_mode: true},
          api_key
        )

      assert response["status"] == "ok"
      assert response["message"] == "Rate limits fully reset"
      assert response["reset_mode"] == true
    end

    test "returns error for missing tenant_id", %{tenant: _tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/reset-rate-limits",
          %{},
          api_key
        )

      assert response["status"] == "error"
      assert response["message"] =~ "Missing required parameter"
    end
  end

  describe "POST /api/system/reset-connection-count" do
    test "resets connection count for tenant", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/reset-connection-count",
          %{tenant_id: tenant.id},
          api_key
        )

      assert response["status"] == "ok"
      assert response["message"] == "Connection count reset"
      assert response["tenant_id"] == tenant.id
    end

    test "returns error for missing tenant_id", %{tenant: _tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      {:ok, response} =
        make_system_api_request(
          :post,
          "/api/system/reset-connection-count",
          %{},
          api_key
        )

      assert response["status"] == "error"
      assert response["message"] =~ "Missing required parameter"
    end
  end

  describe "GET /api/system/tenant-connection-stats/:tenant_id" do
    test "returns connection stats for tenant", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      {:ok, response} =
        make_system_api_request(
          :get,
          "/api/system/tenant-connection-stats/#{tenant.id}",
          nil,
          api_key
        )

      assert response["status"] == "ok"
      assert is_map(response["stats"])

      stats = response["stats"]
      assert stats["tenant_id"] == tenant.id
      assert is_integer(stats["current_connections"])
      # max_connections can be nil (unlimited)
      assert stats["quota_unlimited"] in [true, false]
    end

    test "returns stats showing unlimited quota by default", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Ensure quota is unlimited
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{max_concurrent_connections: nil})

      Process.sleep(100)

      {:ok, response} =
        make_system_api_request(
          :get,
          "/api/system/tenant-connection-stats/#{tenant.id}",
          nil,
          api_key
        )

      assert response["status"] == "ok"
      stats = response["stats"]
      assert stats["quota_unlimited"] == true
      assert stats["max_connections"] == nil
    end

    test "returns stats with configured quota", %{tenant: tenant} do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Set a quota
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{max_concurrent_connections: 100})

      Process.sleep(100)

      {:ok, response} =
        make_system_api_request(
          :get,
          "/api/system/tenant-connection-stats/#{tenant.id}",
          nil,
          api_key
        )

      assert response["status"] == "ok"
      stats = response["stats"]
      assert stats["quota_unlimited"] == false
      assert stats["max_connections"] == 100
    end
  end

  describe "connection quota enforcement" do
    test "allows requests when within quota", %{tenant: tenant} do
      # Set a reasonable quota
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{max_concurrent_connections: 100})

      Process.sleep(200)

      # Add a test route
      TestServer.add("/quota-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      test_id = "quota-within-#{System.unique_integer([:positive])}"

      # Make a request - should succeed
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/quota-test"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "requests work with unlimited quota (nil)", %{tenant: tenant} do
      # Set unlimited quota
      {:ok, _} =
        SystemTestHelper.update_tenant_via_api(tenant.id, %{max_concurrent_connections: nil})

      Process.sleep(200)

      # Add a test route
      TestServer.add("/unlimited-quota-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      test_id = "unlimited-quota-#{System.unique_integer([:positive])}"

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/unlimited-quota-test"),
          headers: [{"x-test-request-id", test_id}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  # Helper functions

  defp make_system_api_request(method, path, body, api_key) do
    url = "#{@phoenix_base_url}#{path}"

    headers = [
      {"content-type", "application/json"},
      {"authorization", "Bearer #{api_key}"}
    ]

    result =
      case method do
        :get ->
          Req.get(url, headers: headers)

        :post ->
          json_body = if body, do: Jason.encode!(body), else: ""
          Req.post(url, body: json_body, headers: headers)
      end

    case result do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{body: body}} ->
        {:ok, body}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
