#!/usr/bin/env elixir

IO.puts("\n=== Testing Fixed HTTP/2 with Google ===\n")

# Clear cache for Google
case :ets.info(:http2_support_cache) do
  nil -> IO.puts("Cache table doesn't exist yet")
  _ -> :ets.delete(:http2_support_cache, {"www.google.com", 443})
end

# Test URL
test_url = "https://www.google.com/search?q=test-#{:os.system_time(:millisecond)}"

IO.puts("1. Testing direct TenantHttp2Client request:")
IO.puts("   URL: #{test_url}")

# Headers that might cause issues
headers_with_connection = [
  {"User-Agent", "ReactiveProxy/1.0"},
  {"Accept", "*/*"},
  # This should be filtered out
  {"Connection", "keep-alive"},
  # This should also be filtered out
  {"Proxy-Connection", "keep-alive"}
]

result =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    test_url,
    headers_with_connection,
    nil,
    tenant_id: "test-fixed"
  )

case result do
  {:ok, response} ->
    IO.puts("   ✅ SUCCESS! Protocol: #{response[:protocol]}")
    IO.puts("   Status: #{response[:status]}")
    IO.puts("   Multiplexed: #{response[:multiplexed]}")

  {:error, reason} ->
    IO.puts("   ❌ Failed: #{inspect(reason)}")
end

# Now test through the main adapter (what the proxy uses)
IO.puts("\n2. Testing through HttpClientAdapter (proxy path):")

result2 =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    test_url,
    headers_with_connection,
    nil,
    tenant_id: "test-proxy"
  )

case result2 do
  {:ok, response} ->
    IO.puts("   ✅ SUCCESS! Protocol: #{response.private[:protocol_version]}")
    IO.puts("   Status: #{response.status}")

    # Check if it's actually using HTTP/2
    if response.private[:protocol_version] == "HTTP/2" do
      IO.puts("   🎉 HTTP/2 is working through the proxy!")
    else
      IO.puts("   ⚠️  Fell back to #{response.private[:protocol_version]}")
    end

  {:error, reason} ->
    IO.puts("   ❌ Failed: #{inspect(reason)}")
end
