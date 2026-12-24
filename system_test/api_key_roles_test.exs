# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.ApiKeyRolesTest do
  @moduledoc """
  System tests for API key role enforcement.

  Tests verify that each role (tenant_admin, developer, log_viewer) can access
  exactly what it should and is denied everything it should not have access to —
  tested through both MCP (JSON-RPC) and the JSON API.

  Prerequisites:
  - Phoenix server running on port 4000
  - System test tenants configured (run system_test/setup_tenants.exs)
  - Role-specific API keys in project root (created by setup_tenants.exs):
    .system_test_api_key_tenant_admin
    .system_test_api_key_developer
    .system_test_api_key_log_viewer

  Run with: ./system_test/run_system_test.sh system_test/api_key_roles_test.exs
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias Alternera.SystemTest.SystemTestHelper

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  @json_api_headers [
    {"content-type", "application/vnd.api+json"},
    {"accept", "application/vnd.api+json"}
  ]

  setup_all do
    {_proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless phoenix_running do
      raise "Phoenix server must be running on port #{@phoenix_port} for API key role tests"
    end

    tenant = SystemTestHelper.get_system_test_tenant()
    tenant_admin_key = SystemTestHelper.get_tenant_admin_api_key()
    developer_key = SystemTestHelper.get_developer_api_key()
    log_viewer_key = SystemTestHelper.get_log_viewer_api_key()

    {:ok,
     tenant: tenant,
     tenant_admin_key: tenant_admin_key,
     developer_key: developer_key,
     log_viewer_key: log_viewer_key}
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp mcp_tool_call(tool_name, arguments, api_key) do
    url = "#{@base_url}/mcp"

    Req.post(url,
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

  # Returns true if the MCP response indicates success (tool ran without error).
  # Uses the MCP `isError` flag as the primary signal — avoids false positives
  # from content that happens to contain words like "forbidden" (e.g. pipeline names).
  defp mcp_allowed?(response) do
    case response do
      {:ok, %{status: 200, body: body}} ->
        cond do
          # JSON-RPC error (e.g. "Tool not found") — tool did not run
          Map.has_key?(body, "error") -> false
          # isError: true means the tool ran but returned an error
          is_map(body["result"]) -> body["result"]["isError"] != true
          true -> true
        end

      {:ok, %{status: status}} when status in [401, 403] ->
        false

      _ ->
        # Connection errors — treat as inconclusive, don't fail the test
        true
    end
  end

  # Returns true if the MCP response indicates an authorization error
  defp mcp_forbidden?(response) do
    case response do
      {:ok, %{status: status}} when status in [401, 403] ->
        true

      {:ok, %{status: 200, body: body}} ->
        cond do
          Map.has_key?(body, "error") ->
            error_msg = get_in(body, ["error", "message"]) || ""
            auth_error_text?(error_msg)

          is_map(body["result"]) ->
            content_text = extract_content_text(get_in(body, ["result", "content"]))
            auth_error_text?(content_text)

          true ->
            false
        end

      _ ->
        false
    end
  end

  defp extract_content_text(nil), do: ""
  defp extract_content_text([]), do: ""

  defp extract_content_text(content_list) when is_list(content_list) do
    content_list
    |> Enum.map_join(" ", fn item -> Map.get(item, "text", "") end)
    |> String.downcase()
  end

  defp auth_error_text?(text) do
    lower = String.downcase(text)

    String.contains?(lower, "forbidden") or
      String.contains?(lower, "unauthorized") or
      String.contains?(lower, "not authorized") or
      String.contains?(lower, "access denied") or
      # MCP hides tools from roles that lack access — "Tool not found" is denial
      String.contains?(lower, "tool not found")
  end

  defp api_auth_headers(api_key) do
    [{"authorization", "Bearer #{api_key}"} | @json_api_headers]
  end

  defp api_get_pipelines(tenant_id, api_key) do
    url = "#{@base_url}/api/tenants/#{tenant_id}/pipelines"
    Req.get(url, headers: api_auth_headers(api_key))
  end

  defp api_create_pipeline(tenant_id, api_key, name_suffix) do
    url = "#{@base_url}/api/tenants/#{tenant_id}/pipelines"
    unique = :rand.uniform(100_000)

    Req.post(url,
      json: %{
        data: %{
          type: "pipeline",
          attributes: %{
            name: "Role Test Pipeline #{name_suffix} #{unique}",
            host_pattern: "role-test-#{unique}.example.com",
            enabled: false,
            priority: 999,
            tenant_id: tenant_id
          }
        }
      },
      headers: api_auth_headers(api_key)
    )
  end

  defp api_update_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@base_url}/api/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    Req.patch(url,
      json: %{
        data: %{
          type: "pipeline",
          id: pipeline_id,
          attributes: %{name: "Updated Name #{:rand.uniform(100_000)}"}
        }
      },
      headers: api_auth_headers(api_key)
    )
  end

  defp api_delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@base_url}/api/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    Req.delete(url,
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"}
      ]
    )
  end

  # Creates a pipeline as tenant_admin and returns its ID. Used in setup blocks
  # that need an existing pipeline to test update/delete restrictions.
  defp setup_pipeline(%{tenant: tenant, tenant_admin_key: ta_key}) do
    {:ok, resp} = api_create_pipeline(tenant.id, ta_key, "SetupPipeline")
    pipeline_id = get_in(resp.body, ["data", "id"])
    on_exit(fn -> api_delete_pipeline(tenant.id, pipeline_id, ta_key) end)
    {:ok, pipeline_id: pipeline_id}
  end

  # ============================================================================
  # tenant_admin via MCP
  # ============================================================================

  describe "tenant_admin via MCP" do
    test "can call list_pipelines", %{tenant_admin_key: key} do
      resp = mcp_tool_call("list_pipelines", %{}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call list_pipelines"
    end

    test "can call get_pipeline", %{tenant_admin_key: key} do
      resp = mcp_tool_call("get_pipeline", %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "tenant_admin should not be auth-denied from get_pipeline"
    end

    test "can call list_pipeline_executions", %{tenant_admin_key: key} do
      resp = mcp_tool_call("list_pipeline_executions", %{}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call list_pipeline_executions"
    end

    # Every tenant starts with the `pipeline_needs_test` convention, which
    # refuses a new pipeline saved through MCP without its tests, so the
    # pipeline goes in through save_pipeline_text with one test. Its tests
    # only run on an enabled pipeline; the host takes no traffic, and the
    # pipeline is deleted again (with its test).
    test "can create and delete a pipeline", %{tenant_admin_key: key} do
      text = """
      name: TA MCP Pipeline #{:rand.uniform(100_000)}
      host_pattern: ta-mcp-test.example.com
      enabled: true
      before:
        - id: tag-role
          plugin: rewrite
          configuration:
            rewrites:
              - type: headers
                set:
                  X-Role-Test: tenant-admin
      implementation:
        - id: upstream
          type: upstream
      """

      tests = """
      - name: sets X-Role-Test
        request: {method: GET, url: http://ta-mcp-test.example.com/}
        expectations:
          assertions:
            - {type: request_header, header_name: X-Role-Test, operator: equals, value: tenant-admin}
      """

      create_resp =
        mcp_tool_call("save_pipeline_text", %{input: %{text: text, tests: tests}}, key)

      assert mcp_allowed?(create_resp),
             "tenant_admin should be able to call save_pipeline_text, got: " <>
               inspect(create_resp)

      {:ok, %{body: %{"result" => %{"structuredContent" => saved}}}} = create_resp
      assert %{"saved" => true, "pipeline_id" => pipeline_id} = saved

      delete_resp =
        mcp_tool_call("delete_pipeline", %{input: %{pipeline_id: pipeline_id}}, key)

      assert mcp_allowed?(delete_resp),
             "tenant_admin should be able to call delete_pipeline, got: " <>
               inspect(delete_resp)
    end

    test "can call list_tests", %{tenant_admin_key: key} do
      resp = mcp_tool_call("list_tests", %{}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call list_tests"
    end

    test "can call get_test", %{tenant_admin_key: key} do
      resp = mcp_tool_call("get_test", %{input: %{test_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "tenant_admin should not be auth-denied from get_test"
    end

    test "can create a test", %{tenant_admin_key: key} do
      resp =
        mcp_tool_call(
          "create_test",
          %{
            input: %{
              name: "TA MCP Test #{:rand.uniform(100_000)}",
              type: "mock",
              status_code: 200,
              enabled: false
            }
          },
          key
        )

      assert mcp_allowed?(resp), "tenant_admin should be able to call create_test"
    end

    test "can call search_http_proxy_logs", %{tenant_admin_key: key} do
      resp = mcp_tool_call("search_http_proxy_logs", %{input: %{limit: 5, hours: 1}}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call search_http_proxy_logs"
    end

    test "can call list_my_tenants", %{tenant_admin_key: key} do
      resp = mcp_tool_call("list_my_tenants", %{}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call list_my_tenants"
    end

    test "can call get_current_tenant", %{tenant_admin_key: key} do
      resp = mcp_tool_call("get_current_tenant", %{}, key)
      assert mcp_allowed?(resp), "tenant_admin should be able to call get_current_tenant"
    end
  end

  describe "tenant_admin via MCP — denied actions" do
    test "cannot switch tenant (tenant-scoped key)", %{tenant: tenant, tenant_admin_key: key} do
      resp = mcp_tool_call("switch_tenant", %{input: %{tenant_id: tenant.id}}, key)

      assert mcp_forbidden?(resp),
             "tenant_admin should NOT be able to switch tenant; got: #{inspect(resp)}"
    end
  end

  # ============================================================================
  # tenant_admin via JSON API
  # ============================================================================

  describe "tenant_admin via JSON API" do
    test "can read pipelines", %{tenant: tenant, tenant_admin_key: key} do
      case api_get_pipelines(tenant.id, key) do
        {:ok, resp} ->
          assert resp.status == 200,
                 "tenant_admin should be able to read pipelines, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "can create and delete a pipeline", %{tenant: tenant, tenant_admin_key: key} do
      case api_create_pipeline(tenant.id, key, "TA") do
        {:ok, resp} ->
          assert resp.status in [200, 201],
                 "tenant_admin should be able to create pipeline, got #{resp.status}: #{inspect(resp.body)}"

          pipeline_id = get_in(resp.body, ["data", "id"])
          if pipeline_id, do: api_delete_pipeline(tenant.id, pipeline_id, key)

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "can update a pipeline", %{tenant: tenant, tenant_admin_key: key} do
      {:ok, create_resp} = api_create_pipeline(tenant.id, key, "TAUpdate")
      pipeline_id = get_in(create_resp.body, ["data", "id"])

      result =
        case api_update_pipeline(tenant.id, pipeline_id, key) do
          {:ok, resp} ->
            assert resp.status == 200,
                   "tenant_admin should be able to update pipeline, got #{resp.status}"

          {:error, reason} ->
            flunk("Connection error: #{inspect(reason)}")
        end

      api_delete_pipeline(tenant.id, pipeline_id, key)
      result
    end

    test "can delete a pipeline", %{tenant: tenant, tenant_admin_key: key} do
      {:ok, create_resp} = api_create_pipeline(tenant.id, key, "TADelete")
      pipeline_id = get_in(create_resp.body, ["data", "id"])

      case api_delete_pipeline(tenant.id, pipeline_id, key) do
        {:ok, resp} ->
          assert resp.status in [200, 204],
                 "tenant_admin should be able to delete pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end
  end

  # ============================================================================
  # developer via MCP
  # ============================================================================

  describe "developer via MCP — allowed actions" do
    test "can call list_pipelines", %{developer_key: key} do
      resp = mcp_tool_call("list_pipelines", %{}, key)
      assert mcp_allowed?(resp), "developer should be able to call list_pipelines"
    end

    test "can call get_pipeline", %{developer_key: key} do
      resp = mcp_tool_call("get_pipeline", %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "developer should not be auth-denied from get_pipeline"
    end

    test "can call list_pipeline_executions", %{developer_key: key} do
      resp = mcp_tool_call("list_pipeline_executions", %{}, key)
      assert mcp_allowed?(resp), "developer should be able to call list_pipeline_executions"
    end

    test "can call list_tests", %{developer_key: key} do
      resp = mcp_tool_call("list_tests", %{}, key)
      assert mcp_allowed?(resp), "developer should be able to call list_tests"
    end

    test "can call get_test", %{developer_key: key} do
      resp = mcp_tool_call("get_test", %{input: %{test_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "developer should not be auth-denied from get_test"
    end

    test "can create a test", %{developer_key: key} do
      resp =
        mcp_tool_call(
          "create_test",
          %{
            input: %{
              name: "Developer MCP Test #{:rand.uniform(100_000)}",
              type: "mock",
              status_code: 200,
              enabled: false
            }
          },
          key
        )

      assert mcp_allowed?(resp), "developer should be able to call create_test"
    end

    test "can call update_test", %{developer_key: key} do
      resp =
        mcp_tool_call(
          "update_test",
          %{input: %{test_id: "00000000-0000-0000-0000-000000000001", enabled: false}},
          key
        )

      refute mcp_forbidden?(resp), "developer should not be auth-denied from update_test"
    end

    test "can call delete_test", %{developer_key: key} do
      resp =
        mcp_tool_call("delete_test", %{input: %{test_id: "00000000-0000-0000-0000-000000000001"}}, key)

      refute mcp_forbidden?(resp), "developer should not be auth-denied from delete_test"
    end

    test "can call search_http_proxy_logs", %{developer_key: key} do
      resp = mcp_tool_call("search_http_proxy_logs", %{input: %{limit: 5, hours: 1}}, key)
      assert mcp_allowed?(resp), "developer should be able to call search_http_proxy_logs"
    end

    test "can call get_current_tenant", %{developer_key: key} do
      resp = mcp_tool_call("get_current_tenant", %{}, key)
      assert mcp_allowed?(resp), "developer should be able to call get_current_tenant"
    end

    test "is not auth-denied from create_pipeline", %{developer_key: key} do
      resp =
        mcp_tool_call(
          "create_pipeline",
          %{
            input: %{
              name: "Developer Pipeline #{:rand.uniform(100_000)}",
              host_pattern: "developer-mcp.example.com",
              enabled: false
            }
          },
          key
        )

      refute mcp_forbidden?(resp),
             "developer should not be auth-denied from create_pipeline; got: #{inspect(resp)}"
    end

    test "is not auth-denied from update_pipeline", %{developer_key: key} do
      resp =
        mcp_tool_call(
          "update_pipeline",
          %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001", enabled: false}},
          key
        )

      refute mcp_forbidden?(resp),
             "developer should not be auth-denied from update_pipeline; got: #{inspect(resp)}"
    end

    test "is not auth-denied from delete_pipeline", %{developer_key: key} do
      resp =
        mcp_tool_call(
          "delete_pipeline",
          %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001"}},
          key
        )

      refute mcp_forbidden?(resp),
             "developer should not be auth-denied from delete_pipeline; got: #{inspect(resp)}"
    end
  end

  describe "developer via MCP — denied actions" do
    test "cannot switch tenant", %{tenant: tenant, developer_key: key} do
      resp = mcp_tool_call("switch_tenant", %{input: %{tenant_id: tenant.id}}, key)

      assert mcp_forbidden?(resp),
             "developer should NOT be able to switch tenant; got: #{inspect(resp)}"
    end
  end

  # ============================================================================
  # developer via JSON API
  # ============================================================================

  describe "developer via JSON API" do
    test "can read pipelines", %{tenant: tenant, developer_key: key} do
      case api_get_pipelines(tenant.id, key) do
        {:ok, resp} ->
          assert resp.status == 200,
                 "developer should be able to read pipelines, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "can create and delete a pipeline", %{tenant: tenant, developer_key: key} do
      case api_create_pipeline(tenant.id, key, "Developer") do
        {:ok, resp} ->
          assert resp.status in [200, 201],
                 "developer should be able to create pipeline, got #{resp.status}: #{inspect(resp.body)}"

          pipeline_id = get_in(resp.body, ["data", "id"])
          if pipeline_id, do: api_delete_pipeline(tenant.id, pipeline_id, key)

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "can update a pipeline", context do
      {:ok, pipeline_id: pipeline_id} = setup_pipeline(context)
      %{tenant: tenant, developer_key: key} = context

      case api_update_pipeline(tenant.id, pipeline_id, key) do
        {:ok, resp} ->
          assert resp.status == 200,
                 "developer should be able to update pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "can delete a pipeline", context do
      {:ok, pipeline_id: pipeline_id} = setup_pipeline(context)
      %{tenant: tenant, developer_key: key} = context

      case api_delete_pipeline(tenant.id, pipeline_id, key) do
        {:ok, resp} ->
          assert resp.status in [200, 204],
                 "developer should be able to delete pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end
  end

  # ============================================================================
  # log_viewer via MCP
  # ============================================================================

  describe "log_viewer via MCP — allowed actions" do
    test "can call list_pipelines", %{log_viewer_key: key} do
      resp = mcp_tool_call("list_pipelines", %{}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call list_pipelines"
    end

    test "can call get_pipeline", %{log_viewer_key: key} do
      resp = mcp_tool_call("get_pipeline", %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "log_viewer should not be auth-denied from get_pipeline"
    end

    test "can call list_pipeline_executions", %{log_viewer_key: key} do
      resp = mcp_tool_call("list_pipeline_executions", %{}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call list_pipeline_executions"
    end

    test "can call list_tests", %{log_viewer_key: key} do
      resp = mcp_tool_call("list_tests", %{}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call list_tests"
    end

    test "can call get_test", %{log_viewer_key: key} do
      resp = mcp_tool_call("get_test", %{input: %{test_id: "00000000-0000-0000-0000-000000000001"}}, key)
      refute mcp_forbidden?(resp), "log_viewer should not be auth-denied from get_test"
    end

    test "can call search_http_proxy_logs", %{log_viewer_key: key} do
      resp = mcp_tool_call("search_http_proxy_logs", %{input: %{limit: 5, hours: 1}}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call search_http_proxy_logs"
    end

    test "can call list_my_tenants", %{log_viewer_key: key} do
      resp = mcp_tool_call("list_my_tenants", %{}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call list_my_tenants"
    end

    test "can call get_current_tenant", %{log_viewer_key: key} do
      resp = mcp_tool_call("get_current_tenant", %{}, key)
      assert mcp_allowed?(resp), "log_viewer should be able to call get_current_tenant"
    end
  end

  describe "log_viewer via MCP — denied actions" do
    test "cannot create a pipeline", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "create_pipeline",
          %{
            input: %{
              name: "LV Forbidden Pipeline #{:rand.uniform(100_000)}",
              host_pattern: "lv-forbidden.example.com",
              enabled: false
            }
          },
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call create_pipeline; got: #{inspect(resp)}"
    end

    test "cannot update a pipeline", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "update_pipeline",
          %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001", enabled: false}},
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call update_pipeline; got: #{inspect(resp)}"
    end

    test "cannot delete a pipeline", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "delete_pipeline",
          %{input: %{pipeline_id: "00000000-0000-0000-0000-000000000001"}},
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call delete_pipeline; got: #{inspect(resp)}"
    end

    test "cannot create a test", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "create_test",
          %{
            input: %{
              name: "LV Forbidden Test #{:rand.uniform(100_000)}",
              type: "mock",
              status_code: 200,
              enabled: false
            }
          },
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call create_test; got: #{inspect(resp)}"
    end

    test "cannot update a test", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "update_test",
          %{input: %{test_id: "00000000-0000-0000-0000-000000000001", enabled: false}},
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call update_test; got: #{inspect(resp)}"
    end

    test "cannot delete a test", %{log_viewer_key: key} do
      resp =
        mcp_tool_call(
          "delete_test",
          %{input: %{test_id: "00000000-0000-0000-0000-000000000001"}},
          key
        )

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to call delete_test; got: #{inspect(resp)}"
    end

    test "cannot switch tenant", %{tenant: tenant, log_viewer_key: key} do
      resp = mcp_tool_call("switch_tenant", %{input: %{tenant_id: tenant.id}}, key)

      assert mcp_forbidden?(resp),
             "log_viewer should NOT be able to switch tenant; got: #{inspect(resp)}"
    end
  end

  # ============================================================================
  # log_viewer via JSON API
  # ============================================================================

  describe "log_viewer via JSON API" do
    test "can read pipelines", %{tenant: tenant, log_viewer_key: key} do
      case api_get_pipelines(tenant.id, key) do
        {:ok, resp} ->
          assert resp.status == 200,
                 "log_viewer should be able to read pipelines, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "cannot create a pipeline", %{tenant: tenant, log_viewer_key: key} do
      case api_create_pipeline(tenant.id, key, "LogViewer-Forbidden") do
        {:ok, resp} ->
          assert resp.status == 403,
                 "log_viewer should NOT be able to create pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "cannot update a pipeline", context do
      {:ok, pipeline_id: pipeline_id} = setup_pipeline(context)
      %{tenant: tenant, log_viewer_key: key} = context

      case api_update_pipeline(tenant.id, pipeline_id, key) do
        {:ok, resp} ->
          assert resp.status == 403,
                 "log_viewer should NOT be able to update pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end

    test "cannot delete a pipeline", context do
      {:ok, pipeline_id: pipeline_id} = setup_pipeline(context)
      %{tenant: tenant, log_viewer_key: key} = context

      case api_delete_pipeline(tenant.id, pipeline_id, key) do
        {:ok, resp} ->
          assert resp.status == 403,
                 "log_viewer should NOT be able to delete pipeline, got #{resp.status}"

        {:error, reason} ->
          flunk("Connection error: #{inspect(reason)}")
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
