#!/usr/bin/env elixir

# Test script for routing rules feature
# Run with: elixir scripts/test_routing_rules.exs

alias ReactiveProxy.RoutingRules
alias ReactiveProxy.Repo

# Start necessary applications
{:ok, _} = Application.ensure_all_started(:reactive_proxy)

# Create a test tenant
tenant_id = Ecto.UUID.generate()
IO.puts("Created test tenant: #{tenant_id}")

# Create a routing rule for port redirection
IO.puts("\n=== Creating Port Redirection Rule ===")
{:ok, port_rule} = RoutingRules.create_rule(%{
  tenant_id: tenant_id,
  name: "Port Redirect 8082 to 8089",
  description: "Redirects requests from port 8082 to port 8089",
  host_pattern: "localhost:8082",
  priority: 10,
  enabled: true,
  request_transformations: %{
    "url" => %{
      "type" => "rewrite_host",
      "target_host" => "localhost:8089"
    }
  }
})
IO.puts("✅ Created port redirect rule: #{port_rule.name}")

# Create a wildcard rule
IO.puts("\n=== Creating Wildcard Rule ===")
{:ok, wildcard_rule} = RoutingRules.create_rule(%{
  tenant_id: tenant_id,
  name: "Wildcard API Rule",
  description: "Adds headers to all API subdomain requests",
  host_pattern: "*.api.example.com",
  priority: 20,
  enabled: true,
  request_transformations: %{
    "headers" => %{
      "add" => %{
        "X-API-Version" => "v2",
        "X-Tenant-ID" => tenant_id
      }
    }
  }
})
IO.puts("✅ Created wildcard rule: #{wildcard_rule.name}")

# Create a header manipulation rule
IO.puts("\n=== Creating Header Manipulation Rule ===")
{:ok, header_rule} = RoutingRules.create_rule(%{
  tenant_id: tenant_id,
  name: "Security Headers",
  description: "Adds security headers and removes sensitive ones",
  host_pattern: "secure.example.com",
  priority: 5,
  enabled: true,
  request_transformations: %{
    "headers" => %{
      "add" => %{
        "X-Security-Policy" => "strict",
        "X-Frame-Options" => "DENY"
      },
      "remove" => ["Cookie", "Authorization"]
    }
  },
  response_transformations: %{
    "headers" => %{
      "add" => %{
        "Strict-Transport-Security" => "max-age=31536000"
      }
    }
  }
})
IO.puts("✅ Created header manipulation rule: #{header_rule.name}")

# List all rules for the tenant
IO.puts("\n=== Listing All Rules for Tenant ===")
rules = RoutingRules.list_rules_by_tenant(tenant_id)
Enum.each(rules, fn rule ->
  IO.puts("  - #{rule.name} (priority: #{rule.priority}, enabled: #{rule.enabled})")
end)

# Test rule evaluation with the engine
IO.puts("\n=== Testing Rule Engine ===")

# Start the engine if not already started
case GenServer.whereis(ReactiveProxy.Proxy.RoutingRuleEngine) do
  nil ->
    IO.puts("Starting routing rule engine...")
    {:ok, _} = ReactiveProxy.Proxy.RoutingRuleEngine.start_link()
  _ ->
    IO.puts("Routing rule engine already running")
end

# Test request 1: Port redirect
test_request_1 = %{
  method: "GET",
  url: "http://localhost:8082/api/users",
  headers: %{"Host" => "localhost:8082"},
  path: "/api/users",
  client_ip: "127.0.0.1"
}

IO.puts("\n📤 Test Request 1: #{test_request_1.url}")
{:ok, transformed_1} = ReactiveProxy.Proxy.RoutingRuleEngine.apply_rules(test_request_1, tenant_id)
IO.puts("📥 Transformed URL: #{transformed_1.url}")
IO.puts("   Host header: #{transformed_1.headers["Host"]}")

# Test request 2: Wildcard match
test_request_2 = %{
  method: "POST",
  url: "http://staging.api.example.com/data",
  headers: %{"Host" => "staging.api.example.com"},
  path: "/data",
  client_ip: "127.0.0.1"
}

IO.puts("\n📤 Test Request 2: #{test_request_2.url}")
{:ok, transformed_2} = ReactiveProxy.Proxy.RoutingRuleEngine.apply_rules(test_request_2, tenant_id)
IO.puts("📥 Headers added: #{inspect(Map.take(transformed_2.headers, ["X-API-Version", "X-Tenant-ID"]))}")

# Test request 3: Security headers
test_request_3 = %{
  method: "GET",
  url: "http://secure.example.com/sensitive",
  headers: %{
    "Host" => "secure.example.com",
    "Cookie" => "session=abc123",
    "Authorization" => "Bearer token123"
  },
  path: "/sensitive",
  client_ip: "127.0.0.1"
}

IO.puts("\n📤 Test Request 3: #{test_request_3.url}")
IO.puts("   Original headers: Cookie, Authorization present")
{:ok, transformed_3} = ReactiveProxy.Proxy.RoutingRuleEngine.apply_rules(test_request_3, tenant_id)
IO.puts("📥 Cookie removed: #{is_nil(transformed_3.headers["Cookie"])}")
IO.puts("   Authorization removed: #{is_nil(transformed_3.headers["Authorization"])}")
IO.puts("   Security headers added: #{inspect(Map.take(transformed_3.headers, ["X-Security-Policy", "X-Frame-Options"]))}")

# Check rule statistics
IO.puts("\n=== Rule Statistics ===")
stats = ReactiveProxy.Proxy.RoutingRuleEngine.get_stats()
IO.puts("  Requests processed: #{stats.requests_processed}")
IO.puts("  Rules applied: #{stats.rules_applied}")
IO.puts("  Cache hits: #{stats.cache_hits}")
IO.puts("  Cache misses: #{stats.cache_misses}")

# List rule executions
IO.puts("\n=== Rule Executions ===")
executions = RoutingRules.list_executions_by_tenant(tenant_id)
IO.puts("  Total executions: #{length(executions)}")

# Cleanup - disable rules
IO.puts("\n=== Cleanup ===")
Enum.each(rules, fn rule ->
  {:ok, _} = RoutingRules.update_rule(rule, %{enabled: false})
  IO.puts("  Disabled rule: #{rule.name}")
end)

IO.puts("\n✅ Routing rules test completed successfully!")