# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.RevokedExpiredApiKeysTest do
  @moduledoc """
  System tests verifying that revoked (disabled) and expired API keys are rejected.

  Tests both MCP (JSON-RPC) and JSON API endpoints with 401 responses.

  Prerequisites:
  - Phoenix server running on port 4000
  - System test tenants configured (run system_test/setup_tenants.exs)
  - .system_test_api_key_revoked and .system_test_api_key_expired in project root

  Run with: ./system_test/run_system_test.sh system_test/revoked_expired_api_keys_test.exs
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  @json_api_headers [
    {"content-type", "application/vnd.api+json"},
    {"accept", "application/vnd.api+json"}
  ]

  setup_all do
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port #{@phoenix_port} for revoked/expired key tests"
    end

    revoked_key = SystemTestHelper.get_revoked_api_key()
    expired_key = SystemTestHelper.get_expired_api_key()

    {:ok, revoked_key: revoked_key, expired_key: expired_key}
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp mcp_tool_call(tool_name, arguments, api_key) do
    Req.post("#{@base_url}/mcp",
      json: %{
        jsonrpc: "2.0",
        id: :rand.uniform(100_000),
        method: "tools/call",
        params: %{name: tool_name, arguments: arguments}
      },
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"content-type", "application/json"}
      ]
    )
  end

  defp json_api_get(path, api_key) do
    Req.get("#{@base_url}#{path}",
      headers: [{"authorization", "Bearer #{api_key}"} | @json_api_headers]
    )
  end

  # ============================================================================
  # Revoked key tests
  # ============================================================================

  describe "revoked (disabled) API key" do
    test "is rejected by MCP endpoint", %{revoked_key: key} do
      {:ok, response} = mcp_tool_call("list_rules", %{}, key)
      assert response.status == 401
    end

    test "is rejected by JSON API rules endpoint", %{revoked_key: key} do
      {:ok, response} = json_api_get("/api/routing_rules", key)
      assert response.status == 401
    end

    test "is rejected by JSON API tests endpoint", %{revoked_key: key} do
      {:ok, response} = json_api_get("/api/tests", key)
      assert response.status == 401
    end

    test "is rejected by proxy logs endpoint", %{revoked_key: key} do
      {:ok, response} = json_api_get("/api/http_exchanges", key)
      assert response.status == 401
    end
  end

  # ============================================================================
  # Expired key tests
  # ============================================================================

  describe "expired API key" do
    test "is rejected by MCP endpoint", %{expired_key: key} do
      {:ok, response} = mcp_tool_call("list_rules", %{}, key)
      assert response.status == 401
    end

    test "is rejected by JSON API rules endpoint", %{expired_key: key} do
      {:ok, response} = json_api_get("/api/routing_rules", key)
      assert response.status == 401
    end

    test "is rejected by JSON API tests endpoint", %{expired_key: key} do
      {:ok, response} = json_api_get("/api/tests", key)
      assert response.status == 401
    end

    test "is rejected by proxy logs endpoint", %{expired_key: key} do
      {:ok, response} = json_api_get("/api/http_exchanges", key)
      assert response.status == 401
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
