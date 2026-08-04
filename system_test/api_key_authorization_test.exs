# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ApiKeyAuthorizationTest do
  @moduledoc """
  System tests for authorization - verifying users can only access their own resources.

  Tests verify:
  - API keys can only access resources belonging to their tenant
  - API keys cannot access resources from other tenants
  - Proxy authentication respects tenant isolation
  - Cross-tenant access is properly denied for all resource types

  Prerequisites:
  - Phoenix server running on port 4000
  - Proxy server running on port 8888
  - System test tenants configured (run system_test/setup_tenants.exs)
  - Loopback aliases: sudo ifconfig lo0 alias 127.0.0.3 up && sudo ifconfig lo0 alias 127.0.0.5 up

  Run with: elixir system_test/authorization_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  # JSON:API headers
  @json_api_headers [
    {"content-type", "application/vnd.api+json"},
    {"accept", "application/vnd.api+json"}
  ]

  setup_all do
    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port #{@phoenix_port} for authorization tests"
    end

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for authorization tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Get both tenants
    tenant1 = SystemTestHelper.get_system_test_tenant()
    tenant2 = SystemTestHelper.get_system_test_tenant_2()
    api_key = SystemTestHelper.get_system_test_api_key()

    %{
      tenant1: tenant1,
      tenant2: tenant2,
      api_key: api_key
    }
  end

  defp auth_headers(api_key) do
    [{"authorization", "Bearer #{api_key}"} | @json_api_headers]
  end

  # ============================================================================
  # Cross-Tenant API Key Authorization Tests
  # ============================================================================

  describe "API key tenant isolation - routing rules" do
    test "can list own tenant's routing rules", %{tenant1: tenant1, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant1.id}/routing-rules"

      response = Req.get!(url, headers: auth_headers(api_key))

      assert response.status == 200
      assert is_map(response.body)
    end

    test "cannot list other tenant's routing rules", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/routing-rules"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when accessing other tenant's routing rules, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "cannot create routing rule in other tenant", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/routing-rules"

      response =
        Req.post(url,
          json: %{
            data: %{
              type: "routing_rule",
              attributes: %{
                name: "Unauthorized Rule",
                host_pattern: "^unauthorized\\.example\\.com$",
                enabled: false,
                tenant_id: tenant2.id
              }
            }
          },
          headers: auth_headers(api_key)
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when creating rule in other tenant, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  describe "API key tenant isolation - tests (mocks/spies)" do
    test "can list own tenant's tests", %{tenant1: tenant1, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant1.id}/tests"

      response = Req.get!(url, headers: auth_headers(api_key))

      assert response.status == 200
    end

    test "cannot list other tenant's tests", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/tests"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when accessing other tenant's tests, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "cannot create test in other tenant", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/tests"

      response =
        Req.post(url,
          json: %{
            data: %{
              type: "test",
              attributes: %{
                name: "Unauthorized Test",
                type: "mock",
                enabled: false,
                tenant_id: tenant2.id
              }
            }
          },
          headers: auth_headers(api_key)
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when creating test in other tenant, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # Note: Scenarios are only available via MCP, not REST API

  describe "API key tenant isolation - HTTP exchanges" do
    test "can list own tenant's exchanges", %{tenant1: tenant1, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant1.id}/http-exchanges"

      response = Req.get!(url, headers: auth_headers(api_key))

      assert response.status == 200
    end

    test "cannot list other tenant's exchanges", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/http-exchanges"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when accessing other tenant's exchanges, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  describe "API key tenant isolation - variables" do
    test "can list own tenant's variables", %{tenant1: tenant1, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant1.id}/variables"

      response = Req.get!(url, headers: auth_headers(api_key))

      assert response.status == 200
    end

    test "cannot list other tenant's variables", %{tenant2: tenant2, api_key: api_key} do
      url = "#{@base_url}/api/tenants/#{tenant2.id}/variables"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 when accessing other tenant's variables, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # Proxy Authentication Tenant Isolation Tests
  # ============================================================================

  describe "proxy authentication tenant isolation" do
    @describetag :requires_loopback_aliases
    # Attributes tenants by source IP — ip-auth-only (FR-053)
    @describetag :requires_ip_auth

    test "requests from tenant 1 IP are recorded to tenant 1", %{tenant1: tenant1} do
      TestServer.start()

      TestServer.add("/authz-test-tenant1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "tenant1") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/authz-test-tenant1"),
          from_ip: {127, 0, 0, 3}
        )

      assert response.status == 200

      # Verify exchange was recorded to correct tenant
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant1.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant1.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "requests from tenant 2 IP are recorded to tenant 2", %{tenant2: tenant2} do
      TestServer.start()

      TestServer.add("/authz-test-tenant2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "tenant2") end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/authz-test-tenant2"),
          from_ip: {127, 0, 0, 5}
        )

      assert response.status == 200

      # Verify exchange was recorded to correct tenant
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
      assert exchange != nil
      assert exchange.tenant_id == tenant2.id
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "tenant 1 cannot see tenant 2's exchanges via API", %{
      tenant1: tenant1,
      tenant2: tenant2,
      api_key: api_key
    } do
      TestServer.start()

      # Make a request as tenant 2
      TestServer.add("/authz-cross-tenant",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "cross-tenant test") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/authz-cross-tenant"),
          from_ip: {127, 0, 0, 5}
        )

      # Wait for exchange to be recorded
      Process.sleep(500)

      # Verify it's recorded to tenant 2
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Try to access tenant 2's exchanges with tenant 1's API key
      url = "#{@base_url}/api/tenants/#{tenant2.id}/http-exchanges"
      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Tenant 1 should not be able to access tenant 2's exchanges"

        {:error, _} ->
          :ok
      end

      # Also verify tenant 1's API key can access tenant 1's exchanges
      url1 = "#{@base_url}/api/tenants/#{tenant1.id}/http-exchanges"
      response1 = Req.get!(url1, headers: auth_headers(api_key))
      assert response1.status == 200
    end
  end

  # ============================================================================
  # Non-existent Resource Access Tests
  # ============================================================================

  describe "non-existent resource access" do
    test "accessing non-existent tenant returns 403 or 404", %{api_key: api_key} do
      fake_tenant_id = "00000000-0000-0000-0000-000000000000"
      url = "#{@base_url}/api/tenants/#{fake_tenant_id}/routing-rules"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "Expected 403 or 404 for non-existent tenant, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "accessing non-existent resource in own tenant returns 404", %{
      tenant1: tenant1,
      api_key: api_key
    } do
      fake_rule_id = "00000000-0000-0000-0000-000000000000"
      url = "#{@base_url}/api/tenants/#{tenant1.id}/routing-rules/#{fake_rule_id}"

      response = Req.get(url, headers: auth_headers(api_key))

      case response do
        {:ok, resp} ->
          assert resp.status == 404,
                 "Expected 404 for non-existent resource, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # CRUD Operation Authorization Tests
  # ============================================================================

  describe "full CRUD authorization" do
    test "can create, read, update, delete own tenant's resources", %{
      tenant1: tenant1,
      api_key: api_key
    } do
      base_url = "#{@base_url}/api/tenants/#{tenant1.id}/routing-rules"

      # CREATE
      create_response =
        Req.post!(base_url,
          json: %{
            data: %{
              type: "routing_rule",
              attributes: %{
                name: "CRUD Auth Test Rule #{:rand.uniform(10000)}",
                host_pattern: "^crud-auth-test\\.example\\.com$",
                enabled: false,
                priority: 999,
                tenant_id: tenant1.id
              }
            }
          },
          headers: auth_headers(api_key)
        )

      assert create_response.status in [200, 201],
             "CREATE failed: #{inspect(create_response.body)}"

      rule_id = get_in(create_response.body, ["data", "id"])
      assert rule_id != nil

      # READ
      read_url = "#{base_url}/#{rule_id}"
      read_response = Req.get!(read_url, headers: auth_headers(api_key))
      assert read_response.status == 200, "READ failed"

      # UPDATE
      update_response =
        Req.patch!(read_url,
          json: %{
            data: %{
              type: "routing_rule",
              id: rule_id,
              attributes: %{
                name: "Updated CRUD Auth Test Rule"
              }
            }
          },
          headers: auth_headers(api_key)
        )

      assert update_response.status == 200, "UPDATE failed: #{inspect(update_response.body)}"

      # DELETE
      delete_response =
        Req.delete!(read_url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert delete_response.status in [200, 204], "DELETE failed"
    end

    test "cannot perform CRUD operations on other tenant's resources", %{
      tenant2: tenant2,
      api_key: api_key
    } do
      base_url = "#{@base_url}/api/tenants/#{tenant2.id}/routing-rules"

      # Attempt CREATE - should fail
      create_response =
        Req.post(base_url,
          json: %{
            data: %{
              type: "routing_rule",
              attributes: %{
                name: "Unauthorized CRUD Test",
                host_pattern: "^unauthorized\\.example\\.com$",
                enabled: false,
                tenant_id: tenant2.id
              }
            }
          },
          headers: auth_headers(api_key)
        )

      case create_response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "CREATE should be forbidden on other tenant, got #{resp.status}"

        {:error, _} ->
          :ok
      end

      # Attempt READ on non-existent resource (can't know real IDs)
      fake_id = "00000000-0000-0000-0000-000000000001"
      read_url = "#{base_url}/#{fake_id}"

      read_response = Req.get(read_url, headers: auth_headers(api_key))

      case read_response do
        {:ok, resp} ->
          assert resp.status in [403, 404],
                 "READ should be forbidden on other tenant, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
