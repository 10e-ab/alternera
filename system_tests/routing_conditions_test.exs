# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.RoutingConditionsTest do
  @moduledoc """
  System tests for routing rule conditions in both interpreted and compiled modes.

  Tests condition types:
  - path (equals, starts_with, contains, regex)
  - method (equals)
  - scheme (protocol matching)

  Tests both evaluation modes:
  - Interpreted mode: rules evaluated at runtime via RoutingRuleMatcher
  - Compiled mode: rules compiled to optimized Elixir modules

  Run with: MIX_ENV=dev mix run --no-start system_tests/routing_conditions_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"
  @proxy_node :"reactive_proxy@127.0.0.1"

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

    # Start distributed mode for RPC calls to the proxy (needed for compiled mode tests)
    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    cleanup_all_test_rules(tenant.id, api_key)

    # Ensure we start in interpreted mode (not compiled from previous tests)
    :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
      tenant.id,
      nil
    ])

    :rpc.call(
      @proxy_node,
      ReactiveProxy.RoutingRules.RuleEvaluator,
      :invalidate_eval_mode_cache,
      [tenant.id]
    )

    :rpc.call(
      @proxy_node,
      ReactiveProxy.RoutingRules.RuleEvaluator,
      :invalidate_host_rules_cache,
      [tenant.id]
    )

    :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :clear_cache, [tenant.id])

    on_exit(fn ->
      cleanup_all_test_rules(tenant.id, api_key)
      # Reset to interpreted mode after test
      :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
        tenant.id,
        nil
      ])

      :rpc.call(
        @proxy_node,
        ReactiveProxy.RoutingRules.RuleEvaluator,
        :invalidate_eval_mode_cache,
        [tenant.id]
      )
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
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/users/123", via: :get, to: &echo_headers/1)

      # Exact match
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "exact"

      # Should not match different path
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users/123"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "path starts_with condition", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :get, to: &echo_headers/1)

      # Should match
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "prefix"

      # Should not match
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/other/path"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "path contains condition", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/api/admin/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/public", via: :get, to: &echo_headers/1)

      # Should match
      {response1, _} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/api/admin/users"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "contains"

      # Should not match
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/public"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "path regex condition", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/api/v1/users", via: :get, to: &echo_headers/1)
      TestServer.add("/api/v2/posts", via: :get, to: &echo_headers/1)
      TestServer.add("/api/old/data", via: :get, to: &echo_headers/1)

      # Should match v1
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/v1/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-path-match"] == "regex"

      # Should match v2
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/v2/posts"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-path-match"] == "regex"

      # Should not match old
      {response3, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/old/data"))
      body3 = Jason.decode!(response3.body)
      assert body3["x-path-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Method Conditions - Interpreted Mode
  # ============================================================================

  describe "method conditions - interpreted mode" do
    test "method POST condition", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/test", via: :post, to: &echo_headers/1)
      TestServer.add("/test", via: :get, to: &echo_headers/1)

      # POST should match
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :post,
          body: "test"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-method-match"] == "post"

      # GET should not match
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-method-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "method DELETE condition", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/test", via: :delete, to: &echo_headers/1)
      TestServer.add("/test2", via: :get, to: &echo_headers/1)

      # DELETE should match
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :delete
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-method-match"] == "delete"

      # GET should not match
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-method-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Combined Conditions - Interpreted Mode
  # ============================================================================

  describe "combined conditions - interpreted mode" do
    test "multiple conditions with AND logic", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()

      TestServer.add("/api/users", via: :post, to: &echo_headers/1)
      TestServer.add("/api/users", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :post, to: &echo_headers/1)

      # All conditions met: POST + /api/
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/users"),
          method: :post,
          body: "{\"name\":\"test\"}"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-combined-match"] == "all"

      # Wrong method: GET + /api/
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/users"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-combined-match"] == nil

      # Wrong path: POST + /other/
      {response3, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/other/path"),
          method: :post,
          body: "test"
        )

      body3 = Jason.decode!(response3.body)
      assert body3["x-combined-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Compiled Mode Tests
  # ============================================================================

  describe "path conditions - compiled mode" do
    test "path equals condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/api/compiled", via: :get, to: &echo_headers/1)
      TestServer.add("/api/other", via: :get, to: &echo_headers/1)

      # Should match
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/compiled"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "path-equals"

      # Should not match
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/other"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "path starts_with condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/v2/users", via: :get, to: &echo_headers/1)
      TestServer.add("/v1/users", via: :get, to: &echo_headers/1)

      # Should match v2
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/v2/users"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "v2-api"

      # Should not match v1
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/v1/users"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "method conditions - compiled mode" do
    test "method condition works in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/test", via: :put, to: &echo_headers/1)
      TestServer.add("/test2", via: :get, to: &echo_headers/1)

      # PUT should match
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test"),
          method: :put,
          body: "data"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "put-method"

      # GET should not match
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/test2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "combined conditions - compiled mode" do
    test "combined conditions work in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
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

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/api/resource", via: :patch, to: &echo_headers/1)
      TestServer.add("/api/resource2", via: :get, to: &echo_headers/1)
      TestServer.add("/other/path", via: :patch, to: &echo_headers/1)

      # Both conditions met
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/resource"),
          method: :patch,
          body: "data"
        )

      body1 = Jason.decode!(response1.body)
      assert body1["x-compiled-match"] == "patch-api"

      # Wrong method
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/api/resource2"),
          method: :get
        )

      body2 = Jason.decode!(response2.body)
      assert body2["x-compiled-match"] == nil

      # Wrong path
      {response3, _} =
        SystemTestHelper.make_proxy_request(
          to: test_server_url("/other/path"),
          method: :patch,
          body: "data"
        )

      body3 = Jason.decode!(response3.body)
      assert body3["x-compiled-match"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "cascade rules work in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create two rules with continue flag
      {:ok, rule1} =
        create_rule(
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

      {:ok, rule2} =
        create_rule(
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

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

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

      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/test"))
      body = Jason.decode!(response.body)

      # Both rules should be applied due to cascade
      assert body["cascade1"] == "applied"
      assert body["cascade2"] == "applied"

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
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

  defp create_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    body =
      Jason.encode!(%{
        data: %{
          type: "routing_rule",
          attributes: attrs_with_tenant
        }
      })

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        rule_id = get_in(response_body, ["data", "id"])
        {:ok, %{id: rule_id}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to delete rule #{rule_id}: status=#{status}, body=#{inspect(body)}"
        )

        {:error, body}

      {:error, error} ->
        Logger.warning("Failed to delete rule #{rule_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        rules = get_in(body, ["data"]) || []
        {:ok, rules}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, body: body}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp cleanup_all_test_rules(tenant_id, api_key) do
    case list_rules(tenant_id, api_key) do
      {:ok, rules} ->
        rules
        |> Enum.filter(fn rule ->
          name = get_in(rule, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn rule ->
          delete_rule(tenant_id, rule["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp cleanup_all_rules(tenant_id, api_key) do
    case list_rules(tenant_id, api_key) do
      {:ok, rules} ->
        Enum.each(rules, fn rule ->
          delete_rule(tenant_id, rule["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp test_server_url(path) do
    TestServer.url(path)
  end

  defp wait_for_rule_propagation do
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

  defp compile_and_activate_rules(tenant_id) do
    compile_result =
      :rpc.call(
        @proxy_node,
        ReactiveProxy.RoutingRules.CompilationSupervisor,
        :compile_tenant,
        [tenant_id, [async: false, load_after_compile: true]]
      )

    case compile_result do
      :ok ->
        {:ok, status} =
          :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :get_compilation_status, [
            tenant_id
          ])

        version = status.module_version

        case :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
               tenant_id,
               version
             ]) do
          {:ok, _} ->
            :rpc.call(
              @proxy_node,
              ReactiveProxy.RoutingRules.RuleEvaluator,
              :invalidate_eval_mode_cache,
              [tenant_id]
            )

            :rpc.call(
              @proxy_node,
              ReactiveProxy.RoutingRules.RuleEvaluator,
              :invalidate_host_rules_cache,
              [tenant_id]
            )

            mode =
              :rpc.call(
                @proxy_node,
                ReactiveProxy.RoutingRules.RuleEvaluator,
                :get_evaluation_mode,
                [tenant_id]
              )

            Logger.debug("Compiled rules for tenant #{tenant_id}, mode: #{inspect(mode)}")

            Process.sleep(300)
            :ok

          {:error, reason} ->
            Logger.error("Failed to set active version: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("Failed to compile rules for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}

      {:badrpc, reason} ->
        Logger.error("RPC failed when compiling rules: #{inspect(reason)}")
        {:error, reason}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
exit({:shutdown, min(failures, 1)})
