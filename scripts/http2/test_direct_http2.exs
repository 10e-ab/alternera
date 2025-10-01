#!/usr/bin/env elixir

IO.puts("\n=== Testing Direct HTTP/2 (bypassing proxy adapter) ===\n")

# Test directly with TenantHttp2Client
url = "https://www.google.com/direct-test-#{:os.system_time(:millisecond)}"

result =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    url,
    # No headers
    [],
    nil,
    tenant_id: "direct-test"
  )

case result do
  {:ok, response} ->
    IO.puts("✅ Direct HTTP/2 SUCCESS!")
    IO.puts("   Protocol: #{response[:protocol]}")
    IO.puts("   Status: #{response[:status]}")

  {:error, reason} ->
    IO.puts("❌ Direct HTTP/2 failed: #{inspect(reason)}")
end

# Now test a site that definitely supports HTTP/2
IO.puts("\n=== Testing HTTP/2 with cloudflare.com ===")

cf_url = "https://www.cloudflare.com/"

result2 =
  ReactiveProxy.Proxy.TenantHttp2Client.request(
    :get,
    cf_url,
    [],
    nil,
    tenant_id: "cloudflare-test"
  )

case result2 do
  {:ok, response} ->
    IO.puts("✅ Cloudflare HTTP/2 SUCCESS!")
    IO.puts("   Protocol: #{response[:protocol]}")
    IO.puts("   Status: #{response[:status]}")

  {:error, reason} ->
    IO.puts("❌ Cloudflare failed: #{inspect(reason)}")
end
