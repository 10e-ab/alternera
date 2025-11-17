defmodule ReactiveProxy.Integration.RoutingRules.HotCodeReloadingTest do
  use ReactiveProxy.DataCase, async: false
  @moduletag :integration
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.RoutingRules.Compiler
  alias ReactiveProxy.Proxy.RoutingRuleEngine

  describe "hot code reloading for routing rules" do
    setup do
      tenant_id = Ecto.UUID.generate()

      # Clear any existing cached rules for this tenant
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, {tenant_id, :compiled_patterns})

      {:ok, tenant_id: tenant_id}
    end

    test "newly compiled rules replace old rules immediately", %{tenant_id: tenant_id} do
      # Create initial rule
      initial_rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Initial Rule",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Version" => "v1"}
            }
          ]
        })

      # Compile initial rules
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Test initial rule works
      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed1.headers["X-Version"] == "v1"

      # Update the rule
      _updated_rule =
        initial_rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            request_transformations: [
              %{
                "type" => "headers",
                "add" => %{"X-Version" => "v2"}
              }
            ]
          },
          authorize?: false
        )
        |> Ash.update!()

      # Recompile rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.status == :success

      # Test updated rule is immediately active (hot reload)
      {:ok, transformed2, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed2.headers["X-Version"] == "v2"

      # Verify no downtime or mixed state
      # Multiple rapid requests should all get the new version
      for _ <- 1..5 do
        {:ok, transformed, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
        assert transformed.headers["X-Version"] == "v2"
      end
    end

    test "compilation invalidates existing cache atomically", %{tenant_id: tenant_id} do
      # Create initial rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Rule 1",
        host_pattern: "api1.example.com",
        enabled: true,
        priority: 10
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Rule 2",
        host_pattern: "api2.example.com",
        enabled: true,
        priority: 20
      })

      # Initial compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Verify cache exists with 2 rules
      assert [{_, cached_rules}] = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})
      assert length(cached_rules) == 2

      # Add more rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Rule 3",
        host_pattern: "api3.example.com",
        enabled: true,
        priority: 30
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Rule 4",
        host_pattern: "api4.example.com",
        enabled: true,
        priority: 40
      })

      # Recompile
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.rules_compiled == 4

      # Verify cache was atomically updated
      assert [{_, updated_cached_rules}] = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})
      assert length(updated_cached_rules) == 4

      # Verify all rules are functional
      for i <- 1..4 do
        request = %{
          method: "GET",
          url: "http://api#{i}.example.com/test",
          headers: %{
            "Host" => "api#{i}.example.com",
            "X-Tenant-ID" => tenant_id
          },
          path: "/test"
        }

        {:ok, _transformed, applied_rules} = RoutingRuleEngine.apply_rules(request, tenant_id)
        assert length(applied_rules) == 1
      end
    end

    test "disabled rules are immediately removed from routing", %{tenant_id: tenant_id} do
      # Create rule
      rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Toggle Rule",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Active" => "true"}
            }
          ]
        })

      # Initial compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Test rule is active
      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed1, applied_rules1} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed1.headers["X-Active"] == "true"
      assert length(applied_rules1) == 1

      # Disable the rule
      rule
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update!()

      # Recompile
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.rules_compiled == 0

      # Test rule is immediately inactive
      {:ok, transformed2, applied_rules2} = RoutingRuleEngine.apply_rules(request, tenant_id)
      refute transformed2.headers["X-Active"]
      assert applied_rules2 == []
    end

    test "new rules are immediately active after compilation", %{tenant_id: tenant_id} do
      # Start with no rules
      assert {:error, _} = Compiler.compile_rules(tenant_id)

      # Test no rules match
      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, _transformed1, applied_rules1} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert applied_rules1 == []

      # Add new rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "New Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-New" => "true"}
          }
        ]
      })

      # Compile new rules
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.rules_compiled == 1

      # Test new rule is immediately active
      {:ok, transformed2, applied_rules2} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed2.headers["X-New"] == "true"
      assert length(applied_rules2) == 1
    end

    test "priority changes take effect immediately after recompilation", %{tenant_id: tenant_id} do
      # Create two overlapping rules with different priorities
      rule_low =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Low Priority",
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
          name: "High Priority",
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

      # Initial compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      # Should match high priority rule
      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed1.headers["X-Priority"] == "high"

      # Change priorities (swap them)
      rule_low
      |> Ash.Changeset.for_update(:update, %{priority: 5}, authorize?: false)
      |> Ash.update!()

      rule_high
      |> Ash.Changeset.for_update(:update, %{priority: 200}, authorize?: false)
      |> Ash.update!()

      # Recompile
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Should now match the rule that was previously low priority
      {:ok, transformed2, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert transformed2.headers["X-Priority"] == "low"
    end

    test "complex rule changes are applied atomically", %{tenant_id: tenant_id} do
      # Create rule with complex transformations
      rule =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Complex Rule",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          conditions: [
            %{"type" => "method", "value" => "GET"},
            %{"type" => "path", "pattern" => "/api/*", "match_type" => "glob"}
          ],
          request_transformations: [
            %{
              "type" => "rewrite_host",
              "target_host" => "backend-v1.internal"
            },
            %{
              "type" => "headers",
              "add" => %{"X-Backend-Version" => "v1"}
            }
          ]
        })

      # Initial compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      request = %{
        method: "GET",
        url: "http://api.example.com/api/users",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/users"
      }

      # Test initial rule
      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert String.contains?(transformed1.url, "backend-v1.internal")
      assert transformed1.headers["X-Backend-Version"] == "v1"

      # Update with completely different transformations
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          conditions: [
            %{"type" => "method", "value" => "POST"},
            %{"type" => "path", "pattern" => "/v2/*", "match_type" => "glob"}
          ],
          request_transformations: [
            %{
              "type" => "rewrite_host",
              "target_host" => "backend-v2.internal"
            },
            %{
              "type" => "headers",
              "add" => %{"X-Backend-Version" => "v2"},
              "remove" => ["Authorization"]
            },
            %{
              "type" => "rewrite_path",
              "pattern" => "^/v2/(.*)$",
              "replacement" => "/api/v2/$1"
            }
          ]
        },
        authorize?: false
      )
      |> Ash.update!()

      # Recompile
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Old request should no longer match
      {:ok, _transformed2, applied_rules2} = RoutingRuleEngine.apply_rules(request, tenant_id)
      assert applied_rules2 == []

      # New request with updated conditions should match
      new_request = %{
        method: "POST",
        url: "http://api.example.com/v2/users",
        headers: %{
          "Host" => "api.example.com",
          "Authorization" => "Bearer token123",
          "X-Tenant-ID" => tenant_id
        },
        path: "/v2/users"
      }

      {:ok, transformed3, applied_rules3} = RoutingRuleEngine.apply_rules(new_request, tenant_id)
      assert length(applied_rules3) == 1
      assert String.contains?(transformed3.url, "backend-v2.internal")
      assert transformed3.headers["X-Backend-Version"] == "v2"
      refute transformed3.headers["Authorization"]
      assert transformed3.path == "/api/v2/users"
    end

    test "handles concurrent requests during rule recompilation", %{tenant_id: tenant_id} do
      # Create initial rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Concurrent Test Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Concurrent" => "true"}
          }
        ]
      })

      # Initial compilation
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      # Spawn multiple concurrent processes that continuously make requests
      test_pid = self()

      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            results =
              for _ <- 1..10 do
                {:ok, transformed, _} = RoutingRuleEngine.apply_rules(request, tenant_id)
                transformed.headers["X-Concurrent"]
              end

            send(test_pid, {:task_results, i, results})
            results
          end)
        end

      # While requests are running, recompile rules
      # Let some requests start
      :timer.sleep(5)
      assert {:ok, _} = Compiler.compile_rules(tenant_id)

      # Wait for all tasks to complete
      Task.await_many(tasks, 5000)

      # Collect results from all tasks
      all_results =
        for i <- 1..5 do
          receive do
            {:task_results, ^i, results} -> results
          after
            1000 -> []
          end
        end

      # Verify all requests got consistent results (no mixed state)
      all_values = List.flatten(all_results)
      assert length(all_values) == 50
      assert Enum.all?(all_values, &(&1 == "true"))
    end

    test "rule deletion takes effect immediately", %{tenant_id: tenant_id} do
      # Create rules
      rule1 =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Rule to Delete",
          host_pattern: "delete.example.com",
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Delete" => "true"}
            }
          ]
        })

      _rule2 =
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Rule to Keep",
          host_pattern: "keep.example.com",
          enabled: true,
          priority: 20,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Keep" => "true"}
            }
          ]
        })

      # Initial compilation
      assert {:ok, compilation_result} = Compiler.compile_rules(tenant_id)
      assert compilation_result.rules_compiled == 2

      # Test both rules work
      delete_request = %{
        method: "GET",
        url: "http://delete.example.com/test",
        headers: %{
          "Host" => "delete.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      keep_request = %{
        method: "GET",
        url: "http://keep.example.com/test",
        headers: %{
          "Host" => "keep.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed1, _} = RoutingRuleEngine.apply_rules(delete_request, tenant_id)
      assert transformed1.headers["X-Delete"] == "true"

      {:ok, transformed2, _} = RoutingRuleEngine.apply_rules(keep_request, tenant_id)
      assert transformed2.headers["X-Keep"] == "true"

      # Delete one rule
      rule1 |> Ash.destroy!(authorize?: false)

      # Recompile
      assert {:ok, compilation_result2} = Compiler.compile_rules(tenant_id)
      assert compilation_result2.rules_compiled == 1

      # Deleted rule should no longer work
      {:ok, transformed3, applied_rules3} =
        RoutingRuleEngine.apply_rules(delete_request, tenant_id)

      assert applied_rules3 == []
      refute transformed3.headers["X-Delete"]

      # Remaining rule should still work
      {:ok, transformed4, applied_rules4} = RoutingRuleEngine.apply_rules(keep_request, tenant_id)
      assert length(applied_rules4) == 1
      assert transformed4.headers["X-Keep"] == "true"
    end
  end
end
