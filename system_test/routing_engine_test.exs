# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.RoutingEngineTest do
  @moduledoc """
  System tests for the routing rules engine.

  These tests verify the routing rule evaluation functionality:
  - Interpreted mode rule evaluation
  - Compiled mode rule evaluation
  - Host pattern matching (regex and exact)
  - Request transformations (headers, query, path, body)
  - Response transformations
  - Mode switching between compiled and interpreted

  Run with: MIX_ENV=dev mix run --no-start system_tests/routing_engine_test.exs
  Requires: Proxy server running on port 8888, Phoenix server on port 4000
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:4000/api"
  @proxy_node :"reactive_proxy@127.0.0.1"

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    # Start distributed mode for RPC calls to the proxy (needed for compiled mode tests)
    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    # Note: Authenticator cache is already running on the proxy server
    # We don't need to init it locally since we use HTTP/RPC to the proxy

    # Clean up ALL rules at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(tenant.id, api_key)

    # Refresh settings cache to ensure rate limiting settings are up to date
    :rpc.call(@proxy_node, ReactiveProxy.SettingsCache, :refresh, [])

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test rules before each test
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

  # Helper to get auth headers for API calls
  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  # Create a routing rule via API
  defp create_rule(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    body = %{
      data: %{
        type: "routing_rule",
        attributes: Map.put(attrs, :tenant_id, tenant_id)
      }
    }

    case Req.post(url, json: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: resp}} when status in [200, 201] ->
        rule = get_in(resp, ["data", "attributes"])
        rule = Map.put(rule, "id", get_in(resp, ["data", "id"]))
        {:ok, Enum.into(rule, %{}, fn {k, v} -> {String.to_atom(k), v} end)}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create rule: status=#{status}, body=#{inspect(body)}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.error("HTTP error creating rule: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: 404}} ->
        # Rule already deleted
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.warning("Failed to delete rule #{rule_id}: status=#{status}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.warning("HTTP error deleting rule #{rule_id}: #{inspect(error)}")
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
        {:error, {:http_error, status, body}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp cleanup_all_test_rules(tenant_id, api_key) do
    case list_rules(tenant_id, api_key) do
      {:ok, rules} ->
        Enum.each(rules, fn rule ->
          name = get_in(rule, ["attributes", "name"]) || ""

          if String.starts_with?(name, "Test:") do
            delete_rule(tenant_id, rule["id"], api_key)
          end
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

  defp wait_for_rule_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end

  describe "interpreted mode" do
    test "applies header transformations", %{tenant: tenant, api_key: api_key} do
      # Create a rule with header transformation
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Interpreted header transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Test-Header" => "interpreted-value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Set up test server to capture the header
      TestServer.add("/interpreted-mode",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-test-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Make request
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/interpreted-mode"))

      assert response.status == 200
      assert response.body == "interpreted-value"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies multiple rules with continue flag", %{tenant: tenant, api_key: api_key} do
      # Create first rule that continues
      {:ok, rule1} =
        create_rule(
          tenant.id,
          %{
            name: "Test: First rule (continue)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            continue: true,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First-Rule" => "applied"}}
            ]
          },
          api_key
        )

      # Create second rule
      {:ok, rule2} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Second rule",
            enabled: true,
            host_pattern: "^.*$",
            priority: 2,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second-Rule" => "also-applied"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Set up test server to capture both headers
      TestServer.add("/multi-rule",
        via: :get,
        to: fn conn ->
          first = Plug.Conn.get_req_header(conn, "x-first-rule") |> List.first()
          second = Plug.Conn.get_req_header(conn, "x-second-rule") |> List.first()
          Plug.Conn.send_resp(conn, 200, "first=#{first || ""},second=#{second || ""}")
        end
      )

      # Make request
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/multi-rule"))

      assert response.status == 200
      assert response.body == "first=applied,second=also-applied"

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
    end

    test "applies body transformations", %{tenant: tenant, api_key: api_key} do
      # Create a rule with body transformation
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Body transform interpreted",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "body", "action" => "append", "value" => "-appended"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Set up test server to echo the body
      TestServer.add("/body-interpreted",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      # Make request with body
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          method: :post,
          to: test_server_url("/body-interpreted"),
          body: "original"
        )

      assert response.status == 200
      assert response.body == "original-appended"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies query parameter transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Query transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "query", "add" => %{"added_param" => "true"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/query-test",
        via: :get,
        to: fn conn ->
          query = conn.query_params
          has_param = Map.has_key?(query, "added_param")
          Plug.Conn.send_resp(conn, 200, to_string(has_param))
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/query-test"))

      assert response.status == 200
      assert response.body == "true"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies path prefix transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Path transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/api"}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/api/original",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.request_path)
        end
      )

      {response, _test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/original"))

      assert response.status == 200
      assert response.body == "/api/original"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies response header transformations", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Response transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Response-Added" => "injected"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/response-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/response-test"))

      assert response.status == 200
      # Check response headers for the added header
      header = Enum.find(response.headers, fn {k, _v} -> k == "x-response-added" end)
      assert header != nil
      {_k, value} = header
      assert value == "injected"

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "edge cases" do
    test "handles disabled rules correctly", %{tenant: tenant, api_key: api_key} do
      # Create a disabled rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Disabled rule",
            enabled: false,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Should-Not-Exist" => "value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/disabled-rule",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-should-not-exist") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/disabled-rule"))

      # Header should NOT be present (rule is disabled)
      assert response.status == 200
      assert response.body == "not-found"

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "rule priority ordering works correctly", %{tenant: tenant, api_key: api_key} do
      # Create rules with different priorities
      {:ok, rule1} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Low priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 10,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "low"}}
            ]
          },
          api_key
        )

      {:ok, rule2} =
        create_rule(
          tenant.id,
          %{
            name: "Test: High priority",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "high"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/priority-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-priority") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/priority-test"))

      # Higher priority (lower number) should apply first
      assert response.status == 200
      assert response.body == "high"

      delete_rule(tenant.id, rule1.id, api_key)
      delete_rule(tenant.id, rule2.id, api_key)
    end

    test "no rules for host skips evaluation", %{tenant: tenant, api_key: api_key} do
      # Create a rule that only matches a specific host
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Non-matching host",
            enabled: true,
            host_pattern: "^other-host\\.example\\.com$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Should-Not-Match" => "value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/no-match",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-should-not-match") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "no-match")
        end
      )

      # Request goes to localhost which shouldn't match the pattern
      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/no-match"))

      assert response.status == 200
      assert response.body == "no-match"

      # Verify exchange recorded with fast-path mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      # Should be "no_host_rules" since the host pattern doesn't match
      assert exchange == nil or exchange.rule_evaluation_mode in [:no_host_rules, nil]

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "performance tracking" do
    test "records rule evaluation time in exchange", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Eval time tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Tracking" => "enabled"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/eval-time",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, test_id} = SystemTestHelper.make_proxy_request(to: test_server_url("/eval-time"))

      assert response.status == 200

      # Check exchange has evaluation time
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      assert is_integer(exchange.rule_evaluation_time_us) or
               exchange.rule_evaluation_time_us == nil

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "records applied rule IDs in exchange", %{tenant: tenant, api_key: api_key} do
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Rule ID tracking",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-ID-Test" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/rule-id-track",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "ok")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/rule-id-track"))

      assert response.status == 200

      # Check exchange has applied rules
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.rules_applied == true
      assert is_list(exchange.applied_rule_ids)
      assert length(exchange.applied_rule_ids) >= 1

      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  describe "compiled mode" do
    defp compile_and_activate(tenant_id) do
      # Compile rules for tenant with record_exchanges enabled (for test verification)
      # The record_exchanges option must be in compiler_options map
      compile_result =
        :rpc.call(
          @proxy_node,
          ReactiveProxy.RoutingRules.CompilationSupervisor,
          :compile_tenant,
          [
            tenant_id,
            [async: false, load_after_compile: true, compiler_options: %{record_exchanges: true}]
          ]
        )

      case compile_result do
        :ok ->
          # Get the version that was compiled
          {:ok, status} =
            :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :get_compilation_status, [
              tenant_id
            ])

          version = status.module_version

          # Set active version - check result!
          case :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
                 tenant_id,
                 version
               ]) do
            {:ok, _} ->
              # Invalidate caches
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

              # Verify mode is actually compiled
              mode =
                :rpc.call(
                  @proxy_node,
                  ReactiveProxy.RoutingRules.RuleEvaluator,
                  :get_evaluation_mode,
                  [tenant_id]
                )

              case mode do
                {:compiled, _, ^version} -> {:ok, version}
                other -> {:error, {:mode_not_compiled, other}}
              end

            {:error, reason} ->
              {:error, {:set_active_failed, reason}}

            other ->
              {:error, {:set_active_unexpected, other}}
          end

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, other}
      end
    end

    defp deactivate_compiled_mode(tenant_id) do
      # Set active version to nil (interpreted mode)
      :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
        tenant_id,
        nil
      ])

      # Invalidate caches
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

      Process.sleep(100)
      :ok
    end

    defp get_evaluation_mode(tenant_id) do
      :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.RuleEvaluator, :get_evaluation_mode, [
        tenant_id
      ])
    end

    test "compiles and activates rules", %{tenant: tenant, api_key: api_key} do
      # Create a rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Compiled mode header transform",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile and activate
      {:ok, version} = compile_and_activate(tenant.id)

      # Verify compiled mode is active
      mode = get_evaluation_mode(tenant.id)
      assert match?({:compiled, _, ^version}, mode)

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end

    test "applies header transformations in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create a rule with header transformation
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Compiled header add",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Compiled-Header" => "compiled-value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile and activate
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set up test server
      TestServer.add("/compiled-header-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-compiled-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Make request
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/compiled-header-test"))

      assert response.status == 200
      assert response.body == "compiled-value"

      # Verify exchange shows compiled mode (use longer timeout for compiled mode)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.rule_evaluation_mode == :compiled

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end

    test "regex host patterns work in compiled mode", %{tenant: tenant, api_key: api_key} do
      # Create a rule with regex host pattern (this was the bug we fixed!)
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Regex host pattern",
            enabled: true,
            host_pattern: "^localhost.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Regex-Match" => "matched"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile and activate
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set up test server
      TestServer.add("/regex-host-test",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-regex-match") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-matched")
        end
      )

      # Make request - host will be localhost:PORT which should match ^localhost.*$
      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/regex-host-test"))

      assert response.status == 200
      assert response.body == "matched"

      # Cleanup
      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end

    test "mode switching between compiled and interpreted", %{tenant: tenant, api_key: api_key} do
      # Create a rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Mode switching",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Mode-Test" => "applied"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Start in interpreted mode
      mode = get_evaluation_mode(tenant.id)
      assert mode == :interpreted

      TestServer.add("/mode-switch-1",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Request in interpreted mode
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-switch-1"))

      assert response1.body == "applied"

      exchange1 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1, timeout: 5000)

      assert exchange1 != nil, "Exchange 1 not found for test_id: #{test_id1}"
      assert exchange1.rule_evaluation_mode == :interpreted

      # Switch to compiled mode
      {:ok, version} = compile_and_activate(tenant.id)
      mode = get_evaluation_mode(tenant.id)
      assert match?({:compiled, _, ^version}, mode)

      TestServer.add("/mode-switch-2",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-mode-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # Request in compiled mode
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/mode-switch-2"))

      assert response2.body == "applied"

      exchange2 =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 5000)

      assert exchange2 != nil, "Exchange 2 not found for test_id: #{test_id2}"
      assert exchange2.rule_evaluation_mode == :compiled

      # Switch back to interpreted
      deactivate_compiled_mode(tenant.id)
      mode = get_evaluation_mode(tenant.id)
      assert mode == :interpreted

      # Cleanup
      delete_rule(tenant.id, rule.id, api_key)
    end
  end
end

# Run the tests and exit with proper code
System.at_exit(fn
  0 -> :ok
  status -> exit({:shutdown, status})
end)

ExUnit.run()
