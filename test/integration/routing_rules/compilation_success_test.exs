defmodule ReactiveProxy.Integration.RoutingRules.CompilationSuccessTest do
  use ReactiveProxy.DataCase, async: false
  @moduletag :integration
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.RoutingRules.Compiler

  describe "successful routing rule compilation" do
    setup do
      tenant_id = Ecto.UUID.generate()

      # Clear any existing cached rules for this tenant
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, {tenant_id, :compiled_patterns})

      {:ok, tenant_id: tenant_id}
    end

    test "compiles simple host pattern rules", %{tenant_id: tenant_id} do
      # Create simple routing rules
      rule1 =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "API Rule",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Rule" => "api-rule"}
            }
          ]
        })

      _rule2 =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Admin Rule",
          host_pattern: "admin.example.com",
          enabled: true,
          priority: 20,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Rule" => "admin-rule"}
            }
          ]
        })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)

      # Verify compilation result
      assert compilation_result.status == :success
      assert compilation_result.tenant_id == tenant_id
      assert compilation_result.rules_compiled == 2
      assert compilation_result.compilation_id
      assert compilation_result.started_at
      assert compilation_result.completed_at
      assert compilation_result.duration_ms > 0
      refute compilation_result.error

      # Verify rules are cached and functional
      request = %{
        method: "GET",
        url: "http://api.example.com/users",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/users"
      }

      {:ok, transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      assert transformed.headers["X-Matched-Rule"] == "api-rule"
      assert length(applied_rules) == 1
      assert hd(applied_rules).id == rule1.id
    end

    test "compiles wildcard pattern rules", %{tenant_id: tenant_id} do
      # Create wildcard rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Subdomain Wildcard",
        host_pattern: "*.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Wildcard" => "subdomain"}
          }
        ]
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Multi-level Wildcard",
        host_pattern: "*.*.internal",
        enabled: true,
        priority: 20,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Wildcard" => "multi-level"}
          }
        ]
      })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 2

      # Test wildcard matching
      request1 = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(request1, tenant_id)
      assert transformed1.headers["X-Wildcard"] == "subdomain"

      request2 = %{
        method: "GET",
        url: "http://service.region.internal/health",
        headers: %{
          "Host" => "service.region.internal",
          "X-Tenant-ID" => tenant_id
        },
        path: "/health"
      }

      {:ok, transformed2, _} = RoutingRuleEngine.apply_rules(request2, tenant_id)
      assert transformed2.headers["X-Wildcard"] == "multi-level"
    end

    test "compiles regex-based conditions", %{tenant_id: tenant_id} do
      # Create rule with regex conditions
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Regex Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "^/api/v(?P<version>[0-9]+)/users/(?P<user_id>[a-f0-9-]{36})$",
            "match_type" => "regex"
          },
          %{
            "type" => "headers",
            "name" => "User-Agent",
            "pattern" => "^(Mobile|Tablet)",
            "match_type" => "regex"
          }
        ],
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Regex-Matched" => "true"}
          }
        ]
      })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 1

      # Test regex matching
      request = %{
        method: "GET",
        url: "http://api.example.com/api/v2/users/12345678-1234-1234-1234-123456789abc",
        headers: %{
          "Host" => "api.example.com",
          "User-Agent" => "Mobile Safari",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/v2/users/12345678-1234-1234-1234-123456789abc"
      }

      {:ok, transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed.headers["X-Regex-Matched"] == "true"
      assert length(applied_rules) == 1
    end

    test "compiles complex transformations", %{tenant_id: tenant_id} do
      # Create rule with complex transformations
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Complex Transformation Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{"type" => "method", "value" => "POST"},
          %{"type" => "path", "pattern" => "/api/*", "match_type" => "glob"}
        ],
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => "backend.internal:9000"
          },
          %{
            "type" => "headers",
            "add" => %{
              "X-Forwarded-For" => "${client_ip}",
              "X-Request-ID" => "${request_id}",
              "X-Proxy-Version" => "1.0"
            },
            "remove" => ["Cookie", "Authorization"],
            "modify" => %{
              "Host" => "backend.internal"
            }
          },
          %{
            "type" => "rewrite_path",
            "pattern" => "^/api/(.*)$",
            "replacement" => "/v1/$1"
          }
        ],
        response_transformations: [
          %{
            "type" => "headers",
            "add" => %{
              "X-Response-Time" => "${response_time_ms}ms",
              "X-Proxy" => "reactive-proxy"
            }
          }
        ]
      })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 1

      # Test complex transformation
      request = %{
        method: "POST",
        url: "http://api.example.com/api/users",
        headers: %{
          "Host" => "api.example.com",
          "Cookie" => "session=123",
          "Authorization" => "Bearer token123",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/users"
      }

      {:ok, transformed, _} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Verify transformations were applied
      assert transformed.headers["Host"] == "backend.internal"
      assert transformed.headers["X-Proxy-Version"] == "1.0"
      refute transformed.headers["Cookie"]
      refute transformed.headers["Authorization"]
      assert transformed.path == "/v1/users"
      assert String.contains?(transformed.url, "backend.internal:9000")
    end

    test "handles rule priority ordering correctly", %{tenant_id: tenant_id} do
      # Create rules with different priorities
      _rule_low =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Low Priority Rule",
          host_pattern: "*.example.com",
          enabled: true,
          priority: 100,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Priority" => "low"}
            }
          ]
        })

      rule_high =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "High Priority Rule",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Priority" => "high"}
            }
          ]
        })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 2

      # Test that higher priority rule (lower number) is applied first
      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)

      # Should match the high priority rule (exact match with priority 10)
      assert transformed.headers["X-Priority"] == "high"
      assert length(applied_rules) == 1
      assert hd(applied_rules).id == rule_high.id
    end

    test "skips disabled rules during compilation", %{tenant_id: tenant_id} do
      # Create enabled and disabled rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Enabled Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Status" => "enabled"}
          }
        ]
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Disabled Rule",
        host_pattern: "disabled.example.com",
        enabled: false,
        priority: 20,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Status" => "disabled"}
          }
        ]
      })

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 1

      # Test that only enabled rule is active
      request1 = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(request1, tenant_id)
      assert transformed1.headers["X-Status"] == "enabled"

      # Test that disabled rule doesn't match
      request2 = %{
        method: "GET",
        url: "http://disabled.example.com/test",
        headers: %{
          "Host" => "disabled.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed2, applied_rules} = RoutingRuleEngine.apply_rules(request2, tenant_id)
      refute transformed2.headers["X-Status"]
      assert applied_rules == []
    end

    test "compilation result includes performance metrics", %{tenant_id: tenant_id} do
      # Create multiple rules of varying complexity
      for i <- 1..10 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Rule #{i}",
          host_pattern: "api#{i}.example.com",
          enabled: true,
          priority: i * 10,
          conditions: [
            %{
              "type" => "path",
              "pattern" => "/api/v[0-9]+/resource#{i}",
              "match_type" => "regex"
            }
          ]
        })
      end

      start_time = System.monotonic_time(:millisecond)

      # Compile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)

      end_time = System.monotonic_time(:millisecond)

      # Verify performance metrics
      assert compilation_result.status == :success
      assert compilation_result.rules_compiled == 10
      assert compilation_result.duration_ms > 0
      assert compilation_result.duration_ms <= end_time - start_time + 100
      assert compilation_result.started_at
      assert compilation_result.completed_at

      # Verify rules are functional after compilation
      request = %{
        method: "GET",
        url: "http://api1.example.com/api/v2/resource1",
        headers: %{
          "Host" => "api1.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/v2/resource1"
      }

      {:ok, _transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert length(applied_rules) == 1
    end

    test "invalidates and rebuilds cache on compilation", %{tenant_id: tenant_id} do
      # Create initial rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Initial Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10
      })

      # First compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Verify cache exists
      assert [{_, cached_rules}] = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})
      assert length(cached_rules) == 1

      # Add more rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Additional Rule",
        host_pattern: "new.example.com",
        enabled: true,
        priority: 20
      })

      # Second compilation should invalidate cache and rebuild
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.rules_compiled == 2

      # Verify cache was updated
      assert [{_, updated_cached_rules}] = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})
      assert length(updated_cached_rules) == 2
    end
  end
end
