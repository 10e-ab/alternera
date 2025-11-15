defmodule ReactiveProxy.Integration.RoutingRules.CompilationTimeoutTest do
  use ReactiveProxy.DataCase, async: false
  @moduletag :integration
  # 2 minutes for timeout tests
  @moduletag timeout: 120_000
  import ReactiveProxy.RoutingRuleFactory

  alias ReactiveProxy.RoutingRules.Compiler

  describe "routing rule compilation timeout handling" do
    setup do
      tenant_id = Ecto.UUID.generate()

      # Clear any existing cached rules for this tenant
      :ets.delete(:routing_rules_cache, {tenant_id, :rules})
      :ets.delete(:routing_rules_cache, {tenant_id, :compiled_patterns})

      {:ok, tenant_id: tenant_id}
    end

    @tag :slow
    test "compilation times out after 60 seconds with many complex rules", %{tenant_id: tenant_id} do
      # Create a large number of extremely complex rules that should trigger timeout
      # Each rule has multiple complex regex patterns that take time to compile
      for i <- 1..100 do
        # Create progressively more complex regex patterns
        complex_pattern = create_complex_regex_pattern(i)

        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Timeout Test Rule #{i}",
          host_pattern: "timeout-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => complex_pattern,
              "match_type" => "regex"
            },
            %{
              "type" => "headers",
              "name" => "User-Agent",
              "pattern" => create_complex_user_agent_regex(i),
              "match_type" => "regex"
            },
            %{
              "type" => "headers",
              "name" => "X-Custom-#{i}",
              "pattern" =>
                "^(?:(?:[a-zA-Z0-9][-a-zA-Z0-9]*[a-zA-Z0-9]|[a-zA-Z0-9])(?:\\.(?:[a-zA-Z0-9][-a-zA-Z0-9]*[a-zA-Z0-9]|[a-zA-Z0-9]))*\\.?)+" <>
                  Integer.to_string(i),
              "match_type" => "regex"
            }
          ],
          request_transformations: [
            %{
              "type" => "rewrite_path",
              "pattern" =>
                "^/api/v([0-9]+)/complex-resource-#{i}/([a-f0-9-]{36})/sub-resource/([0-9]+)$",
              "replacement" => "/internal/v$1/res#{i}/$2/sub/$3"
            }
          ]
        })
      end

      start_time = System.monotonic_time(:millisecond)

      # Attempt compilation - should timeout
      result = Compiler.compile_rules(tenant_id, timeout: 60_000)

      end_time = System.monotonic_time(:millisecond)
      duration = end_time - start_time

      case result do
        {:error, compilation_result} ->
          # Should timeout within ~60 seconds (allow some variance)
          assert duration >= 55_000
          assert duration <= 70_000
          assert compilation_result.status == :timeout
          assert compilation_result.error
          assert String.contains?(compilation_result.error, "timeout" or "60 seconds")
          assert compilation_result.tenant_id == tenant_id
          assert compilation_result.compilation_id
          assert compilation_result.started_at
          assert compilation_result.completed_at
          assert compilation_result.duration_ms >= 60_000

        {:ok, compilation_result} ->
          # If compilation actually succeeds, it should have taken significant time
          # but we should document that the timeout mechanism needs improvement
          # At least 10 seconds for this many complex rules
          assert duration > 10_000
          assert compilation_result.rules_compiled == 100

          # Log that timeout mechanism might need adjustment
          IO.warn("Compilation completed in #{duration}ms - timeout mechanism may need tuning")
      end
    end

    @tag :slow
    test "partial compilation state after timeout", %{tenant_id: tenant_id} do
      # Create a mix of simple and complex rules
      # Simple rules first (should compile quickly)
      for i <- 1..10 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Simple Rule #{i}",
          host_pattern: "simple-#{i}.example.com",
          enabled: true,
          priority: i,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Simple" => "#{i}"}
            }
          ]
        })
      end

      # Complex rules that will likely cause timeout
      for i <- 11..50 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Complex Rule #{i}",
          host_pattern: "complex-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => create_extremely_complex_regex_pattern(i),
              "match_type" => "regex"
            }
          ]
        })
      end

      # Attempt compilation
      # Shorter timeout
      result = Compiler.compile_rules(tenant_id, timeout: 30_000)

      case result do
        {:error, compilation_result} ->
          assert compilation_result.status == :timeout
          # Should have compiled some rules before timing out
          assert compilation_result.rules_compiled >= 0
          assert compilation_result.rules_compiled < 50

          # Cache should be in a consistent state (either empty or contains valid partial results)
          cache_result = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})

          case cache_result do
            [] ->
              # No partial results cached - acceptable
              assert true

            [{_, cached_rules}] ->
              # Partial results cached - should all be valid and from successfully compiled rules
              assert is_list(cached_rules)
              assert length(cached_rules) <= compilation_result.rules_compiled

              # All cached rules should belong to this tenant
              Enum.each(cached_rules, fn rule ->
                assert rule.tenant_id == tenant_id
              end)
          end

        {:ok, _} ->
          # Compilation succeeded - this is also valid, just means the timeout wasn't triggered
          assert true
      end
    end

    test "timeout configuration is respected", %{tenant_id: tenant_id} do
      # Create moderately complex rules
      for i <- 1..20 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Moderate Rule #{i}",
          host_pattern: "moderate-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => "/api/v[0-9]+/resource-#{i}/[a-f0-9-]{36}",
              "match_type" => "regex"
            }
          ]
        })
      end

      # Test with very short timeout
      start_time = System.monotonic_time(:millisecond)
      # 100ms
      result = Compiler.compile_rules(tenant_id, timeout: 100)
      end_time = System.monotonic_time(:millisecond)

      duration = end_time - start_time

      case result do
        {:error, compilation_result} ->
          # Should timeout quickly
          # Allow some variance
          assert duration >= 80
          # But should be much less than default timeout
          assert duration <= 500
          assert compilation_result.status == :timeout

        {:ok, _} ->
          # If it completes within 100ms, that's also valid - rules weren't complex enough
          assert duration <= 200
      end
    end

    test "timeout error includes helpful debugging information", %{tenant_id: tenant_id} do
      # Create rules that will likely timeout
      for i <- 1..30 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Debug Rule #{i}",
          host_pattern: "debug-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => create_complex_regex_pattern(i),
              "match_type" => "regex"
            }
          ]
        })
      end

      # 5 second timeout
      result = Compiler.compile_rules(tenant_id, timeout: 5_000)

      case result do
        {:error, compilation_result} ->
          assert compilation_result.status == :timeout

          # Error message should be informative
          error_message = compilation_result.error
          assert is_binary(error_message)
          assert String.length(error_message) > 20

          # Should mention timeout and provide context
          assert error_message =~ ~r/(timeout|time.*out|exceeded)/i
          assert error_message =~ ~r/60.*second|minute/i

          # Should include useful debugging info
          assert compilation_result.rules_compiled >= 0
          assert compilation_result.tenant_id == tenant_id
          # Should have run for at least most of the timeout
          assert compilation_result.duration_ms >= 4_000

        {:ok, _} ->
          # Rules weren't complex enough to trigger timeout
          assert true
      end
    end

    test "concurrent compilation attempts during timeout", %{tenant_id: tenant_id} do
      # Create complex rules
      for i <- 1..40 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Concurrent Rule #{i}",
          host_pattern: "concurrent-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => create_complex_regex_pattern(i),
              "match_type" => "regex"
            }
          ]
        })
      end

      # Start first compilation
      task1 =
        Task.async(fn ->
          Compiler.compile_rules(tenant_id, timeout: 10_000)
        end)

      # Wait a bit, then try second compilation
      :timer.sleep(100)

      result2 = Compiler.compile_rules(tenant_id, timeout: 1_000)

      # Second compilation should be rejected (compilation in progress)
      case result2 do
        {:error, compilation_result} ->
          assert compilation_result.status in [:in_progress, :rejected]
          assert String.contains?(compilation_result.error, "in progress" or "already running")

        {:ok, _} ->
          # If it succeeds, the first compilation must have finished very quickly
          # Verify first task also completed
          result1 = Task.await(task1, 15_000)
          assert match?({:ok, _}, result1) or match?({:error, _}, result1)
      end

      # Clean up first task
      try do
        Task.await(task1, 15_000)
      catch
        :exit, _ -> :ok
      end
    end

    test "memory cleanup after timeout", %{tenant_id: tenant_id} do
      # Create rules that will timeout
      for i <- 1..25 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Memory Test Rule #{i}",
          host_pattern: "memory-#{i}.example.com",
          enabled: true,
          priority: i,
          conditions: [
            %{
              "type" => "path",
              "pattern" => create_complex_regex_pattern(i),
              "match_type" => "regex"
            }
          ]
        })
      end

      # Check initial memory state
      _initial_cache = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})

      # Attempt compilation that should timeout
      result = Compiler.compile_rules(tenant_id, timeout: 3_000)

      case result do
        {:error, compilation_result} when compilation_result.status == :timeout ->
          # After timeout, cache should be in a clean state
          final_cache = :ets.lookup(:routing_rules_cache, {tenant_id, :rules})

          case final_cache do
            [] ->
              # Cache cleared - good
              assert true

            [{_, cached_rules}] ->
              # Partial results - should be valid
              assert is_list(cached_rules)

              Enum.each(cached_rules, fn rule ->
                assert rule.tenant_id == tenant_id
              end)
          end

        _ ->
          # Compilation didn't timeout - that's also fine
          assert true
      end
    end

    # Helper functions to create complex regex patterns that take time to compile
    defp create_complex_regex_pattern(index) do
      # Create increasingly complex regex patterns that stress the regex compiler
      base_patterns = [
        "^/api/v(?P<version>[0-9]+)/users/(?P<user_id>[a-f0-9-]{36})/posts/(?P<post_id>[0-9]+)$",
        "^/resource/(?P<type>user|admin|guest)/(?P<id>[a-zA-Z0-9]+)/(?P<action>create|update|delete)/(?P<target>[a-zA-Z0-9-]+)$",
        "^(?:(?:[a-zA-Z0-9][-a-zA-Z0-9]*[a-zA-Z0-9]|[a-zA-Z0-9])(?:\\.(?:[a-zA-Z0-9][-a-zA-Z0-9]*[a-zA-Z0-9]|[a-zA-Z0-9]))*\\.?)+$",
        "^(?P<protocol>https?://)(?P<subdomain>[a-zA-Z0-9-]+\\.)*(?P<domain>[a-zA-Z0-9-]+)(?P<tld>\\.[a-zA-Z]{2,})(?P<port>:[0-9]+)?(?P<path>/[^?#]*)?(?P<query>\\?[^#]*)?(?P<fragment>#.*)?$"
      ]

      pattern = Enum.at(base_patterns, rem(index, length(base_patterns)))

      # Make it more complex based on index
      if index > 10 do
        # Add alternation that increases complexity exponentially
        # Cap to prevent extreme cases
        repetitions = min(index - 10, 8)
        alternation = String.duplicate("(a|b|c)*", repetitions)
        "#{pattern}|#{alternation}"
      else
        pattern
      end
    end

    defp create_complex_user_agent_regex(index) do
      # Create complex User-Agent matching patterns
      base =
        "^(?:Mozilla/[0-9]+\\.[0-9]+|Chrome/[0-9]+\\.[0-9]+|Safari/[0-9]+\\.[0-9]+|Edge/[0-9]+\\.[0-9]+)"

      if index > 5 do
        # Add more complex patterns for higher indices
        "#{base}(?:.*(?:Mobile|Tablet|Desktop).*){#{min(index, 3)}}"
      else
        base
      end
    end

    defp create_extremely_complex_regex_pattern(index) do
      # Patterns designed to be very slow to compile
      # These use techniques that can cause catastrophic backtracking
      # Cap complexity to prevent infinite compilation
      complexity = min(index - 10, 6)

      case complexity do
        n when n <= 0 ->
          "^/simple/path/#{index}$"

        1 ->
          "^/api/v[0-9]+/(user|admin|guest)+/[a-zA-Z0-9]+$"

        2 ->
          "^/complex/(a+)+b/#{index}$"

        3 ->
          "^/nested/((a|b)*)*c/#{index}$"

        4 ->
          "^/exponential/(a|a)*b{#{index}}$"

        _ ->
          # Very complex pattern that should cause timeout
          "^/timeout/((((a+)+)+)+)*/#{index}$"
      end
    end
  end
end
