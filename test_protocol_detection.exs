# Test script for protocol detection and per-host pools

IO.puts("Testing Protocol Detection and Per-Host Pools\n")
IO.puts("=" |> String.duplicate(50))

# Test configuration
tenant_id = "test-tenant"

test_cases = [
  {"https://www.google.com", "Google (known HTTP/2 issues)"},
  {"https://httpbin.org/get", "httpbin.org (HTTP/2 friendly)"},
  {"https://example.com", "example.com"},
  {"http://httpbin.org/get", "httpbin.org (plain HTTP)"}
]

Enum.each(test_cases, fn {url, description} ->
  IO.puts("\n#{description}")
  IO.puts("URL: #{url}")
  IO.puts("-" |> String.duplicate(40))

  uri = URI.parse(url)

  # Check protocol detection
  protocol =
    ReactiveProxy.Proxy.ProtocolCache.get_protocol(
      String.to_atom(uri.scheme || "http"),
      uri.host,
      uri.port || if(uri.scheme == "https", do: 443, else: 80)
    )

  IO.puts("Detected protocol: #{protocol}")

  # Make a test request
  try do
    start_time = System.monotonic_time(:millisecond)

    result =
      ReactiveProxy.Proxy.MintPoolHttpClient.request(
        :get,
        url,
        [],
        nil,
        tenant_id: tenant_id,
        timeout: 10_000
      )

    duration = System.monotonic_time(:millisecond) - start_time

    case result do
      {:ok, response} ->
        status = Map.get(response, :status, 0)
        private = Map.get(response, :private, %{})
        IO.puts("✓ Success! Status: #{status}, Time: #{duration}ms")
        IO.puts("  Protocol used: #{Map.get(private, :protocol_version, "unknown")}")
        IO.puts("  Connection type: #{Map.get(private, :connection_type, "unknown")}")

      {:error, reason} ->
        IO.puts("✗ Failed: #{inspect(reason)}")
    end
  rescue
    e ->
      IO.puts("✗ Exception: #{inspect(e)}")
  end
end)

IO.puts("\n" <> ("=" |> String.duplicate(50)))
IO.puts("Cache Statistics:")
stats = ReactiveProxy.Proxy.ProtocolCache.get_stats()
IO.inspect(stats, pretty: true)
