defmodule ReactiveProxy.Integration.RoutingRules.MultiTenantIsolationTest do
  use ReactiveProxy.DataCase, async: false
  @moduletag :integration
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.RoutingRules.Compiler
  alias ReactiveProxy.Proxy.RoutingRuleEngine

  describe "multi-tenant routing rule compilation isolation" do
    setup do
      tenant_a = Ecto.UUID.generate()
      tenant_b = Ecto.UUID.generate()
      tenant_c = Ecto.UUID.generate()

      # Clear any existing cached rules for these tenants
      for tenant_id <- [tenant_a, tenant_b, tenant_c] do
        :ets.delete(:routing_rules_cache, {tenant_id, :rules})
        :ets.delete(:routing_rules_cache, {tenant_id, :compiled_patterns})
      end

      {:ok, tenant_a: tenant_a, tenant_b: tenant_b, tenant_c: tenant_c}
    end

    test "compilation of one tenant's rules does not affect other tenants", %{
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # Create rules for tenant A
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "Tenant A Rule",
        host_pattern: "a.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Tenant" => "A"}
          }
        ]
      })

      # Create rules for tenant B
      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Tenant B Rule",
        host_pattern: "b.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Tenant" => "B"}
          }
        ]
      })

      # Compile rules for tenant A only
      assert {:ok, compilation_a} = Compiler.compile_rules(tenant_a)
      assert compilation_a.rules_compiled == 1

      # Tenant A rules should work
      request_a = %{
        method: "GET",
        url: "http://a.example.com/test",
        headers: %{
          "Host" => "a.example.com",
          "X-Tenant-ID" => tenant_a
        },
        path: "/test"
      }

      {:ok, transformed_a, applied_a} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      assert transformed_a.headers["X-Tenant"] == "A"
      assert length(applied_a) == 1

      # Tenant B rules should not be compiled yet
      request_b = %{
        method: "GET",
        url: "http://b.example.com/test",
        headers: %{
          "Host" => "b.example.com",
          "X-Tenant-ID" => tenant_b
        },
        path: "/test"
      }

      {:ok, transformed_b, applied_b} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      refute transformed_b.headers["X-Tenant"]
      assert applied_b == []

      # Now compile rules for tenant B
      assert {:ok, compilation_b} = Compiler.compile_rules(tenant_b)
      assert compilation_b.rules_compiled == 1

      # Both tenants should now work independently
      {:ok, transformed_a2, _} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      assert transformed_a2.headers["X-Tenant"] == "A"

      {:ok, transformed_b2, _} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      assert transformed_b2.headers["X-Tenant"] == "B"
    end

    test "compilation errors in one tenant do not affect other tenants", %{
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # Create valid rule for tenant A
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "Valid Rule A",
        host_pattern: "a.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Status" => "valid"}
          }
        ]
      })

      # Create invalid rule for tenant B
      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Invalid Rule B",
        host_pattern: "b.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[invalid-regex",
            "match_type" => "regex"
          }
        ]
      })

      # Compile tenant A - should succeed
      assert {:ok, compilation_a} = Compiler.compile_rules(tenant_a)
      assert compilation_a.status == :success
      assert compilation_a.rules_compiled == 1

      # Compile tenant B - should fail
      assert {:error, compilation_b} = Compiler.compile_rules(tenant_b)
      assert compilation_b.status == :failed

      # Tenant A should still work correctly
      request_a = %{
        method: "GET",
        url: "http://a.example.com/test",
        headers: %{
          "Host" => "a.example.com",
          "X-Tenant-ID" => tenant_a
        },
        path: "/test"
      }

      {:ok, transformed_a, _} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      assert transformed_a.headers["X-Status"] == "valid"

      # Tenant B should have no active rules due to compilation failure
      request_b = %{
        method: "GET",
        url: "http://b.example.com/test",
        headers: %{
          "Host" => "b.example.com",
          "X-Tenant-ID" => tenant_b
        },
        path: "/test"
      }

      {:ok, transformed_b, applied_b} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      refute transformed_b.headers["X-Status"]
      assert applied_b == []
    end

    test "cache isolation between tenants", %{tenant_a: tenant_a, tenant_b: tenant_b} do
      # Create different rules for each tenant
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "Cache Test A",
        host_pattern: "cache-a.example.com",
        enabled: true,
        priority: 10
      })

      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Cache Test B1",
        host_pattern: "cache-b1.example.com",
        enabled: true,
        priority: 10
      })

      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Cache Test B2",
        host_pattern: "cache-b2.example.com",
        enabled: true,
        priority: 20
      })

      # Compile both tenants
      assert {:ok, _} = Compiler.compile_rules(tenant_a)
      assert {:ok, _} = Compiler.compile_rules(tenant_b)

      # Check cache contents are isolated
      cache_a = :ets.lookup(:routing_rules_cache, {tenant_a, :rules})
      cache_b = :ets.lookup(:routing_rules_cache, {tenant_b, :rules})

      assert [{_, cached_rules_a}] = cache_a
      assert [{_, cached_rules_b}] = cache_b

      assert length(cached_rules_a) == 1
      assert length(cached_rules_b) == 2

      # Verify rules don't cross-contaminate
      rule_a = hd(cached_rules_a)
      assert rule_a.tenant_id == tenant_a

      Enum.each(cached_rules_b, fn rule ->
        assert rule.tenant_id == tenant_b
      end)
    end

    test "concurrent compilation of different tenants is safe", %{
      tenant_a: tenant_a,
      tenant_b: tenant_b,
      tenant_c: tenant_c
    } do
      # Create rules for all tenants
      for {tenant_id, suffix} <- [{tenant_a, "a"}, {tenant_b, "b"}, {tenant_c, "c"}] do
        for i <- 1..3 do
          insert_routing_rule(%{
            tenant_id: tenant_id,
            name: "Concurrent Rule #{suffix}#{i}",
            host_pattern: "#{suffix}#{i}.example.com",
            enabled: true,
            priority: i * 10,
            request_transformations: [
              %{
                "type" => "headers",
                "add" => %{"X-Tenant" => suffix, "X-Rule" => "#{i}"}
              }
            ]
          })
        end
      end

      # Compile all tenants concurrently
      tasks = [
        Task.async(fn -> Compiler.compile_rules(tenant_a) end),
        Task.async(fn -> Compiler.compile_rules(tenant_b) end),
        Task.async(fn -> Compiler.compile_rules(tenant_c) end)
      ]

      results = Task.await_many(tasks, 30_000)

      # All compilations should succeed
      assert Enum.all?(results, fn
               {:ok, compilation_result} ->
                 compilation_result.status == :success and compilation_result.rules_compiled == 3

               _ ->
                 false
             end)

      # Verify each tenant's rules work correctly
      for {tenant_id, suffix} <- [{tenant_a, "a"}, {tenant_b, "b"}, {tenant_c, "c"}] do
        request = %{
          method: "GET",
          url: "http://#{suffix}1.example.com/test",
          headers: %{
            "Host" => "#{suffix}1.example.com",
            "X-Tenant-ID" => tenant_id
          },
          path: "/test"
        }

        {:ok, transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)
        assert transformed.headers["X-Tenant"] == suffix
        assert transformed.headers["X-Rule"] == "1"
        assert length(applied_rules) == 1
        assert hd(applied_rules).tenant_id == tenant_id
      end
    end

    test "tenant rule updates do not affect other tenants' compiled rules", %{
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # Create initial rules for both tenants
      rule_a =
        insert_routing_rule(%{
          tenant_id: tenant_a,
          name: "Tenant A Rule",
          host_pattern: "a.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Version" => "v1"}
            }
          ]
        })

      _rule_b =
        insert_routing_rule(%{
          tenant_id: tenant_b,
          name: "Tenant B Rule",
          host_pattern: "b.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Version" => "v1"}
            }
          ]
        })

      # Compile both tenants
      assert {:ok, _} = Compiler.compile_rules(tenant_a)
      assert {:ok, _} = Compiler.compile_rules(tenant_b)

      # Test both work initially
      request_a = %{
        method: "GET",
        url: "http://a.example.com/test",
        headers: %{"Host" => "a.example.com", "X-Tenant-ID" => tenant_a},
        path: "/test"
      }

      request_b = %{
        method: "GET",
        url: "http://b.example.com/test",
        headers: %{"Host" => "b.example.com", "X-Tenant-ID" => tenant_b},
        path: "/test"
      }

      {:ok, transformed_a1, _} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      {:ok, transformed_b1, _} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      assert transformed_a1.headers["X-Version"] == "v1"
      assert transformed_b1.headers["X-Version"] == "v1"

      # Update rule A
      rule_a
      |> Ash.Changeset.for_update(
        :update,
        %{
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Version" => "v2-updated"}
            }
          ]
        },
        authorize?: false
      )
      |> Ash.update!()

      # Recompile only tenant A
      assert {:ok, _} = Compiler.compile_rules(tenant_a)

      # Tenant A should have updated rules
      {:ok, transformed_a2, _} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      assert transformed_a2.headers["X-Version"] == "v2-updated"

      # Tenant B should remain unchanged
      {:ok, transformed_b2, _} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      assert transformed_b2.headers["X-Version"] == "v1"
    end

    test "rule cross-tenant access prevention", %{tenant_a: tenant_a, tenant_b: tenant_b} do
      # Create rule for tenant A
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "Tenant A Rule",
        host_pattern: "shared.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Owner" => "tenant-a"}
          }
        ]
      })

      # Create rule for tenant B with same host pattern
      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Tenant B Rule",
        host_pattern: "shared.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Owner" => "tenant-b"}
          }
        ]
      })

      # Compile both tenants
      assert {:ok, _} = Compiler.compile_rules(tenant_a)
      assert {:ok, _} = Compiler.compile_rules(tenant_b)

      # Request with tenant A context should only see tenant A rules
      request_shared = %{
        method: "GET",
        url: "http://shared.example.com/test",
        headers: %{
          "Host" => "shared.example.com"
        },
        path: "/test"
      }

      {:ok, transformed_a, applied_a} =
        RoutingRuleEngine.apply_rules(
          Map.put(
            request_shared,
            :headers,
            Map.put(request_shared.headers, "X-Tenant-ID", tenant_a)
          ),
          tenant_a
        )

      assert transformed_a.headers["X-Owner"] == "tenant-a"
      assert length(applied_a) == 1
      assert hd(applied_a).tenant_id == tenant_a

      {:ok, transformed_b, applied_b} =
        RoutingRuleEngine.apply_rules(
          Map.put(
            request_shared,
            :headers,
            Map.put(request_shared.headers, "X-Tenant-ID", tenant_b)
          ),
          tenant_b
        )

      assert transformed_b.headers["X-Owner"] == "tenant-b"
      assert length(applied_b) == 1
      assert hd(applied_b).tenant_id == tenant_b
    end

    test "tenant cache invalidation isolation", %{tenant_a: tenant_a, tenant_b: tenant_b} do
      # Create rules for both tenants
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "Cache A",
        host_pattern: "a.example.com",
        enabled: true,
        priority: 10
      })

      insert_routing_rule(%{
        tenant_id: tenant_b,
        name: "Cache B",
        host_pattern: "b.example.com",
        enabled: true,
        priority: 10
      })

      # Compile both
      assert {:ok, _} = Compiler.compile_rules(tenant_a)
      assert {:ok, _} = Compiler.compile_rules(tenant_b)

      # Verify both caches exist
      assert [{_, _}] = :ets.lookup(:routing_rules_cache, {tenant_a, :rules})
      assert [{_, _}] = :ets.lookup(:routing_rules_cache, {tenant_b, :rules})

      # Add new rule to tenant A only
      insert_routing_rule(%{
        tenant_id: tenant_a,
        name: "New Cache A",
        host_pattern: "new-a.example.com",
        enabled: true,
        priority: 20
      })

      # Recompile tenant A
      assert {:ok, compilation_a} = Compiler.compile_rules(tenant_a)
      assert compilation_a.rules_compiled == 2

      # Tenant A cache should be updated
      assert [{_, cached_rules_a}] = :ets.lookup(:routing_rules_cache, {tenant_a, :rules})
      assert length(cached_rules_a) == 2

      # Tenant B cache should remain unchanged
      assert [{_, cached_rules_b}] = :ets.lookup(:routing_rules_cache, {tenant_b, :rules})
      assert length(cached_rules_b) == 1
    end

    test "memory isolation for large tenant rule sets", %{
      tenant_a: tenant_a,
      tenant_b: tenant_b
    } do
      # Create many rules for tenant A
      for i <- 1..50 do
        insert_routing_rule(%{
          tenant_id: tenant_a,
          name: "Large Set A #{i}",
          host_pattern: "large-a-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => "/api/v[0-9]+/resource-#{i}",
              "match_type" => "regex"
            }
          ]
        })
      end

      # Create fewer rules for tenant B
      for i <- 1..5 do
        insert_routing_rule(%{
          tenant_id: tenant_b,
          name: "Small Set B #{i}",
          host_pattern: "small-b-#{i}.example.com",
          enabled: true,
          priority: i
        })
      end

      # Compile both
      assert {:ok, compilation_a} = Compiler.compile_rules(tenant_a)
      assert {:ok, compilation_b} = Compiler.compile_rules(tenant_b)

      assert compilation_a.rules_compiled == 50
      assert compilation_b.rules_compiled == 5

      # Verify memory usage is isolated (caches contain correct counts)
      assert [{_, cached_rules_a}] = :ets.lookup(:routing_rules_cache, {tenant_a, :rules})
      assert [{_, cached_rules_b}] = :ets.lookup(:routing_rules_cache, {tenant_b, :rules})

      assert length(cached_rules_a) == 50
      assert length(cached_rules_b) == 5

      # Performance should not be affected across tenants
      request_a = %{
        method: "GET",
        url: "http://large-a-1.example.com/api/v1/resource-1",
        headers: %{
          "Host" => "large-a-1.example.com",
          "X-Tenant-ID" => tenant_a
        },
        path: "/api/v1/resource-1"
      }

      request_b = %{
        method: "GET",
        url: "http://small-b-1.example.com/test",
        headers: %{
          "Host" => "small-b-1.example.com",
          "X-Tenant-ID" => tenant_b
        },
        path: "/test"
      }

      # Both should work efficiently regardless of the other tenant's rule count
      start_time = System.monotonic_time(:microsecond)
      {:ok, _, applied_a} = RoutingRuleEngine.apply_rules(request_a, tenant_a)
      time_a = System.monotonic_time(:microsecond) - start_time

      start_time = System.monotonic_time(:microsecond)
      {:ok, _, applied_b} = RoutingRuleEngine.apply_rules(request_b, tenant_b)
      time_b = System.monotonic_time(:microsecond) - start_time

      assert length(applied_a) == 1
      assert length(applied_b) == 1

      # Performance difference should not be too dramatic (both should be fast)
      # 10ms
      assert time_a < 10_000
      # 10ms
      assert time_b < 10_000
    end
  end
end
