# Create test data for MCP filter testing
{:ok, _} = Application.ensure_all_started(:reactive_proxy)

IO.puts("Creating test proxy requests...")

# Create some test requests
test_requests = [
  %{
    method: "GET",
    url: "https://api.example.com/users",
    headers: %{"content-type" => "application/json", "authorization" => "Bearer token123"},
    query_params: %{"page" => "1", "limit" => "10"},
    text_body: "test request body",
    body_size: 1024,
    content_type: "application/json",
    requested_at: DateTime.utc_now(),
    client_ip: "127.0.0.1"
  },
  %{
    method: "POST",
    url: "https://api.test.com/data",
    headers: %{"content-type" => "application/json"},
    query_params: %{},
    text_body: "another test body with some data",
    body_size: 2048,
    content_type: "application/json",
    requested_at: DateTime.add(DateTime.utc_now(), -60, :second),
    client_ip: "127.0.0.1"
  },
  %{
    method: "GET",
    url: "https://example.org/api/items",
    headers: %{"accept" => "text/html"},
    query_params: %{"search" => "test"},
    text_body: nil,
    body_size: 0,
    content_type: nil,
    requested_at: DateTime.add(DateTime.utc_now(), -120, :second),
    client_ip: "192.168.1.1"
  }
]

Enum.each(test_requests, fn req_attrs ->
  case ReactiveProxy.Proxy.ProxyRequest.create(req_attrs, actor: :system, authorize?: false) do
    {:ok, request} ->
      IO.puts("✓ Created request: #{request.method} #{request.url}")

      # Add a response for some requests
      if Enum.random([true, false]) do
        response_attrs = %{
          request_id: request.id,
          status_code: Enum.random([200, 201, 400, 404, 500]),
          headers: %{"content-type" => "application/json"},
          text_body: "response body content",
          body_size: Enum.random(100..5000),
          content_type: "application/json",
          response_time_ms: Enum.random(50..2000),
          responded_at: DateTime.utc_now()
        }

        case ReactiveProxy.Proxy.ProxyResponse.create(response_attrs,
               actor: :system,
               authorize?: false
             ) do
          {:ok, response} ->
            IO.puts(
              "  └─ Added response: #{response.status_code} (#{response.response_time_ms}ms)"
            )

          {:error, error} ->
            IO.puts("  └─ Failed to add response: #{inspect(error)}")
        end
      end

    {:error, error} ->
      IO.puts("✗ Failed to create request: #{inspect(error)}")
  end
end)

IO.puts("\n✅ Test data created!")
