# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineConditionsTest do
  @moduledoc """
  System tests for pipeline conditions in both interpreted and compiled modes.

  Tests condition types:
  - path (equals, starts_with, contains, regex)
  - method (equals)
  - scheme (protocol matching)

  Tests both evaluation modes:
  - Interpreted mode: pipelines evaluated at runtime via Pipelines.Matcher
  - Compiled mode: pipelines compiled to optimized Elixir modules

  Run with: MIX_ENV=dev mix run --no-start system_test/routing_conditions_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_pipelines(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    cleanup_all_test_pipelines(tenant.id, api_key)

    # Ensure we start in interpreted mode (not compiled from previous tests)
    SystemTestHelper.deactivate_compiled_mode(tenant.id)

    on_exit(fn ->
      cleanup_all_test_pipelines(tenant.id, api_key)
      # Reset to interpreted mode after test
      SystemTestHelper.deactivate_compiled_mode(tenant.id)
    end)

    %{
      tenant: tenant,
      api_key: api_key
    }
  end

  # ============================================================================
  # Path Conditions - Interpreted Mode
  # ============================================================================

  describe "path conditions - interpreted mode" do
    test "path equals condition matches exact path", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path equals",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Path-Match" => "exact"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/users/123", via: :get, to: &echo_headers/1)

      # Exact match
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "exact"

      # Should not match different path
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users/123"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path starts_with condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path starts_with",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Path-Match" => "prefix"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :get, to: &echo_headers/1)

      # Should match
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "prefix"

      # Should not match
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/other/path"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path contains condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path contains",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "contains", "pattern" => "admin"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Path-Match" => "contains"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/admin/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/public", via: :get, to: &echo_headers/1)

      # Should match
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/admin/users"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "contains"

      # Should not match
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/public"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path regex condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Path regex",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "regex", "pattern" => "^/api/v[0-9]+/.*"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Path-Match" => "regex"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/v1/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/v2/posts", via: :get, to: &echo_headers/1)
      TestServer.add("/api/old/data", via: :get, to: &echo_headers/1)

      # Should match v1
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/v1/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "regex"

      # Should match v2
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/v2/posts"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == "regex"

      # Should not match old
      {response3, test_id3} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/old/data"))
      body3 = Jason.decode!(response3.body)
      assert body3["x-path-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)
      assert exchange3 != nil
      assert exchange3.status_code == 200

      assert exchange3.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  # ============================================================================
  # Method Conditions - Interpreted Mode
  # ============================================================================

  describe "method conditions - interpreted mode" do
    test "method POST condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Method POST",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "POST"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Method-Match" => "post"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test", via: :post, to: &echo_headers/1)
      TestServer.add("/test", via: :get, to: &echo_headers/1)

      # POST should match
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :post,
          body: "test"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-method-match"] == "post"

      # GET should not match
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-method-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "POST"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "method DELETE condition", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Method DELETE",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "DELETE"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Method-Match" => "delete"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/test", via: :delete, to: &echo_headers/1)
      TestServer.add("/test2", via: :get, to: &echo_headers/1)

      # DELETE should match
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :delete
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-method-match"] == "delete"

      # GET should not match
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-method-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "DELETE"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  # ============================================================================
  # Combined Conditions - Interpreted Mode
  # ============================================================================

  describe "combined conditions - interpreted mode" do
    test "multiple conditions with AND logic", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Combined conditions",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "POST"},
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Combined-Match" => "all"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()

      TestServer.add("/api/users", via: :post, to: &echo_headers/1)
      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :post, to: &echo_headers/1)

      # All conditions met: POST + /api/
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/users"),
          method: :post,
          body: "{\"name\":\"test\"}"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-combined-match"] == "all"

      # Wrong method: GET + /api/
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/users"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-combined-match"] == nil

      # Wrong path: POST + /other/
      {response3, test_id3} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/other/path"),
          method: :post,
          body: "test"
        )

      body3 = Jason.decode!(response3.body)
      assert body3["x-combined-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "POST"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)
      assert exchange3 != nil
      assert exchange3.status_code == 200

      assert exchange3.method == "POST"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  # ============================================================================
  # Compiled Mode Tests
  # ============================================================================

  describe "path conditions - compiled mode" do
    test "path equals condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled path equals",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "equals", "pattern" => "/api/compiled"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Match" => "path-equals"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()
      compile_and_activate_pipelines(tenant.id)

      TestServer.add("/api/compiled", via: :get, to: &echo_headers/1)
      TestServer.add("/api/other", via: :get, to: &echo_headers/1)

      # Should match
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/compiled"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "path-equals"

      # Should not match
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/other"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "path starts_with condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled starts_with",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/v2/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Match" => "v2-api"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()
      compile_and_activate_pipelines(tenant.id)

      TestServer.add("/v2/users", via: :get, to: &echo_headers/1)
      TestServer.add("/v1/users", via: :get, to: &echo_headers/1)

      # Should match v2
      {response1, test_id1} = SystemTestHelper.make_proxy_request(to: test_server_url("/v2/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "v2-api"

      # Should not match v1
      {response2, test_id2} = SystemTestHelper.make_proxy_request(to: test_server_url("/v1/users"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "GET"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "method conditions - compiled mode" do
    test "method condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled method",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "PUT"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Match" => "put-method"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()
      compile_and_activate_pipelines(tenant.id)

      TestServer.add("/test", via: :put, to: &echo_headers/1)
      TestServer.add("/test2", via: :get, to: &echo_headers/1)

      # PUT should match
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :put,
          body: "data"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "put-method"

      # GET should not match
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "PUT"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end
  end

  describe "combined conditions - compiled mode" do
    test "combined conditions work in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, pipeline} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled combined",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "method", "operator" => "equals", "value" => "PATCH"},
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Match" => "patch-api"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()
      compile_and_activate_pipelines(tenant.id)

      TestServer.add("/api/resource", via: :patch, to: &echo_headers/1)
      TestServer.add("/api/resource2", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :patch, to: &echo_headers/1)

      # Both conditions met
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/resource"),
          method: :patch,
          body: "data"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "patch-api"

      # Wrong method
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/resource2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      # Wrong path
      {response3, test_id3} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/other/path"),
          method: :patch,
          body: "data"
        )

      body3 = Jason.decode!(response3.body)
      assert body3["x-compiled-match"] == nil

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200

      assert exchange1.method == "PATCH"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200

      assert exchange2.method == "GET"

      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)
      assert exchange3 != nil
      assert exchange3.status_code == 200

      assert exchange3.method == "PATCH"

      delete_pipeline(tenant.id, pipeline.id, api_key)
    end

    test "cascade pipelines work in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create two pipelines with continue flag
      {:ok, pipeline1} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled cascade 1",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Cascade-1" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, pipeline2} =
        create_pipeline(
          tenant.id,
          %{
            name: "Test: Compiled cascade 2",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Cascade-2" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_pipeline_propagation()
      compile_and_activate_pipelines(tenant.id)

      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          cascade1 = Plug.Conn.get_req_header(conn, "x-cascade-1")
          cascade2 = Plug.Conn.get_req_header(conn, "x-cascade-2")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "cascade1" => List.first(cascade1),
              "cascade2" => List.first(cascade2)
            })
          )
        end
      )

      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/test"))
      body = Jason.decode!(response.body)

      # Both pipelines should be applied due to cascade
      assert body["cascade1"] == "applied"
      assert body["cascade2"] == "applied"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200

      assert exchange.method == "GET"

      delete_pipeline(tenant.id, pipeline1.id, api_key)
      delete_pipeline(tenant.id, pipeline2.id, api_key)
    end
  end

  # ============================================================================
  # Helper Functions
  # ============================================================================

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp create_pipeline(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    attrs_with_tenant = attrs |> SystemTestHelper.with_steps() |> Map.put(:tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{
          type: "pipeline",
          attributes: attrs_with_tenant
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        pipeline_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: pipeline_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create pipeline: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create pipeline: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to delete pipeline #{pipeline_id}: status=#{status}, body=#{inspect(body)}"
        )

        {:error, body}

      {:error, error} ->
        Logger.warning("Failed to delete pipeline #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        pipelines = get_in(body, ["data"]) || []
        {:ok, pipelines}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp cleanup_all_test_pipelines(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, pipelines} ->
        pipelines
        |> Enum.filter(fn pipeline ->
          name = get_in(pipeline, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn pipeline ->
          delete_pipeline(tenant_id, pipeline["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp cleanup_all_pipelines(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, pipelines} ->
        Enum.each(pipelines, fn pipeline ->
          delete_pipeline(tenant_id, pipeline["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp test_server_url(path) do
    TestServer.url(path)
  end

  defp wait_for_pipeline_propagation do
    Process.sleep(500)
  end

  defp echo_headers(conn) do
    headers_map =
      conn.req_headers
      |> Enum.into(%{})

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(headers_map))
  end

  # Compilation helpers

  defp compile_and_activate_pipelines(tenant_id) do
    case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
      {:ok, %{"version" => version, "mode" => mode}} ->
        Logger.debug("Compiled pipelines for tenant #{tenant_id}, mode: #{mode}, version: #{version}")
        Process.sleep(300)
        :ok

      {:error, reason} ->
        Logger.error("Failed to compile pipelines for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
