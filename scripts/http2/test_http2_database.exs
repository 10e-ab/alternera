#!/usr/bin/env elixir

# Test that HTTP/2 is properly recorded in the database
IO.puts("\n=== Testing HTTP/2 Database Recording ===\n")

# Clear any cache entries for Google
:ets.delete(:http2_support_cache, {"www.google.com", 443})
IO.puts("Cleared HTTP/2 cache for Google")

# Make a unique request URL so we can identify it
unique_path = "/test-http2-#{:os.system_time(:millisecond)}"
test_url = "https://www.google.com#{unique_path}"

IO.puts("Making request to: #{test_url}")

# Make request through the proxy adapter (simulating what the proxy server does)
case ReactiveProxy.Proxy.HttpClientAdapter.request(
       :get,
       test_url,
       [],
       nil,
       tenant_id: "test-http2"
     ) do
  {:ok, response} ->
    IO.puts("✅ Request completed")
    IO.puts("  Status: #{response.status}")
    IO.puts("  Protocol (from response): #{response.private[:protocol_version]}")

    # Simulate recording the exchange
    prepared_request = %{
      method: "GET",
      url: test_url,
      headers: %{},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "HTTP/2 Test Client",
      requested_at: DateTime.utc_now(),
      proxy_user_id: nil,
      tenant_id: "test-http2",
      auth_method: nil,
      auth_ip: nil,
      routing_rules_applied: false,
      matching_rules: [],
      temp_request_id: Ecto.UUID.generate()
    }

    # Record the exchange
    ReactiveProxy.Proxy.HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response,
      # response_time_ms
      100,
      # retry_count
      0
    )

    # Wait for async recording
    :timer.sleep(2000)

    # Query the database
    query = """
    SELECT url, protocol_version, alpn_protocol, http2_multiplexed, connection_reused
    FROM http_exchanges
    WHERE url = $1
    ORDER BY created_at DESC
    LIMIT 1
    """

    case ReactiveProxy.Repo.query(query, [test_url]) do
      {:ok, %{rows: [[url, protocol, alpn, multiplexed, reused]]}} ->
        IO.puts("\n📊 Database Record:")
        IO.puts("  URL: #{url}")
        IO.puts("  Protocol: #{protocol || "NULL"}")
        IO.puts("  ALPN: #{alpn || "NULL"}")
        IO.puts("  Multiplexed: #{multiplexed}")
        IO.puts("  Connection Reused: #{reused}")

        if protocol == "HTTP/2" do
          IO.puts("\n✅ SUCCESS! HTTP/2 is properly recorded in the database!")
        else
          IO.puts("\n❌ FAIL: Expected HTTP/2 but got #{protocol}")
        end

      {:ok, %{rows: []}} ->
        IO.puts("\n❌ No record found in database")

      {:error, error} ->
        IO.puts("\n❌ Database error: #{inspect(error)}")
    end

  {:error, reason} ->
    IO.puts("❌ Request failed: #{inspect(reason)}")
end
