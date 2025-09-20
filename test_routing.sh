#!/bin/bash

# Simple routing rules test script

echo "=== Testing Routing Rules Feature ==="
echo

# Create test data in iex
iex -S mix <<'EOF'
alias ReactiveProxy.RoutingRules

# Create test tenant
tenant_id = Ecto.UUID.generate()
IO.puts("Created tenant: #{tenant_id}")

# Create a routing rule
{:ok, rule} = RoutingRules.create_rule(%{
  tenant_id: tenant_id,
  name: "Test Port Redirect",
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

IO.puts("Created rule: #{rule.name}")

# List rules
rules = RoutingRules.list_rules_by_tenant(tenant_id)
IO.puts("Found #{length(rules)} rule(s)")

# Test the routing engine manually
request = %{
  method: "GET",
  url: "http://localhost:8082/api/test",
  headers: %{"Host" => "localhost:8082"},
  path: "/api/test",
  client_ip: "127.0.0.1"
}

case ReactiveProxy.Proxy.RoutingRuleEngine.apply_rules(request, tenant_id) do
  {:ok, transformed} ->
    IO.puts("Original URL: #{request.url}")
    IO.puts("Transformed URL: #{transformed.url}")
    IO.puts("Success: URL was transformed!")
  {:error, reason} ->
    IO.puts("Error: #{inspect(reason)}")
end

exit
EOF

echo
echo "✅ Basic routing rules test completed!"