#!/usr/bin/env elixir

# Test script to verify port matching in routing rules

alias ReactiveProxy.Proxy.RoutingRuleMatcher
alias ReactiveProxy.Proxy.HttpUtils

# Test case 1: Rule with explicit port 443
rule1 = %{
  host_pattern: "mule.local:443",
  name: "Test Rule with Port 443"
}

# Test case 2: Rule without port
rule2 = %{
  host_pattern: "mule.local",
  name: "Test Rule without Port"
}

# Request with HTTPS scheme (should default to port 443)
request_https = %{
  host: "mule.local",
  scheme: "https",
  headers: %{"Host" => "mule.local"},
  method: "GET",
  path: "/test"
}

# Request with explicit port in Host header
request_with_port = %{
  host: "mule.local",
  scheme: "https",
  headers: %{"Host" => "mule.local:443"},
  method: "GET",
  path: "/test"
}

# Request with HTTP scheme (should default to port 80)
request_http = %{
  host: "mule.local",
  scheme: "http",
  headers: %{"Host" => "mule.local"},
  method: "GET",
  path: "/test"
}

IO.puts("Testing port matching in routing rules...")
IO.puts("=" |> String.duplicate(50))

# Test 1: HTTPS request against rule with port 443
IO.puts("\nTest 1: HTTPS request (mule.local) against rule 'mule.local:443'")

IO.puts(
  "Request port (extracted): #{inspect(HttpUtils.extract_port_from_request(request_https))}"
)

match1 = RoutingRuleMatcher.host_matches?(rule1, request_https)
IO.puts("Result: #{if match1, do: "✅ MATCH", else: "❌ NO MATCH"}")

# Test 2: HTTPS request with explicit port against rule with port 443
IO.puts("\nTest 2: HTTPS request (mule.local:443) against rule 'mule.local:443'")

IO.puts(
  "Request port (extracted): #{inspect(HttpUtils.extract_port_from_request(request_with_port))}"
)

match2 = RoutingRuleMatcher.host_matches?(rule1, request_with_port)
IO.puts("Result: #{if match2, do: "✅ MATCH", else: "❌ NO MATCH"}")

# Test 3: HTTP request against rule with port 443 (should not match)
IO.puts("\nTest 3: HTTP request (mule.local) against rule 'mule.local:443'")
IO.puts("Request port (extracted): #{inspect(HttpUtils.extract_port_from_request(request_http))}")
match3 = RoutingRuleMatcher.host_matches?(rule1, request_http)
IO.puts("Result: #{if match3, do: "❌ SHOULD NOT MATCH", else: "✅ CORRECTLY NO MATCH"}")

# Test 4: HTTPS request against rule without port (should match any port)
IO.puts("\nTest 4: HTTPS request (mule.local) against rule 'mule.local' (no port)")
match4 = RoutingRuleMatcher.host_matches?(rule2, request_https)
IO.puts("Result: #{if match4, do: "✅ MATCH", else: "❌ NO MATCH"}")

# Test 5: HTTP request against rule without port (should match any port)
IO.puts("\nTest 5: HTTP request (mule.local) against rule 'mule.local' (no port)")
match5 = RoutingRuleMatcher.host_matches?(rule2, request_http)
IO.puts("Result: #{if match5, do: "✅ MATCH", else: "❌ NO MATCH"}")

IO.puts("\n" <> String.duplicate("=", 50))
IO.puts("Summary:")
IO.puts("- Rules with explicit ports now match based on both host AND port")
IO.puts("- HTTPS requests default to port 443 when no port is specified")
IO.puts("- HTTP requests default to port 80 when no port is specified")
IO.puts("- Rules without ports match any port")
