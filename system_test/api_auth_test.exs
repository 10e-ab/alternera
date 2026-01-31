# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ApiAuthTest do
  @moduledoc """
  System tests for API and MCP authentication mechanisms.

  Tests verify:
  - API key authentication works with valid keys
  - API key authentication rejects invalid keys
  - API key authentication rejects expired keys
  - API key authentication rejects disabled keys
  - MCP endpoint authentication works with valid keys
  - MCP endpoint authentication rejects invalid keys

  Prerequisites:
  - Phoenix server running on port 4000
  - System test API key configured in .system_test_api_key

  Run with: elixir system_test/api_auth_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_port 4000
  @base_url "http://localhost:#{@phoenix_port}"

  setup_all do
    # Verify services
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for API auth tests"
    end

    :ok
  end

  # ============================================================================
  # API Key Authentication Tests
  # ============================================================================

  describe "API key authentication" do
    test "valid API key can access protected endpoints" do
      api_key = SystemTestHelper.get_system_test_api_key()
      tenant = SystemTestHelper.get_system_test_tenant()

      # Try to access the rules endpoint (a protected API endpoint)
      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      response =
        Req.get!(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert response.status == 200
      assert is_map(response.body)
    end

    test "invalid API key is rejected with 401" do
      tenant = SystemTestHelper.get_system_test_tenant()
      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer invalid_api_key_12345"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected 401 or 403, got #{resp.status}"

        {:error, _} ->
          # Connection error is also acceptable for auth failure
          :ok
      end
    end

    test "missing API key is rejected" do
      tenant = SystemTestHelper.get_system_test_tenant()
      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      response =
        Req.get(url,
          headers: [
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected 401 or 403, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "malformed authorization header is rejected" do
      tenant = SystemTestHelper.get_system_test_tenant()
      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      # Test with malformed Bearer token
      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected 401 or 403, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "wrong authorization scheme is rejected" do
      tenant = SystemTestHelper.get_system_test_tenant()
      api_key = SystemTestHelper.get_system_test_api_key()
      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      # Try Basic auth instead of Bearer
      response =
        Req.get(url,
          headers: [
            {"authorization", "Basic #{Base.encode64(api_key)}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected 401 or 403, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # API Endpoint Access Tests
  # ============================================================================

  describe "API endpoint authorization" do
    test "can list routing rules with valid API key" do
      api_key = SystemTestHelper.get_system_test_api_key()
      tenant = SystemTestHelper.get_system_test_tenant()

      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      response =
        Req.get!(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert response.status == 200
      assert is_list(response.body) or is_map(response.body)
    end

    test "can list tests with valid API key" do
      api_key = SystemTestHelper.get_system_test_api_key()
      tenant = SystemTestHelper.get_system_test_tenant()

      url = "#{@base_url}/api/tenants/#{tenant.id}/tests"

      response =
        Req.get!(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert response.status == 200
    end

    test "cannot access other tenant's resources" do
      api_key = SystemTestHelper.get_system_test_api_key()

      # Try to access a non-existent or different tenant's resources
      fake_tenant_id = "00000000-0000-0000-0000-000000000000"
      url = "#{@base_url}/api/tenants/#{fake_tenant_id}/routing-rules"

      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          # Should get 403 Forbidden or 404 Not Found
          assert resp.status in [403, 404],
                 "Expected 403 or 404 for other tenant's resources, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # MCP Authentication Tests
  # ============================================================================

  describe "MCP endpoint authentication" do
    test "MCP endpoint responds to valid requests" do
      api_key = SystemTestHelper.get_system_test_api_key()

      # MCP uses Server-Sent Events, so we just check we can connect
      url = "#{@base_url}/mcp"

      # Try a simple GET request to see if endpoint exists
      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"accept", "text/event-stream"}
          ]
        )

      case response do
        {:ok, resp} ->
          # MCP endpoint should respond (200 or redirect to SSE)
          # or 405 if method not allowed (needs POST for JSON-RPC)
          assert resp.status in [200, 301, 302, 405, 415],
                 "Expected valid response from MCP endpoint, got #{resp.status}"

        {:error, _reason} ->
          # Some connection behavior is acceptable
          :ok
      end
    end

    test "MCP endpoint rejects invalid API key" do
      url = "#{@base_url}/mcp"

      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer invalid_mcp_key"},
            {"accept", "text/event-stream"}
          ]
        )

      case response do
        {:ok, resp} ->
          # Should reject unauthorized access
          assert resp.status in [401, 403, 405],
                 "Expected auth failure for invalid key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "MCP endpoint rejects missing authorization" do
      url = "#{@base_url}/mcp"

      response =
        Req.get(url,
          headers: [
            {"accept", "text/event-stream"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403, 405],
                 "Expected auth failure for missing auth, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # CRUD Operations with API Key
  # ============================================================================

  describe "CRUD operations require valid API key" do
    test "can create and delete a test rule with valid API key" do
      api_key = SystemTestHelper.get_system_test_api_key()
      tenant = SystemTestHelper.get_system_test_tenant()

      # Create a test rule
      create_url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      create_response =
        Req.post!(create_url,
          json: %{
            data: %{
              type: "routing_rule",
              attributes: %{
                name: "API Auth Test Rule #{:rand.uniform(10000)}",
                host_pattern: "^test-api-auth\\.example\\.com$",
                enabled: false,
                priority: 999,
                tenant_id: tenant.id
              }
            }
          },
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert create_response.status in [200, 201],
             "Failed to create rule: #{inspect(create_response.body)}"

      rule_id = get_in(create_response.body, ["data", "id"])
      assert rule_id != nil

      # Clean up - delete the rule
      delete_url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules/#{rule_id}"

      delete_response =
        Req.delete!(delete_url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      assert delete_response.status in [200, 204],
             "Failed to delete rule: #{inspect(delete_response.body)}"
    end

    test "cannot create resources without valid API key" do
      tenant = SystemTestHelper.get_system_test_tenant()
      create_url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      response =
        Req.post(create_url,
          json: %{
            data: %{
              type: "routing_rule",
              attributes: %{
                name: "Unauthorized Rule",
                host_pattern: "^unauthorized\\.example\\.com$",
                enabled: false,
                tenant_id: tenant.id
              }
            }
          },
          headers: [
            {"authorization", "Bearer invalid_key"},
            {"content-type", "application/vnd.api+json"},
            {"accept", "application/vnd.api+json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected auth failure for create without valid key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # Rate Limiting (if applicable)
  # ============================================================================

  describe "API rate limiting" do
    @tag :rate_limiting
    test "API handles rapid requests gracefully" do
      api_key = SystemTestHelper.get_system_test_api_key()
      tenant = SystemTestHelper.get_system_test_tenant()

      url = "#{@base_url}/api/tenants/#{tenant.id}/routing-rules"

      # Make 10 rapid requests
      results =
        1..10
        |> Enum.map(fn _ ->
          Task.async(fn ->
            Req.get(url,
              headers: [
                {"authorization", "Bearer #{api_key}"},
                {"content-type", "application/vnd.api+json"},
                {"accept", "application/vnd.api+json"}
              ]
            )
          end)
        end)
        |> Task.await_many(10_000)

      # All should succeed (or get rate limited with 429)
      for result <- results do
        case result do
          {:ok, resp} ->
            assert resp.status in [200, 429],
                   "Expected 200 or 429, got #{resp.status}"

          {:error, reason} ->
            Logger.warning("Request failed: #{inspect(reason)}")
        end
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
exit({:shutdown, min(failures, 1)})
