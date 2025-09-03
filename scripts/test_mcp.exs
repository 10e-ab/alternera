# Test script for MCP tool
# Run with: mix run test_mcp.exs

alias ReactiveProxy.Mcp.ProxyTools
alias ReactiveProxy.Proxy.{ProxyRequest, ProxyResponse}

# First, let's create some test data if needed
IO.puts("Creating test proxy data...")

# Create a few test requests with responses
test_requests = [
  %{
    method: "GET",
    url: "https://api.example.com/users",
    headers: %{"content-type" => "application/json", "authorization" => "Bearer token123"},
    query_params: %{"page" => "1", "limit" => "10"},
    text_body: nil,
    content_type: "application/json",
    body_size: 0,
    storage_type: :inline_text,
    client_ip: "192.168.1.1",
    user_agent: "Mozilla/5.0",
    requested_at: DateTime.utc_now()
  },
  %{
    method: "POST",
    url: "https://api.example.com/users",
    headers: %{"content-type" => "application/json"},
    query_params: %{},
    text_body: ~s({"name": "John Doe", "email": "john@example.com"}),
    content_type: "application/json",
    body_size: 50,
    storage_type: :inline_text,
    client_ip: "192.168.1.2",
    user_agent: "curl/7.68.0",
    requested_at: DateTime.utc_now() |> DateTime.add(-60, :second)
  },
  %{
    method: "GET",
    url: "https://google.com/search",
    headers: %{"accept" => "text/html"},
    query_params: %{"q" => "elixir phoenix"},
    text_body: nil,
    content_type: nil,
    body_size: 0,
    storage_type: :inline_text,
    client_ip: "192.168.1.3",
    user_agent: "Chrome/91.0",
    requested_at: DateTime.utc_now() |> DateTime.add(-120, :second)
  }
]

# Create requests and responses
created_requests =
  Enum.map(test_requests, fn request_attrs ->
    case ProxyRequest.create(request_attrs, actor: :system, authorize?: false) do
      {:ok, request} ->
        IO.puts("Created request: #{request.method} #{request.url}")

        # Create a response for this request
        response_attrs = %{
          request_id: request.id,
          status_code: Enum.random([200, 201, 404, 500]),
          headers: %{"content-type" => "application/json"},
          text_body: ~s({"status": "ok", "data": []}),
          content_type: "application/json",
          body_size: 30,
          storage_type: :inline_text,
          response_time_ms: Enum.random(50..500),
          retry_count: 0,
          responded_at: DateTime.utc_now()
        }

        case ProxyResponse.create(response_attrs, actor: :system, authorize?: false) do
          {:ok, response} ->
            IO.puts("  -> Response: #{response.status_code} (#{response.response_time_ms}ms)")

          {:error, error} ->
            IO.puts("  -> Failed to create response: #{inspect(error)}")
        end

        request

      {:error, error} ->
        IO.puts("Failed to create request: #{inspect(error)}")
        nil
    end
  end)
  |> Enum.filter(&(&1 != nil))

IO.puts("\n" <> String.duplicate("=", 50))
IO.puts("Testing MCP Tool")
IO.puts(String.duplicate("=", 50) <> "\n")

# Test 1: Get all requests (no filters)
IO.puts("Test 1: Get all requests (limit 10)")
IO.puts(String.duplicate("-", 30))

case Ash.run_action(ProxyTools, :get_proxy_requests, %{limit: 10}) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} requests")

    Enum.each(results, fn req ->
      status = if req[:response], do: "#{req.response.status_code}", else: "pending"
      IO.puts("  - #{req.method} #{req.url} -> #{status}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test 2: Filter by method
IO.puts("\nTest 2: Filter by GET method")
IO.puts(String.duplicate("-", 30))

case ProxyTools.get_proxy_requests(%{methods: ["GET"], limit: 10}, %{}) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} GET requests")

    Enum.each(results, fn req ->
      IO.puts("  - #{req.method} #{req.url}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test 3: Filter by URL contains
IO.puts("\nTest 3: Filter by URL containing 'api' or 'google'")
IO.puts(String.duplicate("-", 30))

case ProxyTools.get_proxy_requests(%{url_contains: "api|google", limit: 10}, %{}) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} matching requests")

    Enum.each(results, fn req ->
      IO.puts("  - #{req.url}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test 4: Filter by status code
IO.puts("\nTest 4: Filter by 2xx status codes")
IO.puts(String.duplicate("-", 30))

case ProxyTools.get_proxy_requests(%{status: "2xx", limit: 10}, %{}) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} requests with 2xx responses")

    Enum.each(results, fn req ->
      status = if req[:response], do: "#{req.response.status_code}", else: "pending"
      IO.puts("  - #{req.url} -> #{status}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test 5: Filter by response time
IO.puts("\nTest 5: Filter by response time > 100ms")
IO.puts(String.duplicate("-", 30))

case ProxyTools.get_proxy_requests(%{response_time_min: 100, limit: 10}, %{}) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} slow requests")

    Enum.each(results, fn req ->
      time = if req[:response], do: "#{req.response.response_time_ms}ms", else: "N/A"
      IO.puts("  - #{req.url} -> #{time}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test 6: Complex filter
IO.puts("\nTest 6: Complex filter (POST methods with JSON headers)")
IO.puts(String.duplicate("-", 30))

case ProxyTools.get_proxy_requests(
       %{
         methods: ["POST"],
         headers_contain: "json",
         limit: 10
       },
       %{}
     ) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} matching requests")

    Enum.each(results, fn req ->
      IO.puts("  - #{req.method} #{req.url}")
      IO.puts("    Headers: #{inspect(req.headers)}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

IO.puts("\n" <> String.duplicate("=", 50))
IO.puts("Testing complete!")
