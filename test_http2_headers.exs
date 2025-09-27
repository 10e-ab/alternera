#!/usr/bin/env elixir

# Test what headers are being sent that cause protocol_error
IO.puts("\n=== Testing HTTP/2 Headers to Google ===\n")

# Clear cache
:ets.delete(:http2_support_cache, {"www.google.com", 443})

# Enable debug logging
Logger.configure(level: :debug)

# Test with minimal headers first
test_url = "https://www.google.com/"
IO.puts("Testing: #{test_url}")

# Make a direct HTTP/2 request through TenantHttp2Client
result =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    test_url,
    # Minimal headers
    [],
    nil,
    tenant_id: "test-headers"
  )

case result do
  {:ok, response} ->
    IO.puts("✅ Success! Protocol: #{response[:protocol]}")

  {:error, reason} ->
    IO.puts("❌ Failed: #{inspect(reason)}")
end

# Now test with common browser headers
IO.puts("\nTesting with browser-like headers...")

browser_headers = [
  {"User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"},
  {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"},
  {"Accept-Language", "en-US,en;q=0.9"},
  {"Accept-Encoding", "gzip, deflate, br"},
  # This might be the problem!
  {"Connection", "keep-alive"}
]

result2 =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    test_url,
    browser_headers,
    nil,
    tenant_id: "test-headers-browser"
  )

case result2 do
  {:ok, response} ->
    IO.puts("✅ Success with browser headers! Protocol: #{response[:protocol]}")

  {:error, reason} ->
    IO.puts("❌ Failed with browser headers: #{inspect(reason)}")
end

# Test without Connection header
IO.puts("\nTesting without Connection header...")

clean_headers = [
  {"User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"},
  {"Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"},
  {"Accept-Language", "en-US,en;q=0.9"},
  {"Accept-Encoding", "gzip, deflate, br"}
]

result3 =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    test_url,
    clean_headers,
    nil,
    tenant_id: "test-headers-clean"
  )

case result3 do
  {:ok, response} ->
    IO.puts("✅ Success without Connection header! Protocol: #{response[:protocol]}")

  {:error, reason} ->
    IO.puts("❌ Failed without Connection header: #{inspect(reason)}")
end
