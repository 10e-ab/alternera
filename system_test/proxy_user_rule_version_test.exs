# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProxyUserRuleVersionTest do
  @moduledoc """
  System tests for per-proxy-user rule version selection.

  Tests that proxy users can override the tenant's active rule version:
  - rule_version: nil  -> uses tenant default (active_version from CompilationStatus)
  - rule_version: 0    -> forces interpreted mode
  - rule_version: N    -> uses specific compiled version N

  Run with: ./system_test/run_system_test.sh system_test/proxy_user_rule_version_test.exs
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

    # Start distributed mode for RPC calls
    ReactiveProxy.SystemTest.Bootstrap.start_distributed()

    # Clean up ALL rules at start to ensure clean state
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_rules(tenant.id, api_key)

    # Refresh settings cache
    :rpc.call(@proxy_node, ReactiveProxy.SettingsCache, :refresh, [])

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()
    api_key = SystemTestHelper.get_system_test_api_key()

    # Clean up any existing test rules before each test
    cleanup_all_test_rules(tenant.id, api_key)

    # Reset proxy user's rule_version to nil (tenant default)
    update_proxy_user_rule_version(proxy_user.id, tenant.id, nil)

    # Ensure we start in interpreted mode
    :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
      tenant.id,
      nil
    ])

    invalidate_all_rule_caches(tenant.id)

    on_exit(fn ->
      # Reset proxy user's rule_version
      update_proxy_user_rule_version(proxy_user.id, tenant.id, nil)

      # Clean up test rules
      cleanup_all_test_rules(tenant.id, api_key)

      # Reset to interpreted mode
      :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
        tenant.id,
        nil
      ])

      invalidate_all_rule_caches(tenant.id)
    end)

    %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    }
  end

  describe "per-proxy-user rule version override" do
    test "nil rule_version uses tenant default (interpreted)", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a rule with header transformation
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Default version (interpreted)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-Version-Test" => "interpreted-default"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      TestServer.add("/rule-version-default",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-rule-version-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # proxy_user has rule_version: nil -> should use tenant default (interpreted)
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/rule-version-default"))

      assert response.status == 200
      assert response.body == "interpreted-default"

      # Verify exchange shows interpreted mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.rule_evaluation_mode == :interpreted

      delete_rule(tenant.id, rule.id, api_key)
    end

    test "nil rule_version uses tenant default (compiled)", %{
      tenant: tenant,
      api_key: api_key
    } do
      # Create a rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Default version (compiled)",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Rule-Version-Test" => "compiled-default"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile and activate rules as tenant default
      {:ok, _version} = compile_and_activate(tenant.id)

      TestServer.add("/rule-version-compiled-default",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-rule-version-test") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      # proxy_user has rule_version: nil -> should use tenant default (compiled)
      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/rule-version-compiled-default"))

      assert response.status == 200
      assert response.body == "compiled-default"

      # Verify exchange shows compiled mode
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.rule_evaluation_mode == :compiled

      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end

    test "rule_version 0 forces interpreted mode even when tenant has compiled active", %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    } do
      # Create a rule
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Force interpreted",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Force-Interpreted" => "yes"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile and activate rules as tenant default
      {:ok, _version} = compile_and_activate(tenant.id)

      # Set proxy user to force interpreted mode (rule_version: 0)
      update_proxy_user_rule_version(proxy_user.id, tenant.id, 0)

      TestServer.add("/force-interpreted",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-force-interpreted") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/force-interpreted"))

      assert response.status == 200
      assert response.body == "yes"

      # Verify exchange shows interpreted mode (forced by proxy user override)
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.rule_evaluation_mode == :interpreted

      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end

    test "specific rule_version uses that compiled version", %{
      tenant: tenant,
      proxy_user: proxy_user,
      api_key: api_key
    } do
      # Create a rule with v1 transformation
      {:ok, rule} =
        create_rule(
          tenant.id,
          %{
            name: "Test: Specific version v1",
            enabled: true,
            host_pattern: "^.*$",
            priority: 1,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Version-Header" => "v1-value"}}
            ]
          },
          api_key
        )

      wait_for_rule_propagation()

      # Compile version 1
      {:ok, version1} = compile_and_activate(tenant.id)

      # Now update the rule to create a different v2
      update_rule(
        tenant.id,
        rule.id,
        %{
          request_transformations: [
            %{"type" => "headers", "add" => %{"X-Version-Header" => "v2-value"}}
          ]
        },
        api_key
      )

      wait_for_rule_propagation()

      # Compile version 2 and set as tenant default
      {:ok, version2} = compile_and_activate(tenant.id)
      assert version2 > version1

      # Set proxy user to use version 1 specifically
      update_proxy_user_rule_version(proxy_user.id, tenant.id, version1)

      TestServer.add("/specific-version",
        via: :get,
        to: fn conn ->
          header = Plug.Conn.get_req_header(conn, "x-version-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, header || "not-found")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_server_url("/specific-version"))

      assert response.status == 200
      # Should use v1 (per-user override), not v2 (tenant default)
      assert response.body == "v1-value"

      # Verify exchange shows compiled mode with version 1
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange not found for test_id: #{test_id}"
      assert exchange.rule_evaluation_mode == :compiled
      assert exchange.compiled_rules_version == version1

      deactivate_compiled_mode(tenant.id)
      delete_rule(tenant.id, rule.id, api_key)
    end
  end

  # --- Helper functions ---

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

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

  defp update_rule(tenant_id, rule_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    body = %{
      data: %{
        type: "routing_rule",
        id: rule_id,
        attributes: attrs
      }
    }

    case Req.patch(url, json: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] ->
        :ok

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to update rule #{rule_id}: status=#{status}, body=#{inspect(body)}")
        {:error, {:http_error, status, body}}

      {:error, error} ->
        Logger.error("HTTP error updating rule #{rule_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_rule(tenant_id, rule_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules/#{rule_id}"

    case Req.delete(url, headers: auth_headers(api_key)) do
      {:ok, %{status: status}} when status in [200, 204] -> :ok
      {:ok, %{status: 404}} -> :ok
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, error} -> {:error, error}
    end
  end

  defp list_rules(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/routing-rules"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, get_in(body, ["data"]) || []}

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

  defp compile_and_activate(tenant_id) do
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
            invalidate_all_rule_caches(tenant_id)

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
    :rpc.call(@proxy_node, ReactiveProxy.RoutingRules.Storage, :set_active_version, [
      tenant_id,
      nil
    ])

    invalidate_all_rule_caches(tenant_id)
    Process.sleep(100)
    :ok
  end

  defp invalidate_all_rule_caches(tenant_id) do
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

    :rpc.call(@proxy_node, ReactiveProxy.Proxy.RoutingRuleEngine, :clear_cache, [tenant_id])
  end

  defp update_proxy_user_rule_version(proxy_user_id, _tenant_id, version) do
    # Update via direct SQL (works from test process since both share the same DB)
    {:ok, uuid_binary} = Ecto.UUID.dump(proxy_user_id)

    case ReactiveProxy.Repo.query(
           "UPDATE proxy_users SET rule_version = $1 WHERE id = $2",
           [version, uuid_binary]
         ) do
      {:ok, %{num_rows: 1}} ->
        Logger.debug("Updated proxy user #{proxy_user_id} rule_version to #{inspect(version)}")

      {:ok, %{num_rows: 0}} ->
        raise "Proxy user #{proxy_user_id} not found for rule_version update"

      {:error, error} ->
        raise "SQL error updating rule_version: #{inspect(error)}"
    end

    # Invalidate auth cache on the proxy server so next request picks up the change
    :rpc.call(@proxy_node, ReactiveProxy.Proxy.Authenticator, :invalidate_proxy_user_cache, [
      proxy_user_id
    ])

    # Force the IP cache to refresh on next lookup by clearing the refresh lock
    :rpc.call(@proxy_node, :ets, :delete, [:proxy_ip_cache, :refresh_lock])
    :rpc.call(@proxy_node, :ets, :delete, [:proxy_ip_cache, :last_refresh])

    # Small delay to let cache invalidation take effect
    Process.sleep(100)

    :ok
  end

  defp wait_for_rule_propagation, do: Process.sleep(200)

  defp test_server_url(path) do
    TestServer.url(path)
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
