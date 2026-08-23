defmodule ReactiveProxy.Integration.RoutingRules.WildcardMatchingTest do
  use ReactiveProxy.DataCase, async: true
  @moduletag :integration
  import ReactiveProxy.RoutingRuleFactory
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Proxy.RoutingRuleEngine

  describe "wildcard pattern matching" do
    setup do
      # routing_rules.tenant_id is a real FK since the tenant-deletion work,
      # so a fabricated uuid no longer inserts.
      tenant_id = create_tenant().id

      # Create rules with different wildcard patterns
      subdomain_rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Subdomain Wildcard",
          host_pattern: "*.example.com",
          enabled: true,
          priority: 20,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Rule" => "subdomain-wildcard"}
            }
          ]
        })

      multi_level_rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Multi-level Wildcard",
          host_pattern: "*.*.internal",
          enabled: true,
          priority: 30,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Rule" => "multi-level-wildcard"}
            }
          ]
        })

      prefix_rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Prefix Wildcard",
          host_pattern: "api-*",
          enabled: true,
          priority: 40,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Rule" => "prefix-wildcard"}
            }
          ]
        })

      {:ok,
       tenant_id: tenant_id,
       subdomain_rule: subdomain_rule,
       multi_level_rule: multi_level_rule,
       prefix_rule: prefix_rule}
    end

    test "matches single level subdomain wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://api.example.com/users",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/users"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.headers["X-Matched-Rule"] == "subdomain-wildcard"
    end

    test "matches multiple subdomain levels with single wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://staging.api.example.com/test",
        headers: %{
          "Host" => "staging.api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should match *.example.com pattern (more specific than *.*.internal)
      assert transformed.headers["X-Matched-Rule"] == "subdomain-wildcard"
    end

    test "matches multi-level wildcard pattern", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://service.region.internal/health",
        headers: %{
          "Host" => "service.region.internal",
          "X-Tenant-ID" => tenant_id
        },
        path: "/health"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.headers["X-Matched-Rule"] == "multi-level-wildcard"
    end

    test "matches prefix wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://api-v2/endpoints",
        headers: %{
          "Host" => "api-v2",
          "X-Tenant-ID" => tenant_id
        },
        path: "/endpoints"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.headers["X-Matched-Rule"] == "prefix-wildcard"
    end

    test "does not match when wildcard doesn't apply", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://different.domain.org/test",
        headers: %{
          "Host" => "different.domain.org",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # No rules should match
      refute transformed.headers["X-Matched-Rule"]
      assert transformed.url == request.url
    end

    test "applies most specific matching rule by priority", %{tenant_id: tenant_id} do
      # Create a more specific rule with higher priority
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Specific Host",
        host_pattern: "api.example.com",
        enabled: true,
        # Higher priority than wildcard
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Matched-Rule" => "specific-host"}
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should match the specific rule due to higher priority
      assert transformed.headers["X-Matched-Rule"] == "specific-host"
    end

    test "handles port numbers in wildcard patterns", %{tenant_id: tenant_id} do
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Port Wildcard",
        host_pattern: "*.example.com:8080",
        enabled: true,
        priority: 15,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Matched-Rule" => "port-wildcard"}
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://api.example.com:8080/test",
        headers: %{
          "Host" => "api.example.com:8080",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.headers["X-Matched-Rule"] == "port-wildcard"
    end

    test "compiles and caches wildcard patterns", %{tenant_id: tenant_id} do
      # Clear cache
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})

      # First request should compile patterns
      request = %{
        method: "GET",
        url: "http://test.example.com/first",
        headers: %{
          "Host" => "test.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/first"
      }

      {:ok, _, _applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Check that patterns are cached
      assert [{_, compiled_rules}] = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})
      assert is_list(compiled_rules)
      assert compiled_rules != []

      # Second request should use cached patterns
      request2 = %{
        method: "GET",
        url: "http://another.example.com/second",
        headers: %{
          "Host" => "another.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/second"
      }

      {:ok, transformed, _applied_rules} = RoutingRuleEngine.apply_rules(request2, tenant_id)
      assert transformed.headers["X-Matched-Rule"] == "subdomain-wildcard"
    end
  end
end
