defmodule ReactiveProxy.Integration.RoutingRules.PortRoutingTest do
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.RoutingRuleFactory
  import ReactiveProxy.TestHelpers, only: [assert_eventually: 1]

  @moduletag :integration

  alias ReactiveProxy.Partition.{Manager, Naming}
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.RoutingRules

  describe "port routing transformation" do
    setup do
      tenant_id = Ecto.UUID.generate()

      # Create partitions for rule_executions (required for logging)
      :ok = Manager.create_tenant_partition(:rule_executions, tenant_id)
      {year, week} = Naming.current_week()
      :ok = Manager.create_week_partition(:rule_executions, tenant_id, year, week)

      # Drop the tenant partition (CASCADE removes week sub-partitions too)
      # so test runs don't accumulate orphaned partition tables.
      on_exit(fn ->
        partition_name = Naming.tenant_partition_name(:rule_executions, tenant_id)
        # partition_name is derived from a UUID so there is no injection risk,
        # but we document that here for future readers.
        ReactiveProxy.Repo.query!("DROP TABLE IF EXISTS \"#{partition_name}\" CASCADE")
      end)

      # Create a rule that redirects from port 8082 to 8089
      rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Port Redirect Rule",
          host_pattern: "localhost:8082",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "rewrite_host",
              "target_host" => "localhost:8089"
            }
          ]
        })

      {:ok, tenant_id: tenant_id, rule: rule}
    end

    test "transforms request from port 8082 to 8089", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://localhost:8082/erp-sapi/v1/customers",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/erp-sapi/v1/customers"
      }

      # Process the request through the rule engine
      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.url == "http://localhost:8089/erp-sapi/v1/customers"
      assert transformed.headers["Host"] == "localhost:8089"
      assert transformed.path == "/erp-sapi/v1/customers"
    end

    test "preserves path and query parameters during port transformation", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://localhost:8082/api/users?page=1&limit=10",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/users",
        query_string: "page=1&limit=10"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.url == "http://localhost:8089/api/users?page=1&limit=10"
      assert transformed.headers["Host"] == "localhost:8089"
      assert transformed.query_string == "page=1&limit=10"
    end

    test "does not transform requests to different hosts", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://example.com:8082/api/test",
        headers: %{
          "Host" => "example.com:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should remain unchanged
      assert transformed.url == request.url
      assert transformed.headers["Host"] == "example.com:8082"
    end

    test "applies multiple port redirects in priority order", %{tenant_id: tenant_id} do
      # Create additional rules with different priorities
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Lower Priority Rule",
        host_pattern: "localhost:8082",
        enabled: true,
        priority: 50,
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => "localhost:9999"
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://localhost:8082/api/test",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should apply the higher priority rule (priority 10)
      assert transformed.url == "http://localhost:8089/api/test"
    end

    test "respects enabled flag", %{tenant_id: tenant_id, rule: rule} do
      # Disable the rule
      {:ok, _} = RoutingRules.update_rule(rule, %{enabled: false}, actor: %{system: true})

      request = %{
        method: "GET",
        url: "http://localhost:8082/api/test",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should remain unchanged since rule is disabled
      assert transformed.url == request.url
    end

    test "logs execution details", %{tenant_id: tenant_id} do
      request = %{
        method: "POST",
        url: "http://localhost:8082/api/orders",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/orders",
        request_id: "test-req-123"
      }

      {:ok, _transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Rule executions are saved asynchronously after exchange creation
      exchange_id = Ecto.UUID.generate()
      :ok = RoutingRuleEngine.save_rule_executions(applied_rules, exchange_id, tenant_id)

      # Verify execution was logged (async, so use assert_eventually)
      assert_eventually(fn ->
        {:ok, executions} =
          RoutingRules.list_executions_by_tenant(tenant_id,
            actor: %{system: true},
            tenant: tenant_id
          )

        length(executions) == 1 &&
          hd(executions).original_url == "http://localhost:8082/api/orders" &&
          hd(executions).transformed_url == "http://localhost:8089/api/orders" &&
          hd(executions).method == "POST" &&
          hd(executions).success == true &&
          hd(executions).execution_time_ms > 0
      end)
    end

    test "handles HTTPS URLs correctly", %{tenant_id: tenant_id} do
      # Create HTTPS rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "HTTPS Port Redirect",
        host_pattern: "secure.example.com:8443",
        enabled: true,
        priority: 5,
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => "backend.internal:9443"
          }
        ]
      })

      request = %{
        method: "GET",
        url: "https://secure.example.com:8443/api/secure",
        headers: %{
          "Host" => "secure.example.com:8443",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/secure",
        scheme: "https"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.url == "https://backend.internal:9443/api/secure"
      assert transformed.headers["Host"] == "backend.internal:9443"
      assert transformed.scheme == "https"
    end

    test "preserves inbound https when rewriting to a TLS listener on a non-443 port",
         %{tenant_id: tenant_id} do
      # Regression (ACME mule.local:443 -> localhost:81xx): a local Mule HTTPS
      # listener on a non-"x443" port (e.g. 8112). rewrite_host used to force
      # internal-host targets on such ports to plaintext http, which made the
      # proxy speak plaintext to a TLS upstream (connection closed -> 502). The
      # inbound https scheme must be preserved so the proxy connects via TLS.
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Mule HTTPS non-443 redirect",
        host_pattern: "mule.local:443",
        enabled: true,
        priority: 5,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "localhost:8112"}
        ]
      })

      request = %{
        method: "GET",
        url: "https://mule.local:443/translate-sapi/v1/health",
        headers: %{"Host" => "mule.local:443", "X-Tenant-ID" => tenant_id},
        path: "/translate-sapi/v1/health",
        scheme: "https"
      }

      {:ok, transformed, _applied} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.host == "localhost:8112"
      assert transformed.port == 8112

      assert transformed.scheme == "https",
             "inbound https must be preserved across an internal non-443 rewrite " <>
               "(regression: was downgraded to http)"

      assert transformed.url == "https://localhost:8112/translate-sapi/v1/health"
      assert transformed.headers["Host"] == "localhost:8112"
    end
  end
end
