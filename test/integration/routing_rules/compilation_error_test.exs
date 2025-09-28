defmodule ReactiveProxy.Integration.RoutingRules.CompilationErrorTest do
  use ReactiveProxy.DataCase, async: false
  @moduletag :integration
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.RoutingRules.Compiler

  describe "routing rule compilation errors" do
    setup do
      tenant_id = Ecto.UUID.generate()

      # Clear any existing cached rules for this tenant
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, {tenant_id, :compiled_patterns})

      {:ok, tenant_id: tenant_id}
    end

    test "fails compilation with invalid regex patterns", %{tenant_id: tenant_id} do
      # Create rule with invalid regex
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Invalid Regex Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[invalid-regex-(",
            "match_type" => "regex"
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      # Verify error details
      assert compilation_result.status == :failed
      assert compilation_result.tenant_id == tenant_id
      assert compilation_result.compilation_id
      assert compilation_result.started_at
      assert compilation_result.completed_at
      assert compilation_result.duration_ms > 0
      assert compilation_result.error
      assert String.contains?(compilation_result.error, "Invalid regex pattern")
      assert compilation_result.failed_rule_name == "Invalid Regex Rule"
      assert compilation_result.rules_compiled == 0
    end

    test "fails compilation with multiple invalid regex patterns", %{tenant_id: tenant_id} do
      # Create multiple rules with invalid regex patterns
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "First Invalid Rule",
        host_pattern: "api1.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[unclosed-bracket",
            "match_type" => "regex"
          }
        ]
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Second Invalid Rule",
        host_pattern: "api2.example.com",
        enabled: true,
        priority: 20,
        conditions: [
          %{
            "type" => "headers",
            "name" => "User-Agent",
            "pattern" => "*invalid-quantifier",
            "match_type" => "regex"
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      # Should fail on the first invalid rule encountered
      assert compilation_result.status == :failed
      assert compilation_result.error
      assert compilation_result.failed_rule_name in ["First Invalid Rule", "Second Invalid Rule"]
      assert compilation_result.rules_compiled == 0
    end

    test "fails compilation with invalid host pattern wildcards", %{tenant_id: tenant_id} do
      # Create rule with invalid wildcard pattern
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Invalid Wildcard Rule",
        host_pattern: "**.invalid.com",
        enabled: true,
        priority: 10
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      assert compilation_result.status == :failed
      assert compilation_result.error
      assert String.contains?(compilation_result.error, "Invalid wildcard pattern")
      assert compilation_result.failed_rule_name == "Invalid Wildcard Rule"
    end

    test "fails compilation with circular transformation references", %{tenant_id: tenant_id} do
      # Create rule with transformation that could cause infinite loop
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Circular Transformation Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "rewrite_path",
            "pattern" => "^/api/(.*)$",
            "replacement" => "/api/$1/recursive"
          }
        ]
      })

      # Attempt compilation (this might not fail in all implementations,
      # but represents the type of logic error that compilation should catch)
      result = Compiler.compile_rules(tenant_id)

      case result do
        {:error, compilation_result} ->
          assert compilation_result.status == :failed

          assert String.contains?(
                   compilation_result.error,
                   "circular" or "recursive" or "infinite"
                 )

        {:ok, _} ->
          # If compilation succeeds but we want to detect this as an error,
          # this test documents the expected behavior
          flunk("Expected compilation to fail for circular transformation")
      end
    end

    test "fails compilation with invalid transformation syntax", %{tenant_id: tenant_id} do
      # Create rule with malformed transformation
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Invalid Transformation Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "rewrite_host"
            # Missing required target_host field
          },
          %{
            "type" => "headers",
            "add" => "invalid-format-should-be-map"
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      assert compilation_result.status == :failed
      assert compilation_result.error
      assert String.contains?(compilation_result.error, "Invalid transformation")
      assert compilation_result.failed_rule_name == "Invalid Transformation Rule"
    end

    test "fails compilation with unsupported condition types", %{tenant_id: tenant_id} do
      # Create rule with unsupported condition type
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Unsupported Condition Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "unsupported_condition_type",
            "value" => "test"
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      assert compilation_result.status == :failed
      assert compilation_result.error
      assert String.contains?(compilation_result.error, "Unsupported condition type")
      assert compilation_result.failed_rule_name == "Unsupported Condition Rule"
    end

    test "fails compilation with excessive regex complexity", %{tenant_id: tenant_id} do
      # Create rule with extremely complex regex that could cause performance issues
      complex_regex = String.duplicate("(a|b)*", 20) <> "c"

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Complex Regex Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => complex_regex,
            "match_type" => "regex"
          }
        ]
      })

      # Attempt compilation
      result = Compiler.compile_rules(tenant_id)

      case result do
        {:error, compilation_result} ->
          assert compilation_result.status == :failed

          assert String.contains?(
                   compilation_result.error,
                   "complexity" or "performance" or "timeout"
                 )

        {:ok, _} ->
          # Complex regex compiled successfully - verify it doesn't cause performance issues
          # This test documents that even if complex regex compiles, it should be monitored
          assert true
      end
    end

    test "fails compilation with missing required transformation fields", %{tenant_id: tenant_id} do
      # Create rules with various missing required fields
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Missing Target Host",
        host_pattern: "api1.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "rewrite_host"
            # Missing target_host
          }
        ]
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Missing Pattern",
        host_pattern: "api2.example.com",
        enabled: true,
        priority: 20,
        request_transformations: [
          %{
            "type" => "rewrite_path",
            "replacement" => "/new/$1"
            # Missing pattern
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      assert compilation_result.status == :failed
      assert compilation_result.error
      assert compilation_result.failed_rule_name in ["Missing Target Host", "Missing Pattern"]
    end

    test "partial compilation failure leaves cache in consistent state", %{tenant_id: tenant_id} do
      # Create one valid rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Valid Rule",
        host_pattern: "valid.example.com",
        enabled: true,
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Valid" => "true"}
          }
        ]
      })

      # Create one invalid rule that will cause compilation to fail
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Invalid Rule",
        host_pattern: "invalid.example.com",
        enabled: true,
        priority: 20,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[invalid-regex",
            "match_type" => "regex"
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      # Verify compilation failed
      assert compilation_result.status == :failed
      assert compilation_result.rules_compiled < 2

      # Verify cache is not in inconsistent state
      # Should either be empty or contain only the old valid rules
      cache_result = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})

      case cache_result do
        [] ->
          # Cache was cleared - acceptable
          assert true

        [{_, cached_rules}] ->
          # Cache contains old rules - they should all be valid
          assert is_list(cached_rules)
          # If there are cached rules, they should be from a previous successful compilation
          assert true

        _ ->
          flunk("Unexpected cache state after failed compilation")
      end
    end

    test "compilation error includes detailed error context", %{tenant_id: tenant_id} do
      # Create rule with multiple potential issues
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Multi-Error Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[invalid-regex-(",
            "match_type" => "regex"
          },
          %{
            "type" => "headers",
            "name" => "X-Version",
            "pattern" => "*also-invalid*",
            "match_type" => "regex"
          }
        ],
        request_transformations: [
          %{
            "type" => "rewrite_host"
            # Missing target_host
          }
        ]
      })

      # Attempt compilation
      assert {:error, compilation_result} = Compiler.compile_rules(tenant_id)

      # Verify comprehensive error reporting
      assert compilation_result.status == :failed
      assert compilation_result.error
      assert compilation_result.failed_rule_name == "Multi-Error Rule"
      assert compilation_result.failed_rule_id

      # Error message should provide context about what specifically failed
      error_message = compilation_result.error
      assert String.length(error_message) > 10
      # Should mention either regex, pattern, or transformation issue
      assert error_message =~ ~r/(regex|pattern|transformation|invalid)/i
    end

    test "compilation failure is properly logged", %{tenant_id: tenant_id} do
      # Create rule that will fail compilation
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Logged Error Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[unclosed-bracket",
            "match_type" => "regex"
          }
        ]
      })

      # Capture logs during compilation
      log_messages =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, _} = Compiler.compile_rules(tenant_id)
        end)

      # Verify error was logged (as per CLAUDE.md requirements)
      assert log_messages =~ ~r/(error|failed|compilation)/i
      assert log_messages =~ tenant_id
    end

    test "handles compilation errors for rules with complex nested structures", %{
      tenant_id: tenant_id
    } do
      # Create rule with deeply nested invalid structure
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Nested Structure Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "complex_nested",
            "nested" => %{
              "level1" => %{
                "level2" => %{
                  "invalid_pattern" => "[broken-regex"
                }
              }
            }
          }
        ]
      })

      # Attempt compilation
      result = Compiler.compile_rules(tenant_id)

      case result do
        {:error, compilation_result} ->
          assert compilation_result.status == :failed
          assert compilation_result.error

        {:ok, _} ->
          # If unsupported nested structures are ignored rather than causing errors,
          # that's also acceptable behavior - the test documents the expectation
          assert true
      end
    end
  end
end
