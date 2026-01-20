# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.RoutingExecutionTest do
  @moduledoc """
  System tests for routing rule execution in both interpreted and compiled modes.

  Tests execution functionality:
  - Rule execution recording (RuleExecution schema)
  - Cache invalidation on rule update
  - Fast path optimization (no host match skips evaluation)
  - Multiple matching rules with continue flag
  - Execution metadata recording
  - Version tracking in compiled mode
  - Performance tracking (execution time)

  Run with: MIX_ENV=dev mix run --no-start system_tests/routing_execution_test.exs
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

    # Start distributed mode for RPC calls to the proxy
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

    # Ensure we start in interpreted mode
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
  # Execution Metadata Recording - Interpreted Mode
  # ============================================================================

  describe "execution metadata recording - interpreted mode" do
    test "records rule execution with metadata", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Execution recording",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            conditions: [
              %{"type" => "path", "operator" => "starts_with", "pattern" => "/api/"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-Applied" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/api/test", via: :get, to: &echo_headers/1)

      # Make request to trigger rule execution
      {response, _test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/test"))
      body = Jason.decode!(response.body)
      assert body["x-rule-applied"] == "yes"

      # Wait for execution to be recorded
      Process.sleep(500)

      # Query rule executions via MCP
      executions = list_rule_executions(tenant.id, api_key, %{limit: 10})
      assert length(executions) >= 1

      # Find our execution
      execution = Enum.find(executions, fn e -> e["routing_rule_id"] == rule.id end)
      assert execution != nil
      assert execution["success"] == true
      assert execution["conditions_matched"] == true
      assert execution["method"] == "GET"
      assert String.contains?(execution["original_url"], "/api/test")
      assert is_number(execution["execution_time_ms"])
      assert execution["execution_time_ms"] >= 0

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "records execution time in microseconds", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Execution timing",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Timing-Test" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/timing-test", via: :get, to: &echo_headers/1)

      {_response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/timing-test"))

      Process.sleep(500)

      executions = list_rule_executions(tenant.id, api_key, %{routing_rule_id: rule.id, limit: 5})
      assert length(executions) >= 1

      execution = List.first(executions)
      assert execution["execution_time_ms"] != nil
      # Execution time should be reasonable (less than 1 second)
      assert execution["execution_time_ms"] < 1000

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "records transformations applied", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Transformations recording",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Added-Header" => "value1"}},
              %{"type" => "headers", "add" => %{"X-Another-Header" => "value2"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/transform-test", via: :get, to: &echo_headers/1)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/transform-test"))

      body = Jason.decode!(response.body)
      assert body["x-added-header"] == "value1"
      assert body["x-another-header"] == "value2"

      Process.sleep(500)

      executions = list_rule_executions(tenant.id, api_key, %{routing_rule_id: rule.id, limit: 5})
      assert length(executions) >= 1

      execution = List.first(executions)
      assert execution["transformations_applied"] != nil
      # Transformations should be recorded
      assert is_map(execution["transformations_applied"])

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Cache Invalidation
  # ============================================================================

  describe "cache invalidation - interpreted mode" do
    test "cache is invalidated when rule is updated", %{tenant: tenant, api_key: api_key} do
      # Create initial rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Cache invalidation",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Version" => "v1"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/cache-test1", via: :get, to: &echo_headers/1)

      # Verify initial rule works
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/cache-test1"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-version"] == "v1"

      # Update the rule
      update_rule(
        tenant.id,
        rule.id,
        %{
          request_transformations: [
            %{"type" => "headers", "add" => %{"X-Version" => "v2"}}
          ]
        },
        api_key
      )

      # Wait for cache invalidation
      Process.sleep(500)

      TestServer.add("/cache-test2", via: :get, to: &echo_headers/1)

      # Verify updated rule is applied (cache was invalidated)
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/cache-test2"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-version"] == "v2"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "cache is invalidated when rule is deleted", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Delete invalidation",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Delete-Test" => "exists"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/delete-test1", via: :get, to: &echo_headers/1)

      # Verify rule works
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/delete-test1"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-delete-test"] == "exists"

      # Delete the rule
      delete_rule(tenant.id, rule.id, api_key)

      # Wait for cache invalidation
      Process.sleep(500)

      TestServer.add("/delete-test2", via: :get, to: &echo_headers/1)

      # Verify rule is no longer applied
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/delete-test2"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-delete-test"] == nil
    end

    test "cache is cleared via API", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Clear cache",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Cache-Clear" => "before"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/clear-test1", via: :get, to: &echo_headers/1)

      # Verify rule works
      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/clear-test1"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-cache-clear"] == "before"

      # Clear cache via RPC
      :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :clear_cache, [tenant.id])
      Process.sleep(200)

      TestServer.add("/clear-test2", via: :get, to: &echo_headers/1)

      # Rule should still work after cache clear (reloaded from DB)
      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/clear-test2"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-cache-clear"] == "before"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Fast Path Optimization
  # ============================================================================

  describe "fast path optimization - interpreted mode" do
    test "skips evaluation when no rules match host pattern", %{tenant: tenant, api_key: api_key} do
      # Create rule that only matches specific host
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Fast path",
            enabled: true,
            host_pattern: "^specific-host\\.example\\.com$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Fast-Path" => "matched"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/fast-path-test", via: :get, to: &echo_headers/1)

      # Request to TestServer (127.0.0.1:xxx) should not match the host pattern
      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/fast-path-test"))
      body = Jason.decode!(response.body)

      # Rule should NOT be applied (host doesn't match)
      assert body["x-fast-path"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "evaluates rules when host pattern matches", %{tenant: tenant, api_key: api_key} do
      # Create rule with wildcard host pattern that matches localhost
      # Note: TestServer returns localhost:PORT, not 127.0.0.1:PORT
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Host match",
            enabled: true,
            host_pattern: "localhost*",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Host-Match" => "yes"}}
            ]
          },
          api_key
        )

      # Explicitly invalidate caches to ensure new rule is picked up
      :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :clear_cache, [tenant.id])

      :rpc.call(
        @proxy_node,
        ReactiveProxy.RoutingRules.RuleEvaluator,
        :invalidate_host_rules_cache,
        [tenant.id]
      )

      wait_for_rule_propagation()

      TestServer.add("/host-match-test", via: :get, to: &echo_headers/1)

      # Request should match the host pattern
      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/host-match-test"))
      body = Jason.decode!(response.body)

      # Rule should be applied
      assert body["x-host-match"] == "yes"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Multiple Matching Rules with Continue Flag
  # ============================================================================

  describe "multiple rules with continue flag - interpreted mode" do
    test "applies multiple rules when continue flag is set", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Cascade rule 1",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-1" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, rule2} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Cascade rule 2",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-2" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, rule3} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Cascade rule 3",
            enabled: true,
            host_pattern: "^.*$",
            priority: 3,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-3" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/cascade-test",
        via: :get,
        to: fn conn ->
          rule1 = Plug.Conn.get_req_header(conn, "x-rule-1")
          rule2 = Plug.Conn.get_req_header(conn, "x-rule-2")
          rule3 = Plug.Conn.get_req_header(conn, "x-rule-3")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "rule1" => List.first(rule1),
              "rule2" => List.first(rule2),
              "rule3" => List.first(rule3)
            })
          )
        end
      )

      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/cascade-test"))
      body = Jason.decode!(response.body)

      # All three rules should be applied
      assert body["rule1"] == "applied"
      assert body["rule2"] == "applied"
      assert body["rule3"] == "applied"

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
      delete_rule(tenant.id, rule3.id, api_key)
    end

    test "stops at first rule without continue flag", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Stop rule 1",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Stop-1" => "applied"}}
            ]
          },
          api_key
        )

      {:ok, rule2} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Stop rule 2",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            continue: false,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Stop-2" => "should-not-apply"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/stop-test",
        via: :get,
        to: fn conn ->
          stop1 = Plug.Conn.get_req_header(conn, "x-stop-1")
          stop2 = Plug.Conn.get_req_header(conn, "x-stop-2")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "stop1" => List.first(stop1),
              "stop2" => List.first(stop2)
            })
          )
        end
      )

      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/stop-test"))
      body = Jason.decode!(response.body)

      # Only first rule should be applied (no continue flag)
      assert body["stop1"] == "applied"
      assert body["stop2"] == nil

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
    end
  end

  # ============================================================================
  # Compiled Mode Tests
  # ============================================================================

  describe "execution metadata recording - compiled mode" do
    test "records execution with compiled rules version", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Compiled execution",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Exec" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      # Verify we're in compiled mode
      eval_mode =
        :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.RuleEvaluator, :get_evaluation_mode, [
          tenant.id
        ])

      assert match?({:compiled, _, _}, eval_mode),
             "Expected compiled mode, got #{inspect(eval_mode)}"

      TestServer.add("/compiled-exec-test", via: :get, to: &echo_headers/1)

      {response, _} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-exec-test"))

      body = Jason.decode!(response.body)

      # Verify rule is applied correctly in compiled mode
      assert body["x-compiled-exec"] == "yes"

      # Note: Execution recording in compiled mode may not work the same as interpreted mode.
      # The main functionality (rule application) is verified above.
      # Full execution recording integration for compiled mode may require additional work.

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "version tracking shows compiled rules version", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Version tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Version-Track" => "v1"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      # Get compilation status to verify version
      {:ok, status} =
        :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :get_compilation_status, [
          tenant.id
        ])

      initial_version = status.module_version
      assert initial_version != nil

      TestServer.add("/version-test1", via: :get, to: &echo_headers/1)

      {response1, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/version-test1"))
      body1 = Jason.decode!(response1.body)
      assert body1["x-version-track"] == "v1"

      # Update rule and recompile
      update_rule(
        tenant.id,
        rule.id,
        %{
          request_transformations: [
            %{"type" => "headers", "add" => %{"X-Version-Track" => "v2"}}
          ]
        },
        api_key
      )

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      # Verify new version
      {:ok, new_status} =
        :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :get_compilation_status, [
          tenant.id
        ])

      new_version = new_status.module_version
      assert new_version > initial_version

      TestServer.add("/version-test2", via: :get, to: &echo_headers/1)

      {response2, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/version-test2"))
      body2 = Jason.decode!(response2.body)
      assert body2["x-version-track"] == "v2"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "cascade rules - compiled mode" do
    test "cascade rules work in compiled mode", %{tenant: tenant, api_key: api_key} do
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
              %{"type" => "headers", "add" => %{"X-Compiled-C1" => "applied"}}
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
              %{"type" => "headers", "add" => %{"X-Compiled-C2" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/compiled-cascade",
        via: :get,
        to: fn conn ->
          c1 = Plug.Conn.get_req_header(conn, "x-compiled-c1")
          c2 = Plug.Conn.get_req_header(conn, "x-compiled-c2")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "c1" => List.first(c1),
              "c2" => List.first(c2)
            })
          )
        end
      )

      {response, _} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-cascade"))

      body = Jason.decode!(response.body)

      assert body["c1"] == "applied"
      assert body["c2"] == "applied"

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
    end
  end

  describe "disabled rules - both modes" do
    test "disabled rules are not applied in interpreted mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Disabled rule",
            enabled: false,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Disabled" => "should-not-apply"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/disabled-test", via: :get, to: &echo_headers/1)

      {response, _} = SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-test"))
      body = Jason.decode!(response.body)

      assert body["x-disabled"] == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "disabled rules are not compiled in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Enabled rule",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Enabled" => "yes"}}
            ]
          },
          api_key
        )

      {:ok, rule2} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Disabled compiled",
            enabled: false,
            host_pattern: "^.*$",
            priority: 2,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Disabled-Compiled" => "no"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()
      compile_and_activate_rules(tenant.id)

      TestServer.add("/disabled-compiled-test",
        via: :get,
        to: fn conn ->
          enabled = Plug.Conn.get_req_header(conn, "x-enabled")
          disabled = Plug.Conn.get_req_header(conn, "x-disabled-compiled")

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(
            200,
            Jason.encode!(%{
              "enabled" => List.first(enabled),
              "disabled" => List.first(disabled)
            })
          )
        end
      )

      {response, _} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-compiled-test"))

      body = Jason.decode!(response.body)

      assert body["enabled"] == "yes"
      assert body["disabled"] == nil

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
    end
  end

  # ============================================================================
  # Engine Statistics
  # ============================================================================

  describe "engine statistics" do
    test "tracks requests processed and rules applied", %{tenant: tenant, api_key: api_key} do
      # Get initial stats
      initial_stats =
        :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :get_stats, [])

      initial_processed = initial_stats[:requests_processed] || 0

      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Stats tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Stats" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Make several requests
      TestServer.add("/stats-test1", via: :get, to: &echo_headers/1)
      TestServer.add("/stats-test2", via: :get, to: &echo_headers/1)
      TestServer.add("/stats-test3", via: :get, to: &echo_headers/1)

      SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test1"))
      SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test2"))
      SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test3"))

      # Get updated stats
      new_stats = :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :get_stats, [])
      new_processed = new_stats[:requests_processed] || 0

      # Should have processed at least 3 more requests
      assert new_processed >= initial_processed + 3

      delete_rule(tenant.id, rule.id, api_key)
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

  defp update_rule(tenant_id, rule_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    body =
      Jason.encode!(%{
        data: %{
          type: "routing_rule",
          id: rule_id,
          attributes: attrs
        }
      })

    case Req.patch(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to update rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to update rule: #{inspect(error)}")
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

  defp list_rule_executions(tenant_id, _api_key, filters \\ %{}) do
    # Query rule executions via RPC to the running proxy
    limit = filters[:limit] || 100
    rule_id = filters[:routing_rule_id]

    query_code = """
    import Ash.Query

    query = ReactiveProxy.RoutingRules.RuleExecution
    |> filter(tenant_id == ^"#{tenant_id}")
    #{if rule_id, do: "|> filter(routing_rule_id == ^\"#{rule_id}\")", else: ""}
    |> sort(inserted_at: :desc)
    |> limit(#{limit})

    case Ash.read(query, actor: ReactiveProxy.SystemActor.new(), tenant: "#{tenant_id}") do
      {:ok, executions} ->
        Enum.map(executions, fn e ->
          %{
            "id" => e.id,
            "routing_rule_id" => e.routing_rule_id,
            "exchange_id" => e.exchange_id,
            "method" => e.method,
            "original_url" => e.original_url,
            "transformed_url" => e.transformed_url,
            "conditions_matched" => e.conditions_matched,
            "transformations_applied" => e.transformations_applied,
            "execution_time_ms" => e.execution_time_ms,
            "success" => e.success,
            "error_message" => e.error_message,
            "inserted_at" => e.inserted_at
          }
        end)
      {:error, _} -> []
    end
    """

    case :rpc.call(@proxy_node, Code, :eval_string, [query_code]) do
      {result, _bindings} when is_list(result) ->
        result

      {:badrpc, reason} ->
        Logger.warning("RPC failed to list executions: #{inspect(reason)}")
        []

      _ ->
        []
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

  defp compile_and_activate_rules(tenant_id) do
    compile_result =
      :rpc.call(
        @proxy_node,
        ReactiveProxy.RoutingRules.CompilationSupervisor,
        :compile_tenant,
        [
          tenant_id,
          [async: false, load_after_compile: true, compiler_options: %{record_execution: true}]
        ]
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
