#!/usr/bin/env elixir

# Test script to verify timeout configuration

IO.puts("\n📊 Testing Proxy Timeout Configuration")
IO.puts("=" <> String.duplicate("=", 50))

# Get default timeouts
default_timeouts = Application.get_env(:reactive_proxy, :timeouts, [])

IO.puts("\n📋 Current timeout configuration:")
IO.puts("  Initial Request: #{Keyword.get(default_timeouts, :initial_request, 30_000)}ms")
IO.puts("  Request Headers: #{Keyword.get(default_timeouts, :request_headers, 10_000)}ms")
IO.puts("  Request Body: #{Keyword.get(default_timeouts, :request_body, 60_000)}ms")
IO.puts("  Request Chunk: #{Keyword.get(default_timeouts, :request_chunk, 30_000)}ms")
IO.puts("  Upstream Response: #{Keyword.get(default_timeouts, :upstream_response, 600_000)}ms")
IO.puts("  Upstream Pool: #{Keyword.get(default_timeouts, :upstream_pool, 5_000)}ms")
IO.puts("  Upstream Connect: #{Keyword.get(default_timeouts, :upstream_connect, 30_000)}ms")
IO.puts("  Tunnel Idle: #{Keyword.get(default_timeouts, :tunnel_idle, 30_000)}ms")
IO.puts("  Connection Idle: #{Keyword.get(default_timeouts, :connection_idle, 600_000)}ms")

# Test overriding a timeout
IO.puts("\n🧪 Testing timeout override...")

# Save original config
original_config = Application.get_env(:reactive_proxy, :timeouts, [])

# Override with shorter timeout
test_timeouts = Keyword.put(original_config, :upstream_response, 5_000)
Application.put_env(:reactive_proxy, :timeouts, test_timeouts)

new_upstream_timeout = Application.get_env(:reactive_proxy, :timeouts, [])
  |> Keyword.get(:upstream_response, 600_000)

if new_upstream_timeout == 5_000 do
  IO.puts("✅ Successfully overridden upstream_response timeout to 5000ms")
else
  IO.puts("❌ Failed to override timeout: got #{new_upstream_timeout}ms")
end

# Restore original config
Application.put_env(:reactive_proxy, :timeouts, original_config)

IO.puts("\n✅ Timeout configuration test complete!")