# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.JsonApiEndpointsTest do
  @moduledoc """
  System tests for all JSON:API endpoints.

  Tests verify:
  - All JSON:API resources are accessible with valid API key
  - CRUD operations work for writable resources
  - Read-only resources return proper data
  - Tenant isolation is enforced
  - Proper error responses for invalid requests

  Prerequisites:
  - Phoenix server running on port 4000
  - System test API key configured in .system_test_api_key
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @base_url "http://localhost:#{@phoenix_port}"

  # Scenarios are off by default (`SCENARIOS_ENABLED`, see
  # `ReactiveProxy.Features`): while the flag is off the JSON:API scenario
  # routes are unreachable and answer 404. Export SCENARIOS_ENABLED=true for
  # the test run when the server under test has it on.
  @scenarios_enabled System.get_env("SCENARIOS_ENABLED") == "true"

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

  defp json_api_get(path, api_key) do
    Req.get!("#{@base_url}/api/json#{path}",
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ]
    )
  end

  # These index tests used to assert only `is_list(data)`, which is how a 500
  # on one resource and a dead 400 on five others both survived unnoticed.
  # Assert three things instead: the index answers, the page limit is honoured
  # (`page[size]` is not Ash's spelling — it was silently ignored, so nothing
  # here ever paginated), and the first row can be fetched through the nested
  # `get` route. That last one is the part that was broken: AshJsonApi scopes
  # it on the `:tenant_id` path param, which needs a public `tenant_id`.
  defp assert_collection(tenant, api_key, route) do
    resp = json_api_get("/tenants/#{tenant.id}/#{route}?page[limit]=10", api_key)

    assert resp.status == 200,
           "#{route} index: expected 200, got #{resp.status} — #{inspect(resp.body)}"

    assert is_list(resp.body["data"])
    assert length(resp.body["data"]) <= 10

    # An empty collection cannot exercise get-by-id; the tenant has rows for
    # these routes in a normal run, so this only goes quiet on a fresh install.
    case resp.body["data"] do
      [%{"id" => id} | _] ->
        one = json_api_get("/tenants/#{tenant.id}/#{route}/#{id}", api_key)

        assert one.status == 200,
               "#{route} get-by-id: expected 200, got #{one.status} — #{inspect(one.body)}"

        assert one.body["data"]["id"] == id

      [] ->
        :ok
    end
  end

  defp json_api_post(path, body, api_key) do
    Req.post!("#{@base_url}/api/json#{path}",
      json: body,
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ]
    )
  end

  defp json_api_patch(path, body, api_key) do
    Req.patch!("#{@base_url}/api/json#{path}",
      json: body,
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ]
    )
  end

  defp json_api_delete(path, api_key) do
    Req.delete!("#{@base_url}/api/json#{path}",
      headers: [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/vnd.api+json"},
        {"content-type", "application/vnd.api+json"}
      ]
    )
  end

  # ============================================================================
  # Pipelines (existing - verify still works)
  # ============================================================================

  # ============================================================================
  # Tenant Settings (NEW)
  # ============================================================================

  describe "Tenant Settings JSON:API" do
    test "get tenant by id", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}", api_key)
      assert resp.status == 200
      assert resp.body["data"]["id"] == tenant.id
      assert resp.body["data"]["attributes"]["name"] == tenant.name
    end

    test "update tenant basic settings", %{tenant: tenant, api_key: api_key} do
      # Read the current name directly from API to avoid stale setup data
      get_resp = json_api_get("/tenants/#{tenant.id}", api_key)
      original_name = get_resp.body["data"]["attributes"]["name"]

      on_exit(fn ->
        # Always restore the original name, even if test fails
        restore_body = %{
          data: %{type: "tenant", id: tenant.id, attributes: %{name: original_name}}
        }

        json_api_patch("/tenants/#{tenant.id}/basic", restore_body, api_key)
      end)

      update_body = %{
        data: %{
          type: "tenant",
          id: tenant.id,
          attributes: %{name: "#{original_name} (api-test)"}
        }
      }

      resp = json_api_patch("/tenants/#{tenant.id}/basic", update_body, api_key)
      assert resp.status == 200
      assert resp.body["data"]["attributes"]["name"] == "#{original_name} (api-test)"
    end

    test "update tenant recording settings", %{tenant: tenant, api_key: api_key} do
      on_exit(fn ->
        cleanup_body = %{
          data: %{type: "tenant", id: tenant.id, attributes: %{ignored_hosts: []}}
        }

        json_api_patch("/tenants/#{tenant.id}/recording", cleanup_body, api_key)
      end)

      update_body = %{
        data: %{
          type: "tenant",
          id: tenant.id,
          attributes: %{ignored_hosts: ["api-test.example.com"]}
        }
      }

      resp = json_api_patch("/tenants/#{tenant.id}/recording", update_body, api_key)
      assert resp.status == 200
    end

    test "update tenant protocol settings", %{tenant: tenant, api_key: api_key} do
      on_exit(fn ->
        cleanup_body = %{
          data: %{
            type: "tenant",
            id: tenant.id,
            attributes: %{ssl_skip_verification_hostnames: []}
          }
        }

        json_api_patch("/tenants/#{tenant.id}/protocol", cleanup_body, api_key)
      end)

      update_body = %{
        data: %{
          type: "tenant",
          id: tenant.id,
          attributes: %{ssl_skip_verification_hostnames: ["*.api-test.local"]}
        }
      }

      resp = json_api_patch("/tenants/#{tenant.id}/protocol", update_body, api_key)
      assert resp.status == 200
    end
  end

  # ============================================================================
  # Pipelines (existing - verify still works)
  # ============================================================================

  describe "Pipelines JSON:API" do
    test "list pipelines", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/pipelines", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "CRUD pipeline", %{tenant: tenant, api_key: api_key} do
      # Create
      body = %{
        data: %{
          type: "pipeline",
          attributes: %{
            tenant_id: tenant.id,
            name: "system-test-pipeline-#{System.unique_integer([:positive])}",
            host_pattern: "^.*system-test-host\\.local.*$",
            priority: 999,
            enabled: false,
            conditions: [],
            before: [],
            implementation: [%{"plugin" => "upstream", "settings" => %{}}],
            after: [],
            on_error: []
          }
        }
      }

      create_resp = json_api_post("/tenants/#{tenant.id}/pipelines", body, api_key)
      assert create_resp.status == 201
      pipeline_id = create_resp.body["data"]["id"]
      assert is_binary(pipeline_id)

      # Read
      get_resp = json_api_get("/tenants/#{tenant.id}/pipelines/#{pipeline_id}", api_key)
      assert get_resp.status == 200
      assert get_resp.body["data"]["attributes"]["name"] =~ "system-test-pipeline"

      # Update
      update_body = %{
        data: %{
          type: "pipeline",
          id: pipeline_id,
          attributes: %{description: "Updated by system test"}
        }
      }

      patch_resp =
        json_api_patch("/tenants/#{tenant.id}/pipelines/#{pipeline_id}", update_body, api_key)

      assert patch_resp.status == 200
      assert patch_resp.body["data"]["attributes"]["description"] == "Updated by system test"

      # Delete
      del_resp = json_api_delete("/tenants/#{tenant.id}/pipelines/#{pipeline_id}", api_key)
      assert del_resp.status == 200
    end
  end

  # ============================================================================
  # HTTP Exchanges (existing - verify still works)
  # ============================================================================

  describe "HTTP Exchanges JSON:API" do
    test "search http exchanges", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "http-exchanges")
    end
  end

  # ============================================================================
  # Scenarios (NEW)
  # ============================================================================

  describe "Scenarios JSON:API" do
    test "list scenarios", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/scenarios", api_key)

      if @scenarios_enabled do
        assert resp.status == 200
        assert is_list(resp.body["data"])
      else
        assert resp.status == 404
      end
    end
  end

  # ============================================================================
  # Scenario Executions (NEW)
  # ============================================================================

  describe "Scenario Executions JSON:API" do
    test "list scenario executions", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/scenario-executions", api_key)

      if @scenarios_enabled do
        assert resp.status == 200
        assert is_list(resp.body["data"])
      else
        assert resp.status == 404
      end
    end
  end

  # ============================================================================
  # Tenant Memberships (NEW)
  # ============================================================================

  describe "Tenant Memberships JSON:API" do
    test "list tenant memberships", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/memberships", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end
  end

  # ============================================================================
  # Tests/Mocks (existing - verify still works)
  # ============================================================================

  describe "Tests JSON:API" do
    test "list tests", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/tests", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end
  end

  # ============================================================================
  # Variables (existing JSON:API - verify still works)
  # ============================================================================

  describe "Variables JSON:API" do
    test "CRUD variable", %{tenant: tenant, api_key: api_key} do
      # Create
      body = %{
        data: %{
          type: "variable",
          attributes: %{
            tenant_id: tenant.id,
            key: "SYSTEM_TEST_VAR_#{System.unique_integer([:positive])}",
            value: "test_value",
            description: "Created by system test",
            is_secret: false,
            is_global: true
          }
        }
      }

      create_resp = json_api_post("/tenants/#{tenant.id}/variables", body, api_key)
      assert create_resp.status == 201
      var_id = create_resp.body["data"]["id"]

      # Read
      get_resp = json_api_get("/tenants/#{tenant.id}/variables/#{var_id}", api_key)
      assert get_resp.status == 200

      # Update
      update_body = %{
        data: %{type: "variable", id: var_id, attributes: %{value: "updated_value"}}
      }

      patch_resp =
        json_api_patch("/tenants/#{tenant.id}/variables/#{var_id}", update_body, api_key)

      assert patch_resp.status == 200

      # Delete
      del_resp = json_api_delete("/tenants/#{tenant.id}/variables/#{var_id}", api_key)
      assert del_resp.status == 200
    end
  end

  # ============================================================================
  # Proxy Users (NEW)
  # ============================================================================

  describe "Proxy Users JSON:API" do
    test "list proxy users", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/proxy-users", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get proxy user by id", %{tenant: tenant, api_key: api_key} do
      proxy_user = SystemTestHelper.get_system_test_proxy_user()
      resp = json_api_get("/tenants/#{tenant.id}/proxy-users/#{proxy_user.id}", api_key)
      assert resp.status == 200
      assert resp.body["data"]["id"] == proxy_user.id
      assert resp.body["data"]["attributes"]["display_name"] == proxy_user.display_name
    end

    test "update proxy user via JSON:API", %{tenant: tenant, api_key: api_key} do
      proxy_user = SystemTestHelper.get_system_test_proxy_user()

      on_exit(fn ->
        restore_body = %{
          data: %{
            type: "proxy_user",
            id: proxy_user.id,
            attributes: %{display_name: proxy_user.display_name}
          }
        }

        json_api_patch(
          "/tenants/#{tenant.id}/proxy-users/#{proxy_user.id}",
          restore_body,
          api_key
        )
      end)

      update_body = %{
        data: %{
          type: "proxy_user",
          id: proxy_user.id,
          attributes: %{display_name: "Updated via JSON:API"}
        }
      }

      patch_resp =
        json_api_patch(
          "/tenants/#{tenant.id}/proxy-users/#{proxy_user.id}",
          update_body,
          api_key
        )

      assert patch_resp.status == 200
      assert patch_resp.body["data"]["attributes"]["display_name"] == "Updated via JSON:API"
    end
  end

  # ============================================================================
  # Notifications (NEW)
  # ============================================================================

  describe "Notifications JSON:API" do
    test "list pending notifications", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/notifications", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end
  end

  # ============================================================================
  # WebSocket Sessions (NEW)
  # ============================================================================

  describe "WebSocket Sessions JSON:API" do
    test "list websocket sessions", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "websocket-sessions")
    end
  end

  # ============================================================================
  # WebSocket Messages (NEW)
  # ============================================================================

  describe "WebSocket Messages JSON:API" do
    test "list websocket messages", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "websocket-messages")
    end
  end

  # ============================================================================
  # Passthrough Stats (NEW)
  # ============================================================================

  describe "Passthrough Stats JSON:API" do
    test "list passthrough stats", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "passthrough-stats")
    end
  end

  # ============================================================================
  # Certificate Errors (NEW)
  # ============================================================================

  describe "Certificate Errors JSON:API" do
    test "list certificate errors", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "certificate-errors")
    end
  end

  # ============================================================================
  # Inbound Connections (NEW)
  # ============================================================================

  describe "Inbound Connections JSON:API" do
    test "list inbound connections", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "inbound-connections")
    end
  end

  # ============================================================================
  # Outbound Connections (NEW)
  # ============================================================================

  describe "Outbound Connections JSON:API" do
    test "list outbound connections", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "outbound-connections")
    end
  end

  # ============================================================================
  # Test Executions
  # ============================================================================

  describe "Test Executions JSON:API" do
    test "list test executions", %{tenant: tenant, api_key: api_key} do
      assert_collection(tenant, api_key, "test-executions")
    end
  end

  # ============================================================================
  # Tenant Certificates (NEW)
  # ============================================================================

  describe "Tenant Certificates JSON:API" do
    test "list tenant certificates", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/certificates", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get tenant certificate by id", %{tenant: tenant, api_key: api_key} do
      # First list to find a certificate (if any exist)
      list_resp = json_api_get("/tenants/#{tenant.id}/certificates", api_key)
      assert list_resp.status == 200

      case list_resp.body["data"] do
        [first | _] ->
          cert_id = first["id"]
          get_resp = json_api_get("/tenants/#{tenant.id}/certificates/#{cert_id}", api_key)
          assert get_resp.status == 200
          assert get_resp.body["data"]["id"] == cert_id
          assert is_binary(get_resp.body["data"]["attributes"]["name"])

        [] ->
          # No certificates to test - skip
          :ok
      end
    end
  end

  # ============================================================================
  # Upstream CA Certificates (NEW)
  # ============================================================================

  describe "Upstream CA Certificates JSON:API" do
    test "list upstream CA certificates", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/upstream-ca-certificates", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get and update upstream CA certificate", %{tenant: tenant, api_key: api_key} do
      # List to find an existing certificate (if any)
      list_resp = json_api_get("/tenants/#{tenant.id}/upstream-ca-certificates", api_key)
      assert list_resp.status == 200

      case list_resp.body["data"] do
        [first | _] ->
          cert_id = first["id"]

          # Read individual
          get_resp =
            json_api_get(
              "/tenants/#{tenant.id}/upstream-ca-certificates/#{cert_id}",
              api_key
            )

          assert get_resp.status == 200
          assert get_resp.body["data"]["id"] == cert_id
          assert is_binary(get_resp.body["data"]["attributes"]["name"])

          # Update description
          original_desc = get_resp.body["data"]["attributes"]["description"]

          update_body = %{
            data: %{
              type: "upstream_ca_certificate",
              id: cert_id,
              attributes: %{description: "Updated by JSON:API system test"}
            }
          }

          patch_resp =
            json_api_patch(
              "/tenants/#{tenant.id}/upstream-ca-certificates/#{cert_id}",
              update_body,
              api_key
            )

          assert patch_resp.status == 200

          assert patch_resp.body["data"]["attributes"]["description"] ==
                   "Updated by JSON:API system test"

          # Restore original description
          restore_body = %{
            data: %{
              type: "upstream_ca_certificate",
              id: cert_id,
              attributes: %{description: original_desc}
            }
          }

          json_api_patch(
            "/tenants/#{tenant.id}/upstream-ca-certificates/#{cert_id}",
            restore_body,
            api_key
          )

        [] ->
          # No certificates to test
          :ok
      end
    end
  end

  # ============================================================================
  # Compilation Status (existing - verify still works)
  # ============================================================================

  describe "Compilation Status JSON:API" do
    test "list compilation status", %{tenant: tenant, api_key: api_key} do
      resp = json_api_get("/tenants/#{tenant.id}/pipeline-compilation-status", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end
  end

  # ============================================================================
  # OpenAPI Spec (NEW - public endpoint)
  # ============================================================================

  describe "OpenAPI spec" do
    test "OpenAPI spec is publicly accessible" do
      resp = Req.get!("#{@base_url}/api/json/open_api")
      assert resp.status == 200
      assert is_map(resp.body)
      assert Map.has_key?(resp.body, "paths")
      assert Map.has_key?(resp.body, "components")
    end

    test "SwaggerUI is publicly accessible" do
      resp = Req.get!("#{@base_url}/api/json/swaggerui")

      assert resp.status == 200
    end
  end

  # ============================================================================
  # Authentication / Authorization
  # ============================================================================
  # Observatory (NEW)
  # ============================================================================

  describe "Observatory Test Runs JSON:API" do
    test "list test runs", %{api_key: api_key} do
      resp = json_api_get("/observatory/test-runs", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get test run by id", %{api_key: api_key} do
      # First list to get a valid ID
      list_resp = json_api_get("/observatory/test-runs", api_key)

      if list_resp.body["data"] != [] do
        run_id = hd(list_resp.body["data"])["id"]
        resp = json_api_get("/observatory/test-runs/#{run_id}", api_key)
        assert resp.status == 200
        assert resp.body["data"]["id"] == run_id
        assert resp.body["data"]["type"] == "test_run"
      end
    end
  end

  describe "Observatory Test Results JSON:API" do
    test "list test results", %{api_key: api_key} do
      resp = json_api_get("/observatory/test-results", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get test result by id", %{api_key: api_key} do
      list_resp = json_api_get("/observatory/test-results", api_key)

      if list_resp.body["data"] != [] do
        result_id = hd(list_resp.body["data"])["id"]
        resp = json_api_get("/observatory/test-results/#{result_id}", api_key)
        assert resp.status == 200
        assert resp.body["data"]["id"] == result_id
        assert resp.body["data"]["type"] == "test_result"
      end
    end
  end

  describe "Observatory Performance Metrics JSON:API" do
    test "list performance metrics", %{api_key: api_key} do
      resp = json_api_get("/observatory/performance-metrics", api_key)
      assert resp.status == 200
      assert is_list(resp.body["data"])
    end

    test "get performance metric by id", %{api_key: api_key} do
      list_resp = json_api_get("/observatory/performance-metrics", api_key)

      if list_resp.body["data"] != [] do
        metric_id = hd(list_resp.body["data"])["id"]
        resp = json_api_get("/observatory/performance-metrics/#{metric_id}", api_key)
        assert resp.status == 200
        assert resp.body["data"]["id"] == metric_id
        assert resp.body["data"]["type"] == "performance_metric"
      end
    end
  end

  # ============================================================================

  describe "JSON:API authentication" do
    test "unauthenticated request is rejected", %{tenant: tenant} do
      resp =
        Req.get!("#{@base_url}/api/json/tenants/#{tenant.id}/pipelines",
          headers: [
            {"accept", "application/vnd.api+json"},
            {"content-type", "application/vnd.api+json"}
          ]
        )

      assert resp.status in [401, 403]
    end

    test "wrong tenant is rejected", %{api_key: api_key} do
      fake_tenant_id = "00000000-0000-0000-0000-000000000099"

      resp = json_api_get("/tenants/#{fake_tenant_id}/pipelines", api_key)

      # Should be 403 (forbidden) because API key is scoped to a different tenant
      assert resp.status in [403, 404]
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
