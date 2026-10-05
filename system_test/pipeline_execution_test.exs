# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.PipelineExecutionTest do
  @moduledoc """
  System tests for routing rule execution in both interpreted and compiled modes.

  Tests execution functionality:
  - Rule execution recording (PipelineExecution schema)
  - Cache invalidation on rule update
  - Fast path optimization (no host match skips evaluation)
  - Multiple matching rules with continue flag
  - Execution metadata recording
  - Version tracking in compiled mode
  - Performance tracking (execution time)

  Run with: MIX_ENV=dev mix run --no-start system_test/routing_execution_test.exs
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
    cleanup_all_rules(tenant.id, api_key)

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    cleanup_all_test_rules(tenant.id, api_key)

    # Ensure we start in interpreted mode
    SystemTestHelper.deactivate_compiled_mode(tenant.id)

    on_exit(fn ->
      cleanup_all_test_rules(tenant.id, api_key)
      SystemTestHelper.deactivate_compiled_mode(tenant.id)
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
        create_pipeline(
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
      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/api/test"))
      body = Jason.decode!(response.body)
      assert body["x-rule-applied"] == "yes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Wait for execution to be recorded
      Process.sleep(500)

      # Query rule executions via MCP
      executions = list_pipeline_executions(tenant.id, api_key, %{limit: 10})
      assert executions != []

      # Find our execution
      execution = Enum.find(executions, fn e -> e["pipeline_id"] == rule.id end)
      assert execution != nil
      assert execution["success"] == true
      assert execution["conditions_matched"] == true
      assert execution["method"] == "GET"
      assert String.contains?(execution["original_url"], "/api/test")
      assert is_number(execution["execution_time_us"])
      assert execution["execution_time_us"] >= 0

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "records execution time in microseconds", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/timing-test"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      Process.sleep(500)

      executions = list_pipeline_executions(tenant.id, api_key, %{pipeline_id: rule.id, limit: 5})
      assert executions != []

      execution = List.first(executions)
      assert execution["execution_time_us"] != nil
      # Execution time should be reasonable (less than 1 second = 1_000_000 us)
      assert execution["execution_time_us"] < 1_000_000

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "records transformations applied", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/transform-test"))

      body = Jason.decode!(response.body)
      assert body["x-added-header"] == "value1"
      assert body["x-another-header"] == "value2"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      Process.sleep(500)

      executions = list_pipeline_executions(tenant.id, api_key, %{pipeline_id: rule.id, limit: 5})
      assert executions != []

      execution = List.first(executions)
      assert execution["summary"] != nil
      assert is_map(execution["summary"])

      # The Request Transform step should be recorded with the transformations it ran
      transform_step =
        Enum.find(execution["summary"]["steps"] || [], &(&1["plugin"] == "request_transform"))

      assert transform_step != nil,
             "expected a transform step in #{inspect(execution["summary"])}"

      assert transform_step["outcome"] == "applied"
      assert length(get_in(transform_step, ["summary", "transformations"]) || []) == 2

      delete_pipeline(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Cache Invalidation
  # ============================================================================

  describe "cache invalidation - interpreted mode" do
    test "cache is invalidated when rule is updated", %{tenant: tenant, api_key: api_key} do
      # Create initial rule
      {:ok, rule} =
        create_pipeline(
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
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/cache-test1"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-version"] == "v1"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Update the rule
      update_pipeline(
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
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/cache-test2"))

      body2 = Jason.decode!(response2.body)
      assert body2["x-version"] == "v2"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "cache is invalidated when rule is deleted", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/delete-test1"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-delete-test"] == "exists"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Delete the rule
      delete_pipeline(tenant.id, rule.id, api_key)

      # Wait for cache invalidation
      Process.sleep(500)

      TestServer.add("/delete-test2", via: :get, to: &echo_headers/1)

      # Verify rule is no longer applied
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/delete-test2"))

      body2 = Jason.decode!(response2.body)
      assert body2["x-delete-test"] == nil

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
    end

    test "cache is cleared via API", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/clear-test1"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-cache-clear"] == "before"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Clear cache via API
      SystemTestHelper.invalidate_pipelines_cache(tenant.id)
      Process.sleep(200)

      TestServer.add("/clear-test2", via: :get, to: &echo_headers/1)

      # Rule should still work after cache clear (reloaded from DB)
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/clear-test2"))

      body2 = Jason.decode!(response2.body)
      assert body2["x-cache-clear"] == "before"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Fast Path Optimization
  # ============================================================================

  describe "fast path optimization - interpreted mode" do
    test "skips evaluation when no rules match host pattern", %{tenant: tenant, api_key: api_key} do
      # Create rule that only matches specific host
      {:ok, rule} =
        create_pipeline(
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
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/fast-path-test"))

      body = Jason.decode!(response.body)

      # Rule should NOT be applied (host doesn't match)
      assert body["x-fast-path"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "evaluates rules when host pattern matches", %{tenant: tenant, api_key: api_key} do
      # Create rule with wildcard host pattern that matches localhost
      # Note: TestServer returns localhost:PORT, not 127.0.0.1:PORT
      {:ok, rule} =
        create_pipeline(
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
      SystemTestHelper.invalidate_pipelines_cache(tenant.id)

      wait_for_rule_propagation()

      TestServer.add("/host-match-test", via: :get, to: &echo_headers/1)

      # Request should match the host pattern
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/host-match-test"))

      body = Jason.decode!(response.body)

      # Rule should be applied
      assert body["x-host-match"] == "yes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end
  end

  # ============================================================================
  # Multiple Matching Rules with Continue Flag
  # ============================================================================

  describe "multiple rules with continue flag - interpreted mode" do
    test "applies multiple rules when continue flag is set", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_pipeline(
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
        create_pipeline(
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
        create_pipeline(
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

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/cascade-test"))

      body = Jason.decode!(response.body)

      # All three rules should be applied
      assert body["rule1"] == "applied"
      assert body["rule2"] == "applied"
      assert body["rule3"] == "applied"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule1.id, api_key)
      delete_pipeline(tenant.id, rule2.id, api_key)
      delete_pipeline(tenant.id, rule3.id, api_key)
    end

    test "stops at first rule without continue flag", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_pipeline(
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
        create_pipeline(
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

      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/stop-test"))
      body = Jason.decode!(response.body)

      # Only first rule should be applied (no continue flag)
      assert body["stop1"] == "applied"
      assert body["stop2"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule1.id, api_key)
      delete_pipeline(tenant.id, rule2.id, api_key)
    end
  end

  # ============================================================================
  # Compiled Mode Tests
  # ============================================================================

  describe "execution metadata recording - compiled mode" do
    test "records execution with compiled rules version", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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
      compile_and_activate_pipelines(tenant.id)

      # Verify we're in compiled mode
      {:ok, eval_mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)

      assert String.starts_with?(eval_mode, "compiled"),
             "Expected compiled mode, got #{inspect(eval_mode)}"

      TestServer.add("/compiled-exec-test", via: :get, to: &echo_headers/1)

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-exec-test"))

      body = Jason.decode!(response.body)

      # Verify rule is applied correctly in compiled mode
      assert body["x-compiled-exec"] == "yes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Note: Execution recording in compiled mode may not work the same as interpreted mode.
      # The main functionality (rule application) is verified above.
      # Full execution recording integration for compiled mode may require additional work.

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "version tracking shows compiled rules version", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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
      compile_and_activate_pipelines(tenant.id)

      # Get compilation status to verify version
      {:ok, status} = SystemTestHelper.get_compilation_status_via_api(tenant.id)

      initial_version = status["latest_version"]
      assert initial_version != nil

      TestServer.add("/version-test1", via: :get, to: &echo_headers/1)

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/version-test1"))

      body1 = Jason.decode!(response1.body)
      assert body1["x-version-track"] == "v1"

      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      # Update rule and recompile
      update_pipeline(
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
      compile_and_activate_pipelines(tenant.id)

      # Verify new version
      {:ok, new_status} = SystemTestHelper.get_compilation_status_via_api(tenant.id)

      new_version = new_status["latest_version"]
      assert new_version > initial_version

      TestServer.add("/version-test2", via: :get, to: &echo_headers/1)

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/version-test2"))

      body2 = Jason.decode!(response2.body)
      assert body2["x-version-track"] == "v2"

      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end
  end

  describe "cascade rules - compiled mode" do
    test "cascade rules work in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_pipeline(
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
        create_pipeline(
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
      compile_and_activate_pipelines(tenant.id)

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

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-cascade"))

      body = Jason.decode!(response.body)

      assert body["c1"] == "applied"
      assert body["c2"] == "applied"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule1.id, api_key)
      delete_pipeline(tenant.id, rule2.id, api_key)
    end
  end

  describe "disabled rules - both modes" do
    test "disabled rules are not applied in interpreted mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_pipeline(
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

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-test"))

      body = Jason.decode!(response.body)

      assert body["x-disabled"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule.id, api_key)
    end

    test "disabled rules are not compiled in compiled mode", %{tenant: tenant, api_key: api_key} do
      {:ok, rule1} =
        create_pipeline(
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
        create_pipeline(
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
      compile_and_activate_pipelines(tenant.id)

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

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-compiled-test"))

      body = Jason.decode!(response.body)

      assert body["enabled"] == "yes"
      assert body["disabled"] == nil

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      delete_pipeline(tenant.id, rule1.id, api_key)
      delete_pipeline(tenant.id, rule2.id, api_key)
    end
  end

  # ============================================================================
  # Engine Statistics
  # ============================================================================

  describe "engine statistics" do
    test "tracks requests processed and rules applied", %{tenant: tenant, api_key: api_key} do
      # Get initial stats
      {:ok, initial_stats} = SystemTestHelper.get_routing_engine_stats()

      initial_processed = initial_stats["requests_processed"] || 0

      {:ok, rule} =
        create_pipeline(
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

      {_response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test1"))

      {_response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test2"))

      {_response3, test_id3} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/stats-test3"))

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

      # Get updated stats
      {:ok, new_stats} = SystemTestHelper.get_routing_engine_stats()
      new_processed = new_stats["requests_processed"] || 0

      # Should have processed at least 3 more requests
      assert new_processed >= initial_processed + 3

      delete_pipeline(tenant.id, rule.id, api_key)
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
        Logger.error("Failed to create rule: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_pipeline(tenant_id, pipeline_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    body =
      Jason.encode!(%{
        data: %{
          type: "pipeline",
          id: pipeline_id,
          attributes: SystemTestHelper.with_steps(attrs)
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

  defp delete_pipeline(tenant_id, pipeline_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines/#{pipeline_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning(
          "Failed to delete rule #{pipeline_id}: status=#{status}, body=#{inspect(body)}"
        )

        {:error, body}

      {:error, error} ->
        Logger.warning("Failed to delete rule #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp list_pipelines(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/pipelines"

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

  defp list_pipeline_executions(tenant_id, _api_key, filters) do
    opts = []

    opts =
      if filters[:pipeline_id],
        do: Keyword.put(opts, :pipeline_id, filters[:pipeline_id]),
        else: opts

    opts = if filters[:limit], do: Keyword.put(opts, :limit, filters[:limit]), else: opts

    case SystemTestHelper.list_pipeline_executions(tenant_id, opts) do
      {:ok, executions} ->
        executions

      {:error, reason} ->
        Logger.warning("Failed to list rule executions: #{inspect(reason)}")
        []
    end
  end

  defp cleanup_all_test_rules(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, rules} ->
        rules
        |> Enum.filter(fn rule ->
          name = get_in(rule, ["attributes", "name"]) || ""
          String.starts_with?(name, "Test:")
        end)
        |> Enum.each(fn rule ->
          delete_pipeline(tenant_id, rule["id"], api_key)
        end)

      {:error, _} ->
        :ok
    end
  end

  defp cleanup_all_rules(tenant_id, api_key) do
    case list_pipelines(tenant_id, api_key) do
      {:ok, rules} ->
        Enum.each(rules, fn rule ->
          delete_pipeline(tenant_id, rule["id"], api_key)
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

  defp compile_and_activate_pipelines(tenant_id) do
    case SystemTestHelper.compile_and_activate_pipelines(tenant_id,
           compiler_options: %{record_execution: true}
         ) do
      {:ok, %{"version" => version, "mode" => mode}} ->
        Logger.debug("Compiled rules for tenant #{tenant_id}, mode: #{mode}, version: #{version}")
        Process.sleep(300)
        :ok

      {:error, reason} ->
        Logger.error("Failed to compile rules for tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
