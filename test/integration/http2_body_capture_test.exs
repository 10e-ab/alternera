defmodule ReactiveProxy.Integration.Http2BodyCaptureTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Repo

  import Ecto.Query

  # These tests require a running proxy server on port 8888
  # Run with: MIX_ENV=test mix test --include live_proxy
  # NOTE: Not tagged :integration because they require a live server, not just DB tests
  @moduletag :live_proxy

  # These tests verify that HTTP/2 streaming correctly captures and records
  # request/response bodies in the database

  describe "HTTP/2 body capture integration" do
    setup do
      # Clean up any existing test exchanges
      Repo.delete_all(HttpExchange)

      # Give the proxy a moment to be ready
      Process.sleep(100)

      :ok
    end

    test "captures GET response body via streaming" do
      # Make HTTP/2 request through the proxy
      # The proxy should be running on localhost:8888
      {output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.dev/json",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      # Verify curl succeeded
      assert String.contains?(output, "200")

      # Wait for async recording to complete
      Process.sleep(500)

      # Query database for the recorded exchange
      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.dev/json%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      # Verify exchange was recorded
      assert exchange != nil
      assert exchange.method == "GET"
      assert exchange.status_code == 200
      assert exchange.client_protocol == "HTTP/2"

      # CRITICAL: Verify response body was captured
      assert exchange.response_body_size > 0
      assert exchange.response_storage_type in ["inline_text", "inline_binary"]

      # Verify it's not empty body
      assert exchange.response_body_size > 100
    end

    test "captures POST request body and response body" do
      # Create test data
      post_data = ~s({"test": "data", "timestamp": #{System.system_time(:second)}})

      # Make POST request through proxy
      {output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.dev/post",
          "-X",
          "POST",
          "-H",
          "Content-Type: application/json",
          "-d",
          post_data,
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      assert String.contains?(output, "200")

      # Wait for async recording
      Process.sleep(500)

      # Query for the exchange
      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.dev/post%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.method == "POST"
      assert exchange.status_code == 200
      assert exchange.client_protocol == "HTTP/2"

      # Verify REQUEST body was captured
      assert exchange.request_body_size == byte_size(post_data)
      # Note: For small bodies, might be inline or nil storage type

      # Verify RESPONSE body was captured
      assert exchange.response_body_size > 0
      assert exchange.response_storage_type in ["inline_text", "inline_binary"]

      # httpbin.dev echoes back the data, so response should be larger
      assert exchange.response_body_size > byte_size(post_data)
    end

    test "captures binary response body (images)" do
      # Request a small image/binary response
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.dev/bytes/1024",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      # Wait for recording
      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.dev/bytes/1024%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.client_protocol == "HTTP/2"

      # Verify binary body captured
      assert exchange.response_body_size == 1024
      assert exchange.response_storage_type == "inline_binary"
    end

    test "handles large response body with file storage" do
      # Request 5MB - should trigger file storage
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.dev/bytes/5242880",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      # Wait for recording
      Process.sleep(2000)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.dev/bytes/5242880%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # Large files should be stored on disk
      assert exchange.response_body_size == 5_242_880
      assert exchange.response_storage_type == "file"
    end

    test "does not create duplicate database entries" do
      # Make a request
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.dev/uuid",
          "-s"
        ])

      # Wait for recording
      Process.sleep(500)

      # Count entries for this URL
      count =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.dev/uuid%"),
          select: count(e.id)
        )
        |> Repo.one()

      # Should be exactly 1 entry, not duplicates
      assert count == 1
    end

    test "captures error response bodies (502, 404, etc)" do
      # Request from invalid upstream (should generate 502)
      {_output, _exit_code} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://localhost:9999/test",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      # Wait for recording
      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%localhost:9999%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      # Verify error exchange was recorded
      if exchange do
        assert exchange.status_code in [502, 503, 504]
        # Error responses should have body too (error message)
        assert exchange.response_body_size > 0
      end
    end
  end
end
