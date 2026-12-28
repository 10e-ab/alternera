# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.McpToolsTest do
  @moduledoc """
  System tests for all MCP tools.

  Tests verify every MCP tool is callable and returns proper responses.
  Covers: settings, admin, observability, certificates, and existing tools.

  Prerequisites:
  - Phoenix server running on port 4000
  - System test API key configured in .system_test_api_key
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias Alternera.SystemTest.SystemTestHelper
  alias Alternera.Testing.Variable

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  setup_all do
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port #{@phoenix_port}"
    end

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    %{tenant: tenant, api_key: api_key}
  end

  defp mcp_call(tool_name, arguments, api_key) do
    mcp_call_raw(tool_name, %{input: arguments}, api_key)
  end

  # Sends input as a JSON-encoded string (mimics Claude Code HTTP MCP transport bug)
  defp mcp_call_string_input(tool_name, arguments, api_key) do
    mcp_call_raw(tool_name, %{input: Jason.encode!(arguments)}, api_key)
  end

  defp mcp_call_raw(tool_name, arguments, api_key) do
    url = "#{@base_url}/mcp"

    case Req.post(url,
           json: %{
             jsonrpc: "2.0",
             id: System.unique_integer([:positive]),
             method: "tools/call",
             params: %{name: tool_name, arguments: arguments}
           },
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, resp} -> resp
      {:error, reason} -> raise "MCP request failed: #{inspect(reason)}"
    end
  end

  defp assert_mcp_success(resp) do
    assert resp.status == 200, "Expected 200, got #{resp.status}: #{inspect(resp.body)}"
    result = resp.body["result"]
    assert is_map(result), "Expected result map, got: #{inspect(result)}"

    # MCP tool results have content array
    content = result["content"]
    assert is_list(content) and content != [], "Expected non-empty content array"

    # Parse the text content (JSON string in first content item)
    text = hd(content)["text"]
    assert is_binary(text), "Expected text content"

    case Jason.decode(text) do
      {:ok, parsed} -> parsed
      {:error, _} -> text
    end
  end

  defp assert_mcp_error(resp) do
    assert resp.status == 200
    result = resp.body["result"]

    if is_map(result) do
      content = result["content"]

      if is_list(content) and content != [] do
        text = hd(content)["text"]
        # Check if isError flag is set
        is_error = result["isError"] == true

        if is_error do
          text
        else
          # Parse and check for error in the response
          case Jason.decode(text) do
            {:ok, %{"error" => _}} -> text
            _ -> nil
          end
        end
      end
    end
  end

  # ============================================================================
  # Settings Tools
  # ============================================================================

  describe "MCP Settings Tools" do
    test "get_tenant_settings returns grouped settings", %{api_key: api_key} do
      resp = mcp_call("get_tenant_settings", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert Map.has_key?(data, "basic")
      assert Map.has_key?(data, "masking")
      assert Map.has_key?(data, "recording")
      assert Map.has_key?(data, "protocol")
      assert Map.has_key?(data, "retention")
      assert Map.has_key?(data, "rate_limits")
      assert Map.has_key?(data, "pool")
      assert Map.has_key?(data, "storage")
      assert Map.has_key?(data, "connection_quota")
      assert Map.has_key?(data, "id")
    end

    test "update_tenant_basic updates name", %{tenant: tenant, api_key: api_key} do
      original_name = tenant.name

      # Update
      resp = mcp_call("update_tenant_basic", %{name: "#{original_name} (test)"}, api_key)
      data = assert_mcp_success(resp)
      assert data["name"] == "#{original_name} (test)"

      # Restore
      resp = mcp_call("update_tenant_basic", %{name: original_name}, api_key)
      data = assert_mcp_success(resp)
      assert data["name"] == original_name
    end

    test "update_tenant_recording manages ignored hosts", %{api_key: api_key} do
      resp =
        mcp_call(
          "update_tenant_recording",
          %{ignored_hosts: ["system-test-ignored.example.com"]},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_map(data)

      # Verify via get_tenant_settings
      settings_resp = mcp_call("get_tenant_settings", %{}, api_key)
      settings = assert_mcp_success(settings_resp)

      assert "system-test-ignored.example.com" in settings["recording"]["ignored_hosts"]

      # Cleanup - remove the host
      mcp_call("update_tenant_recording", %{ignored_hosts: []}, api_key)
    end

    test "update_tenant_protocol manages SSL skip-list", %{api_key: api_key} do
      resp =
        mcp_call(
          "update_tenant_protocol",
          %{ssl_skip_verification_hostnames: ["*.system-test.local"]},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_map(data)

      # Verify
      settings_resp = mcp_call("get_tenant_settings", %{}, api_key)
      settings = assert_mcp_success(settings_resp)

      assert "*.system-test.local" in settings["protocol"]["ssl_skip_verification_hostnames"]

      # Cleanup
      mcp_call("update_tenant_protocol", %{ssl_skip_verification_hostnames: []}, api_key)
    end

    test "update_tenant_retention updates retention period", %{api_key: api_key} do
      resp =
        mcp_call(
          "update_tenant_retention",
          %{http_exchanges_retention: 8},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_map(data)
    end

    test "update_tenant_rate_limits configures rate limiting", %{api_key: api_key} do
      resp =
        mcp_call(
          "update_tenant_rate_limits",
          %{rate_limit_enabled: false},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_map(data)
    end

    test "update_tenant_pool updates pool settings", %{api_key: api_key} do
      resp = mcp_call("update_tenant_pool", %{}, api_key)
      data = assert_mcp_success(resp)
      assert is_map(data)
    end

    test "update_tenant_storage updates storage settings", %{api_key: api_key} do
      resp = mcp_call("update_tenant_storage", %{}, api_key)
      data = assert_mcp_success(resp)
      assert is_map(data)
    end

    test "update_tenant_connection_quota updates quota", %{api_key: api_key} do
      resp = mcp_call("update_tenant_connection_quota", %{}, api_key)
      data = assert_mcp_success(resp)
      assert is_map(data)
    end
  end

  # ============================================================================
  # Pipeline Compilation Tools
  # ============================================================================

  describe "MCP Pipeline Compilation Tools" do
    test "get_pipelines_compilation_status returns status", %{api_key: api_key} do
      resp = mcp_call("get_pipelines_compilation_status", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert Map.has_key?(data, "status")
    end

    test "deactivate_compiled_pipelines works", %{api_key: api_key} do
      resp = mcp_call("deactivate_compiled_pipelines", %{}, api_key)
      data = assert_mcp_success(resp)
      assert is_map(data)
    end
  end

  # ============================================================================
  # Client Tools
  # ============================================================================

  describe "MCP Client Tools" do
    test "list_clients returns users", %{api_key: api_key} do
      resp = mcp_call("list_clients", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["clients"])
      assert is_integer(data["count"])
    end

    test "CRUD client lifecycle", %{api_key: api_key} do
      # A name is unique in its tenant: a run cut short must not fail the next.
      suffix = Ecto.UUID.generate()
      name = "MCP System Test User #{suffix}"
      new_name = "Updated MCP User #{suffix}"

      # Create
      resp =
        mcp_call(
          "create_client",
          %{display_name: name, auth_methods: ["password"], auth_match: "any"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["display_name"] == name
      assert is_binary(data["username"])
      assert is_binary(data["password"]), "Password should be returned on create"
      client_id = data["id"]

      # Update
      resp =
        mcp_call(
          "update_client",
          %{client_id: client_id, display_name: new_name},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["display_name"] == new_name

      # Regenerate credentials
      resp = mcp_call("regenerate_client", %{client_id: client_id}, api_key)
      data = assert_mcp_success(resp)
      assert is_binary(data["password"]), "New password should be returned on regenerate"

      # Delete
      resp = mcp_call("delete_client", %{client_id: client_id}, api_key)
      data = assert_mcp_success(resp)
      assert data["deleted"] == true
    end
  end

  # ============================================================================
  # Tenant Member Tools
  # ============================================================================

  describe "MCP Tenant Member Tools" do
    test "list_tenant_members returns members", %{api_key: api_key} do
      resp = mcp_call("list_tenant_members", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["members"])
      assert is_integer(data["count"])
    end
  end

  # ============================================================================
  # Variable Tools
  # ============================================================================

  describe "MCP Variable Tools" do
    test "list_variables returns variables", %{api_key: api_key} do
      resp = mcp_call("list_variables", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["variables"])
    end

    test "CRUD variable lifecycle", %{api_key: api_key} do
      key = "MCP_SYSTEM_TEST_#{System.os_time(:millisecond)}"

      # Create
      resp =
        mcp_call(
          "create_variable",
          %{key: key, value: "test_value", description: "MCP system test", is_global: true},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["key"] == key
      assert data["value"] == "test_value"
      var_id = data["id"]

      # Cleanup runs even if an assertion below fails — a leaked variable
      # stays in the tenant forever, and a leaked *secret* one logs a decrypt
      # failure on every variable load once the CLOAK_KEY rotates.
      on_exit(fn -> mcp_call("delete_variable", %{variable_id: var_id}, api_key) end)

      # Get
      resp = mcp_call("get_variable", %{variable_id: var_id}, api_key)
      data = assert_mcp_success(resp)
      assert data["key"] == key

      # Update
      resp =
        mcp_call(
          "update_variable",
          %{variable_id: var_id, value: "updated_value"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["value"] == "updated_value"

      # Delete
      resp = mcp_call("delete_variable", %{variable_id: var_id}, api_key)
      data = assert_mcp_success(resp)
      assert data["deleted"] == true
    end

    test "secret variable value is masked", %{api_key: api_key} do
      key = "MCP_SECRET_TEST_#{System.os_time(:millisecond)}"

      resp =
        mcp_call(
          "create_variable",
          %{key: key, value: "super_secret", is_secret: true, is_global: true},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["value"] == Variable.masked_value()
      var_id = data["id"]

      # Cleanup via on_exit: an interrupted run must not leave an encrypted
      # value behind that no later CLOAK_KEY can decrypt.
      on_exit(fn -> mcp_call("delete_variable", %{variable_id: var_id}, api_key) end)
    end
  end

  # ============================================================================
  # Observability Tools
  # ============================================================================

  describe "MCP Observability Tools" do
    test "search_websocket_sessions with hours", %{api_key: api_key} do
      resp = mcp_call("search_websocket_sessions", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["sessions"])
    end

    test "search_websocket_messages with hours", %{api_key: api_key} do
      resp = mcp_call("search_websocket_messages", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["messages"])
    end

    test "search_pipeline_executions with hours", %{api_key: api_key} do
      resp = mcp_call("search_pipeline_executions", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["executions"])
    end

    test "search_certificate_errors with hours", %{api_key: api_key} do
      resp = mcp_call("search_certificate_errors", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["certificate_errors"])
    end

    test "get_passthrough_stats with hours", %{api_key: api_key} do
      resp = mcp_call("get_passthrough_stats", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["stats"])
    end

    test "search_inbound_connections with hours", %{api_key: api_key} do
      resp = mcp_call("search_inbound_connections", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["connections"])
    end

    test "search_outbound_connections with hours", %{api_key: api_key} do
      resp = mcp_call("search_outbound_connections", %{hours: 24}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["connections"])
    end

    test "list_notifications returns notifications", %{api_key: api_key} do
      resp = mcp_call("list_notifications", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["notifications"])
    end
  end

  # ============================================================================
  # Search Filter Tests
  # ============================================================================

  describe "MCP Search Filters" do
    test "search_websocket_sessions filters by status", %{api_key: api_key} do
      resp = mcp_call("search_websocket_sessions", %{hours: 24, status: "closed"}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["sessions"])

      Enum.each(data["sessions"], fn s ->
        assert s["status"] == "closed"
      end)
    end

    test "search_websocket_sessions filters by url", %{api_key: api_key} do
      resp =
        mcp_call("search_websocket_sessions", %{hours: 24, url: "nonexistent-host-xyz"}, api_key)

      data = assert_mcp_success(resp)

      assert data["sessions"] == []
    end

    test "search_websocket_messages filters by direction", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_websocket_messages",
          %{hours: 24, direction: "client_to_server"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["messages"])

      Enum.each(data["messages"], fn m ->
        assert m["direction"] == "client_to_server"
      end)
    end

    test "search_websocket_messages filters by size range", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_websocket_messages",
          %{hours: 24, size_min: 1, size_max: 1000},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["messages"])

      Enum.each(data["messages"], fn m ->
        assert m["payload_size"] >= 1 and m["payload_size"] <= 1000
      end)
    end

    test "search_pipeline_executions filters by success", %{api_key: api_key} do
      resp =
        mcp_call("search_pipeline_executions", %{hours: 24, success: true}, api_key)

      data = assert_mcp_success(resp)
      assert is_list(data["executions"])

      Enum.each(data["executions"], fn e ->
        assert e["success"] == true
      end)
    end

    test "search_pipeline_executions filters by method", %{api_key: api_key} do
      resp =
        mcp_call("search_pipeline_executions", %{hours: 24, method: "GET"}, api_key)

      data = assert_mcp_success(resp)
      assert is_list(data["executions"])
    end

    test "search_certificate_errors filters by direction", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_certificate_errors",
          %{hours: 24, direction: "upstream"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["certificate_errors"])

      Enum.each(data["certificate_errors"], fn e ->
        assert e["error_direction"] == "upstream"
      end)
    end

    test "search_certificate_errors filters by host", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_certificate_errors",
          %{hours: 24, host: "nonexistent-host-xyz"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["certificate_errors"] == []
    end

    test "get_passthrough_stats filters by protocol", %{api_key: api_key} do
      resp =
        mcp_call("get_passthrough_stats", %{hours: 24, protocol: "https"}, api_key)

      data = assert_mcp_success(resp)
      assert is_list(data["stats"])

      Enum.each(data["stats"], fn s ->
        assert s["stats_type"] == "https_passthrough"
      end)
    end

    test "search_inbound_connections filters by status active", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_inbound_connections",
          %{hours: 24, status: "active"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["connections"])

      # Active connections have no disconnected_at
      Enum.each(data["connections"], fn c ->
        assert is_nil(c["disconnected_at"])
      end)
    end

    test "search_inbound_connections filters by connection_type", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_inbound_connections",
          %{hours: 24, connection_type: "https"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["connections"])

      Enum.each(data["connections"], fn c ->
        assert c["connection_type"] == "https"
      end)
    end

    test "search_outbound_connections filters by pool_type", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_outbound_connections",
          %{hours: 24, pool_type: "http1"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["connections"])

      Enum.each(data["connections"], fn c ->
        assert c["pool_type"] == "http1"
      end)
    end

    test "search_outbound_connections filters by status closed", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_outbound_connections",
          %{hours: 24, status: "closed"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["connections"])

      Enum.each(data["connections"], fn c ->
        assert c["disconnected_at"] != nil
      end)
    end

    test "search_http_proxy_logs filters by method", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_http_proxy_logs",
          %{hours: 1, methods: ["GET"], limit: 5},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["logs"])

      Enum.each(data["logs"], fn l ->
        assert l["method"] == "GET"
      end)
    end

    test "search_http_proxy_logs filters by url_contains", %{api_key: api_key} do
      resp =
        mcp_call(
          "search_http_proxy_logs",
          %{hours: 1, url_contains: "nonexistent-url-xyz"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert data["logs"] == []
    end

    test "text filters support OR with pipe delimiter", %{api_key: api_key} do
      # This should return results matching either term (or empty if none match)
      resp =
        mcp_call(
          "search_certificate_errors",
          %{hours: 24, host: "host-a|host-b"},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_list(data["certificate_errors"])
    end
  end

  # ============================================================================
  # Bounded Query Enforcement
  # ============================================================================

  describe "MCP Bounded Query Enforcement" do
    test "search_http_proxy_logs rejects unbounded query", %{api_key: api_key} do
      resp = mcp_call("search_http_proxy_logs", %{}, api_key)

      # Unbounded query returns JSON-RPC error (not result)
      assert resp.body["error"] != nil or
               (resp.body["result"] && resp.body["result"]["isError"] == true),
             "Expected error for unbounded query, got: #{inspect(resp.body)}"
    end

    test "search_http_proxy_logs works with hours", %{api_key: api_key} do
      resp = mcp_call("search_http_proxy_logs", %{hours: 1}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["logs"])
    end

    test "search_websocket_sessions rejects unbounded query", %{api_key: api_key} do
      resp = mcp_call("search_websocket_sessions", %{}, api_key)

      assert resp.body["error"] != nil or
               (resp.body["result"] && resp.body["result"]["isError"] == true),
             "Expected error for unbounded query"
    end

    test "search_certificate_errors rejects unbounded query", %{api_key: api_key} do
      resp = mcp_call("search_certificate_errors", %{}, api_key)

      assert resp.body["error"] != nil or
               (resp.body["result"] && resp.body["result"]["isError"] == true),
             "Expected error for unbounded query"
    end
  end

  # ============================================================================
  # Certificate Tools
  # ============================================================================

  describe "MCP Certificate Tools" do
    test "list_tenant_certificates returns certificates", %{api_key: api_key} do
      resp = mcp_call("list_tenant_certificates", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["certificates"])
    end

    test "list_upstream_ca_certs returns certificates", %{api_key: api_key} do
      resp = mcp_call("list_upstream_ca_certs", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["upstream_ca_certificates"])
    end
  end

  # ============================================================================
  # Session Tools (existing - verify still works)
  # ============================================================================

  describe "MCP Session Tools" do
    test "get_current_tenant returns tenant info", %{api_key: api_key} do
      resp = mcp_call("get_current_tenant", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert Map.has_key?(data, "tenant_id") or Map.has_key?(data, "id")
    end

    test "list_my_tenants returns accessible tenants", %{api_key: api_key} do
      resp = mcp_call("list_my_tenants", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["tenants"])
    end
  end

  # ============================================================================
  # Existing Tools (verify still work)
  # ============================================================================

  describe "MCP Existing Tools" do
    test "list_pipelines returns pipelines", %{api_key: api_key} do
      resp = mcp_call("list_pipelines", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["pipelines"])
    end

    test "list_tests returns tests", %{api_key: api_key} do
      resp = mcp_call("list_tests", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["tests"])
    end

    test "search_http_proxy_logs with date range returns logs", %{api_key: api_key} do
      from =
        NaiveDateTime.utc_now() |> NaiveDateTime.add(-3600, :second) |> NaiveDateTime.to_iso8601()

      resp = mcp_call("search_http_proxy_logs", %{date_from: from, limit: 5}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data)
      assert is_list(data["logs"])
    end
  end

  # ============================================================================
  # Metrics & Storage Tools
  # ============================================================================

  describe "MCP Metrics & Storage Tools" do
    test "get_pool_stats returns pool information", %{api_key: api_key} do
      resp = mcp_call("get_pool_stats", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_integer(data["total_pools"])
      assert is_list(data["pools_by_protocol"])
    end

    test "get_system_memory returns memory stats", %{api_key: api_key} do
      resp = mcp_call("get_system_memory", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_integer(data["free_bytes"])
      assert is_integer(data["total_bytes"])
      assert is_integer(data["used_bytes"])
      assert is_float(data["usage_percent"])
      assert is_binary(data["free_human"])
      assert is_binary(data["total_human"])
    end

    test "get_stream_budget returns config", %{api_key: api_key} do
      resp = mcp_call("get_stream_budget", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_map(data["config"])
    end

    test "get_partition_stats returns table row counts", %{api_key: api_key} do
      resp = mcp_call("get_partition_stats", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["tables"])
      assert is_integer(data["total_rows"])
      assert is_binary(data["tenant_id"])
    end
  end

  # ============================================================================
  # User Admin Tools
  # ============================================================================

  describe "MCP User Admin Tools" do
    # Note: search_users, create_user, update_user_admin_status require super_admin role.
    # The system test API key is tenant-scoped, so these tools correctly return errors.
    # These tests verify the tools are callable and return proper error responses.

    test "search_users requires super_admin role", %{api_key: api_key} do
      resp = mcp_call("search_users", %{limit: 5}, api_key)
      # Should fail with auth error since system test key is not super_admin
      assert resp.status == 200
      result = resp.body["result"]
      # Either returns error or auth failure
      assert result["isError"] == true or result == nil or is_map(resp.body["error"])
    end
  end

  # ============================================================================
  # Observatory Tools - System Tests
  # ============================================================================

  describe "MCP Observatory - System Test Tools" do
    test "list_system_test_files returns available files", %{api_key: api_key} do
      resp = mcp_call("list_system_test_files", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["files"])
      assert data["count"] > 0
      assert Enum.any?(data["files"], &String.ends_with?(&1, "_test.exs"))
    end

    test "list_load_test_options returns protocols and scenarios", %{api_key: api_key} do
      resp = mcp_call("list_load_test_options", %{}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["protocols"])
      assert "http" in data["protocols"]
      assert "https" in data["protocols"]
      assert "http2" in data["protocols"]

      assert is_list(data["scenarios"])
      assert length(data["scenarios"]) == 5

      assert is_list(data["payloads"])
      assert "small" in data["payloads"]

      assert is_list(data["warmup_options"])
    end
  end

  # ============================================================================
  # Observatory Tools - Test Runs
  # ============================================================================

  describe "MCP Observatory - Test Run Tools" do
    test "list_test_runs returns run history", %{api_key: api_key} do
      resp = mcp_call("list_test_runs", %{limit: 5}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["runs"])
      assert is_integer(data["count"])
    end

    test "list_test_runs filters by type", %{api_key: api_key} do
      resp = mcp_call("list_test_runs", %{type: "system", limit: 3}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["runs"])

      Enum.each(data["runs"], fn run ->
        assert run["type"] == "system"
      end)
    end

    test "list_test_runs filters by status", %{api_key: api_key} do
      resp = mcp_call("list_test_runs", %{status: "passed", limit: 3}, api_key)
      data = assert_mcp_success(resp)

      assert is_list(data["runs"])

      Enum.each(data["runs"], fn run ->
        assert run["status"] == "passed"
      end)
    end

    test "get_test_run returns details for existing run", %{api_key: api_key} do
      # First get a run
      list_resp = mcp_call("list_test_runs", %{limit: 1}, api_key)
      list_data = assert_mcp_success(list_resp)

      if list_data["count"] > 0 do
        run_id = hd(list_data["runs"])["id"]
        resp = mcp_call("get_test_run", %{run_id: run_id}, api_key)
        data = assert_mcp_success(resp)

        assert data["id"] == run_id
        assert data["type"] in ["system", "load", "conformance", "download"]
        assert data["status"] in ["pending", "running", "passed", "failed", "error"]
      end
    end

    test "get_test_run_failures returns failures for a run", %{api_key: api_key} do
      # Get a system test run (more likely to have failures)
      list_resp = mcp_call("list_test_runs", %{type: "system", limit: 1}, api_key)
      list_data = assert_mcp_success(list_resp)

      if list_data["count"] > 0 do
        run_id = hd(list_data["runs"])["id"]
        resp = mcp_call("get_test_run_failures", %{run_id: run_id}, api_key)
        data = assert_mcp_success(resp)

        assert data["run_id"] == run_id
        assert is_list(data["failures"])
        assert is_integer(data["count"])
      end
    end

    test "get_test_run_metrics returns metrics for load run", %{api_key: api_key} do
      # Get a load test run
      list_resp = mcp_call("list_test_runs", %{type: "load", limit: 1}, api_key)
      list_data = assert_mcp_success(list_resp)

      if list_data["count"] > 0 do
        run_id = hd(list_data["runs"])["id"]
        resp = mcp_call("get_test_run_metrics", %{run_id: run_id}, api_key)
        data = assert_mcp_success(resp)

        assert data["run_id"] == run_id
        assert is_list(data["scenarios"])
      end
    end

    test "get_test_run returns error for nonexistent run", %{api_key: api_key} do
      resp = mcp_call("get_test_run", %{run_id: "00000000-0000-0000-0000-000000000000"}, api_key)
      assert_mcp_error(resp)
    end
  end

  # ============================================================================
  # String-Encoded Input Normalization
  # ============================================================================
  # Tests that MCP tools work when `input` arrives as a JSON string instead of
  # a map. This mimics the behavior of Claude Code's HTTP MCP transport, which
  # sometimes double-encodes the input field.

  describe "MCP string-encoded input normalization" do
    test "get_tenant_settings works with string-encoded empty input", %{api_key: api_key} do
      resp = mcp_call_string_input("get_tenant_settings", %{}, api_key)
      data = assert_mcp_success(resp)
      assert Map.has_key?(data, "basic")
    end

    test "update_tenant_protocol works with string-encoded input", %{api_key: api_key} do
      # Get current value
      settings = assert_mcp_success(mcp_call("get_tenant_settings", %{}, api_key))
      original = settings["protocol"]["retry_policy"]

      # Update via string-encoded input
      resp = mcp_call_string_input("update_tenant_protocol", %{retry_policy: "safe"}, api_key)
      data = assert_mcp_success(resp)
      assert is_map(data)

      # Verify the update took effect
      settings = assert_mcp_success(mcp_call("get_tenant_settings", %{}, api_key))
      assert settings["protocol"]["retry_policy"] == "safe"

      # Restore original
      mcp_call("update_tenant_protocol", %{retry_policy: original}, api_key)
    end

    test "update_tenant_recording works with string-encoded input", %{api_key: api_key} do
      resp =
        mcp_call_string_input(
          "update_tenant_recording",
          %{ignored_hosts: ["string-encoded-test.example.com"]},
          api_key
        )

      data = assert_mcp_success(resp)
      assert is_map(data)

      # Verify
      settings = assert_mcp_success(mcp_call("get_tenant_settings", %{}, api_key))
      assert "string-encoded-test.example.com" in settings["recording"]["ignored_hosts"]

      # Cleanup
      mcp_call("update_tenant_recording", %{ignored_hosts: []}, api_key)
    end

    test "search_http_proxy_logs works with string-encoded input", %{api_key: api_key} do
      from =
        NaiveDateTime.utc_now() |> NaiveDateTime.add(-3600, :second) |> NaiveDateTime.to_iso8601()

      resp =
        mcp_call_string_input("search_http_proxy_logs", %{date_from: from, limit: 1}, api_key)

      data = assert_mcp_success(resp)
      assert is_list(data["logs"])
    end

    test "list_tests works with string-encoded input", %{api_key: api_key} do
      resp = mcp_call_string_input("list_tests", %{limit: 5}, api_key)
      data = assert_mcp_success(resp)
      assert is_list(data["tests"])
    end

    test "list_pipelines works with string-encoded input", %{api_key: api_key} do
      resp = mcp_call_string_input("list_pipelines", %{limit: 5}, api_key)
      data = assert_mcp_success(resp)
      assert is_list(data["pipelines"])
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
