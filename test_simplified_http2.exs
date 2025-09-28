#!/usr/bin/env elixir

require Logger

# Enable debug logging
Logger.configure(level: :debug)

IO.puts("\n=== Testing Simplified HTTP/2 Implementation ===\n")

# Test with ACME tenant (configured for HTTP/1.1 only)
acme_tenant_id = "88db662f-f514-439a-b1cc-11c0c67085bb"

IO.puts("1. Testing ACME tenant (HTTP/1.1 preference):")
IO.puts("   Fetching settings...")
settings = ReactiveProxy.SettingsCache.get_settings(acme_tenant_id)
IO.puts("   Protocol preference: #{inspect(settings.protocol_preference)}")

IO.puts("\n   Making request to Google...")

{:ok, response} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://www.google.com/",
    [],
    nil,
    tenant_id: acme_tenant_id,
    timeout: 10_000
  )

protocol = get_in(response.private, [:protocol_version]) || "Unknown"
IO.puts("   Response protocol: #{protocol}")
IO.puts("   Expected: HTTP/1.1 (forced by tenant setting)")

# Test with a different tenant that allows HTTP/2
IO.puts("\n2. Testing default tenant (auto protocol):")

{:ok, response2} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://www.google.com/",
    [],
    nil,
    tenant_id: "default",
    timeout: 10_000
  )

protocol2 = get_in(response2.private, [:protocol_version]) || "Unknown"
IO.puts("   Response protocol: #{protocol2}")
IO.puts("   Expected: HTTP/2 or HTTP/1.1 (auto-negotiated)")

# Test pool statistics
IO.puts("\n3. Checking pool statistics:")
stats = ReactiveProxy.Proxy.TenantPoolHttpClient.get_stats()
IO.inspect(stats, pretty: true, limit: 5)

IO.puts("\n=== Test Complete ===")
