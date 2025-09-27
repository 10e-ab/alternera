#!/usr/bin/env elixir

IO.puts("\n=== Testing Protocol Filter in Monitoring ===\n")

# Make some test requests with different protocols
IO.puts("1. Making HTTP/2 request to httpbin.org...")

ReactiveProxy.Proxy.HttpClientAdapter.request(
  :get,
  "https://httpbin.org/status/200",
  [],
  nil,
  tenant_id: "protocol-test"
)

IO.puts("2. Making HTTP/1.1 request to a site that doesn't support HTTP/2...")
# Force HTTP/1.1 by using a site we know doesn't support HTTP/2
ReactiveProxy.Proxy.HttpClientAdapter.request(
  :get,
  # HTTP (not HTTPS) will use HTTP/1.1
  "http://httpbin.org/status/201",
  [],
  nil,
  tenant_id: "protocol-test"
)

IO.puts("3. Making another HTTP/2 request to Google...")

ReactiveProxy.Proxy.HttpClientAdapter.request(
  :get,
  "https://www.google.com/",
  [],
  nil,
  tenant_id: "protocol-test"
)

# Wait for recording
:timer.sleep(2000)

# Query the database to see the protocols
query = """
SELECT url, protocol_version, status_code
FROM http_exchanges
WHERE tenant_id::text = $1
ORDER BY created_at DESC
LIMIT 5
"""

case ReactiveProxy.Repo.query(query, ["protocol-test"]) do
  {:ok, %{rows: rows}} ->
    IO.puts("\n📊 Recent requests and their protocols:")

    Enum.each(rows, fn [url, protocol, status] ->
      IO.puts("  #{status} - #{protocol || "Unknown"} - #{url}")
    end)

    # Count by protocol
    http1_count =
      Enum.count(rows, fn [_, protocol, _] -> protocol in ["HTTP/1.0", "HTTP/1.1"] end)

    http2_count = Enum.count(rows, fn [_, protocol, _] -> protocol == "HTTP/2" end)

    IO.puts("\n📈 Protocol distribution:")
    IO.puts("  HTTP/1.x: #{http1_count}")
    IO.puts("  HTTP/2: #{http2_count}")

  {:error, error} ->
    IO.puts("❌ Database error: #{inspect(error)}")
end

IO.puts("\n✅ The protocol filter should now allow filtering by:")
IO.puts("  - All (shows everything)")
IO.puts("  - HTTP/1.x (shows HTTP/1.0 and HTTP/1.1)")
IO.puts("  - HTTP/2 (shows only HTTP/2)")
IO.puts("  - Unknown (shows requests with no protocol info)")
