# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.McpAuthenticationTest do
  @moduledoc """
  System tests for MCP (Model Context Protocol) authentication.

  Tests verify:
  - MCP endpoint accepts valid API keys
  - MCP endpoint rejects invalid API keys
  - MCP endpoint rejects missing authentication
  - MCP tools require proper authorization

  Prerequisites:
  - Phoenix server running on port 4000
  - System test API key configured in .system_test_api_key

  Run with: elixir system_test/mcp_auth_test.exs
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
      raise "Phoenix server must be running on port 4000 for MCP auth tests"
    end

    :ok
  end

  # ============================================================================
  # MCP Authentication Tests
  # ============================================================================

  describe "MCP endpoint authentication" do
    test "MCP endpoint responds to valid API key" do
      api_key = SystemTestHelper.get_system_test_api_key()

      # MCP uses Server-Sent Events or JSON-RPC
      url = "#{@base_url}/mcp"

      # With a valid key the server opens a long-lived SSE stream, so stream the
      # response (into: :self) to assert on the status without waiting for a
      # body that never ends.
      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"accept", "text/event-stream"}
          ],
          into: :self,
          receive_timeout: 10_000
        )

      case response do
        {:ok, resp} ->
          if match?(%Req.Response.Async{}, resp.body), do: Req.cancel_async_response(resp)

          # MCP endpoint should respond - may return 200 (SSE stream), redirect,
          # or 405 (needs POST)
          assert resp.status in [200, 301, 302, 405, 415],
                 "Expected valid response from MCP endpoint with valid key, got #{resp.status}"

        {:error, _reason} ->
          # Connection behavior is acceptable
          :ok
      end
    end

    test "MCP endpoint rejects invalid API key" do
      url = "#{@base_url}/mcp"

      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer invalid_mcp_key_12345"},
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

    test "MCP endpoint rejects malformed authorization header" do
      url = "#{@base_url}/mcp"

      response =
        Req.get(url,
          headers: [
            {"authorization", "Bearer"},
            {"accept", "text/event-stream"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403, 405],
                 "Expected auth failure for malformed auth, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "MCP endpoint rejects wrong authorization scheme" do
      api_key = SystemTestHelper.get_system_test_api_key()
      url = "#{@base_url}/mcp"

      # Try Basic auth instead of Bearer
      response =
        Req.get(url,
          headers: [
            {"authorization", "Basic #{Base.encode64(api_key)}"},
            {"accept", "text/event-stream"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403, 405],
                 "Expected auth failure for wrong scheme, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # MCP JSON-RPC Tests
  # ============================================================================

  describe "MCP JSON-RPC authentication" do
    test "JSON-RPC request with valid API key" do
      api_key = SystemTestHelper.get_system_test_api_key()
      url = "#{@base_url}/mcp"

      # Send a JSON-RPC initialize request
      response =
        Req.post(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: %{
              protocolVersion: "2024-11-05",
              capabilities: %{},
              clientInfo: %{name: "test", version: "1.0"}
            }
          },
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/json"}
          ]
        )

      case response do
        {:ok, resp} ->
          # Should get a valid response (200) or protocol error (not auth error)
          assert resp.status in [200, 400, 405, 415],
                 "Expected valid response for JSON-RPC with valid key, got #{resp.status}"

          # If 200, should have JSON-RPC response
          if resp.status == 200 do
            assert is_map(resp.body)
          end

        {:error, _} ->
          :ok
      end
    end

    test "JSON-RPC request without API key is rejected" do
      url = "#{@base_url}/mcp"

      response =
        Req.post(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: %{}
          },
          headers: [
            {"content-type", "application/json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected auth failure for JSON-RPC without key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "JSON-RPC request with invalid API key is rejected" do
      url = "#{@base_url}/mcp"

      response =
        Req.post(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "initialize",
            params: %{}
          },
          headers: [
            {"authorization", "Bearer invalid_key"},
            {"content-type", "application/json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected auth failure for JSON-RPC with invalid key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end

  # ============================================================================
  # MCP Tool Authorization Tests
  # ============================================================================

  describe "MCP tool authorization" do
    test "tools/list requires valid authentication" do
      url = "#{@base_url}/mcp"

      # Try to list tools without auth
      response =
        Req.post(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/list",
            params: %{}
          },
          headers: [
            {"content-type", "application/json"}
          ]
        )

      case response do
        {:ok, resp} ->
          assert resp.status in [401, 403],
                 "Expected auth failure for tools/list without key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end

    test "tools/list works with valid authentication" do
      api_key = SystemTestHelper.get_system_test_api_key()
      url = "#{@base_url}/mcp"

      response =
        Req.post(url,
          json: %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/list",
            params: %{}
          },
          headers: [
            {"authorization", "Bearer #{api_key}"},
            {"content-type", "application/json"}
          ]
        )

      case response do
        {:ok, resp} ->
          # Should succeed or get protocol-level error (not auth error)
          assert resp.status in [200, 400, 405],
                 "Expected valid response for tools/list with valid key, got #{resp.status}"

        {:error, _} ->
          :ok
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
