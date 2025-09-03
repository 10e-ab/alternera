#!/usr/bin/env elixir

# Test script for mock/replay functionality
IO.puts("Testing Mock/Replay Functionality...")
IO.puts("=" <> String.duplicate("=", 50))

# Start the application
{:ok, _} = Application.ensure_all_started(:reactive_proxy)

# Test with the request ID you provided
test_request_id = "3e0ab82a-5952-4f67-907c-266cfff9a551"

IO.puts("\n1. Testing with existing request ID: #{test_request_id}")
IO.puts("-" <> String.duplicate("-", 50))

# Test the MockReplay module directly
case ReactiveProxy.Proxy.MockReplay.get_mocked_response(test_request_id) do
  {:ok, mock_response} ->
    IO.puts("✅ Successfully retrieved mocked response!")
    IO.puts("   Status Code: #{mock_response.status_code}")
    IO.puts("   Original URL: #{mock_response.metadata.original_url}")
    IO.puts("   Original Method: #{mock_response.metadata.original_method}")
    IO.puts("   Original Timestamp: #{mock_response.metadata.original_timestamp}")

    if mock_response.metadata.original_response_time_ms do
      IO.puts("   Original Response Time: #{mock_response.metadata.original_response_time_ms}ms")
    end

    IO.puts("\n   Response Headers:")

    Enum.each(mock_response.headers, fn {key, value} ->
      IO.puts("     #{key}: #{inspect(value)}")
    end)

    IO.puts("\n   Response Body (first 200 chars):")

    body_preview =
      case mock_response.body do
        nil -> "(no body)"
        "" -> "(empty body)"
        body when is_binary(body) -> String.slice(body, 0, 200)
        _ -> inspect(mock_response.body)
      end

    IO.puts("     #{body_preview}")

  {:error, :request_not_found, message} ->
    IO.puts("❌ Request not found: #{message}")

  {:error, :response_not_found, message} ->
    IO.puts("⚠️  Request found but no response: #{message}")

  {:error, _reason, message} ->
    IO.puts("❌ Error: #{message}")
end

# Test with a non-existent request ID
IO.puts("\n2. Testing with non-existent request ID")
IO.puts("-" <> String.duplicate("-", 50))

fake_id = "00000000-0000-0000-0000-000000000000"

case ReactiveProxy.Proxy.MockReplay.get_mocked_response(fake_id) do
  {:ok, _} ->
    IO.puts("❓ Unexpectedly found a response for fake ID")

  {:error, :request_not_found, message} ->
    IO.puts("✅ Correctly returned error for non-existent ID: #{message}")

  {:error, _, message} ->
    IO.puts("⚠️  Got error: #{message}")
end

# Test header detection
IO.puts("\n3. Testing header detection")
IO.puts("-" <> String.duplicate("-", 50))

test_headers = [
  %{"reactive-mock-requestid" => "test-id-1"},
  %{"REACTIVE-MOCK-REQUESTID" => "test-id-2"},
  %{"Reactive-Mock-RequestId" => "test-id-3"},
  %{"other-header" => "value"}
]

Enum.each(test_headers, fn headers ->
  case ReactiveProxy.Proxy.MockReplay.check_mock_header(headers) do
    {:mock, request_id} ->
      IO.puts("✅ Found mock header with ID: #{request_id}")

    :no_mock ->
      IO.puts("   No mock header in: #{inspect(headers)}")
  end
end)

# Create a test request/response pair for testing
IO.puts("\n4. Creating test data for mock/replay")
IO.puts("-" <> String.duplicate("-", 50))

# Create a test request
test_request_attrs = %{
  method: "GET",
  url: "https://test.example.com/api/test",
  headers: %{"content-type" => "application/json", "host" => "test.example.com"},
  query_params: %{"test" => "true"},
  text_body: "{\"test\": \"request\"}",
  body_size: 19,
  content_type: "application/json",
  storage_type: :inline_text,
  requested_at: DateTime.utc_now(),
  client_ip: "127.0.0.1",
  user_agent: "MockReplayTest/1.0"
}

case ReactiveProxy.Proxy.ProxyRequest.create(test_request_attrs, actor: :system, authorize?: false) do
  {:ok, request} ->
    IO.puts("✅ Created test request with ID: #{request.id}")

    # Create a test response
    test_response_attrs = %{
      request_id: request.id,
      status_code: 200,
      headers: %{"content-type" => "application/json", "server" => "MockTest/1.0"},
      text_body: "{\"result\": \"success\", \"data\": \"test response\"}",
      body_size: 47,
      content_type: "application/json",
      storage_type: :inline_text,
      response_time_ms: 123,
      retry_count: 0,
      responded_at: DateTime.utc_now()
    }

    case ReactiveProxy.Proxy.ProxyResponse.create(test_response_attrs,
           actor: :system,
           authorize?: false
         ) do
      {:ok, response} ->
        IO.puts("✅ Created test response for request #{request.id}")

        # Now test retrieving it
        IO.puts("\n   Testing retrieval of newly created mock data...")

        case ReactiveProxy.Proxy.MockReplay.get_mocked_response(request.id) do
          {:ok, mock_response} ->
            IO.puts("   ✅ Successfully retrieved mock response!")
            IO.puts("      Status: #{mock_response.status_code}")
            IO.puts("      Body: #{mock_response.body}")

            # Test creating Req.Response
            req_response = ReactiveProxy.Proxy.MockReplay.create_req_response(mock_response)
            IO.puts("   ✅ Successfully created Req.Response struct")
            IO.puts("      Req.Response status: #{req_response.status}")

          {:error, _, message} ->
            IO.puts("   ❌ Failed to retrieve: #{message}")
        end

      {:error, error} ->
        IO.puts("❌ Failed to create test response: #{inspect(error)}")
    end

  {:error, error} ->
    IO.puts("❌ Failed to create test request: #{inspect(error)}")
end

IO.puts("\n" <> String.duplicate("=", 50))
IO.puts("Testing complete!")
IO.puts("\nTo test with curl:")
IO.puts("curl -X GET -H \"REACTIVE-MOCK-REQUESTID: <request-id>\" http://localhost:8888/any-url")
IO.puts("\nExample with the test request ID:")
IO.puts("curl -X GET -H \"REACTIVE-MOCK-REQUESTID: #{test_request_id}\" http://localhost:8888/test")
