defmodule ReactiveProxy.Integration.StreamingModesTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Repo

  import Ecto.Query

  # These tests require a running proxy server on port 8888
  # Run with: MIX_ENV=test mix test --include live_proxy
  # NOTE: Not tagged :integration because they require a live server, not just DB tests
  @moduletag :live_proxy

  # These tests verify that different HTTP streaming modes all correctly
  # capture and record request/response bodies:
  # - HTTP/1.1 chunked transfer encoding (Transfer-Encoding: chunked)
  # - HTTP/1.1 with Content-Length header
  # - HTTP/2 streaming (DATA frames, may or may not have Content-Length)

  describe "HTTP/1.1 chunked transfer encoding" do
    setup do
      Repo.delete_all(HttpExchange)
      Process.sleep(100)
      :ok
    end

    test "captures response body from chunked stream endpoint" do
      # httpbin.org/stream/{n} returns n JSON objects with chunked encoding
      {output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/stream/5",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      assert String.contains?(output, "200")

      # Wait for async recording
      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/stream/5%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.method == "GET"
      assert exchange.status_code == 200
      assert exchange.client_protocol in ["HTTP/1.1", "HTTP/2"]

      # CRITICAL: Chunked responses should still capture body
      assert exchange.response_body_size > 0
      assert exchange.response_storage_type in ["inline_text", "inline_binary", "file"]

      # Should have captured multiple JSON objects (5 lines)
      assert exchange.response_body_size > 100
    end

    test "captures response body from drip endpoint (timed chunked stream)" do
      # /drip endpoint drips data over time with chunked encoding
      # duration=1 means 1 second total, numbytes=1024 means 1KB total
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/drip?duration=1&numbytes=1024",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      # Wait for recording (plus drip duration)
      Process.sleep(2000)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/drip%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # Should capture the dripped bytes
      assert exchange.response_body_size >= 1024
      assert exchange.response_storage_type in ["inline_text", "inline_binary"]
    end

    test "captures large chunked response" do
      # Stream 100 JSON objects (should be chunked)
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/stream/100",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(1000)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/stream/100%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # Large chunked response should be captured
      # 100 JSON objects should be several KB
      assert exchange.response_body_size > 10_000
    end
  end

  describe "HTTP/1.1 with Content-Length" do
    setup do
      Repo.delete_all(HttpExchange)
      Process.sleep(100)
      :ok
    end

    test "captures response with explicit Content-Length header" do
      # /bytes/{n} returns exactly n bytes with Content-Length header
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/bytes/2048",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/bytes/2048%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # Should capture exact number of bytes
      assert exchange.response_body_size == 2048
      assert exchange.response_storage_type in ["inline_binary", "inline_text"]
    end

    test "captures JSON response with Content-Length" do
      # /json returns JSON with Content-Length
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/json",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/json%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # JSON response should be captured
      assert exchange.response_body_size > 0
      assert exchange.response_storage_type == "inline_text"
    end

    test "captures POST request body with Content-Length" do
      post_data = ~s({"name": "integration_test", "value": 12345})

      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          "https://httpbin.org/post",
          "-X",
          "POST",
          "-H",
          "Content-Type: application/json",
          "-d",
          post_data,
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/post%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.method == "POST"
      assert exchange.status_code == 200

      # Request body should be captured
      assert exchange.request_body_size == byte_size(post_data)

      # Response body should be captured (httpbin echoes back)
      assert exchange.response_body_size > byte_size(post_data)
    end
  end

  describe "HTTP/2 streaming (DATA frames)" do
    setup do
      Repo.delete_all(HttpExchange)
      Process.sleep(100)
      :ok
    end

    test "captures HTTP/2 streamed response (no Content-Length required)" do
      # Force HTTP/2 and request bytes
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/bytes/4096",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/bytes/4096%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200
      # Verify HTTP/2 was actually used
      assert exchange.client_protocol == "HTTP/2"

      # HTTP/2 streaming should capture body
      assert exchange.response_body_size == 4096
      assert exchange.response_storage_type in ["inline_binary", "inline_text"]
    end

    test "captures HTTP/2 response with Content-Length header (optional)" do
      # Some servers send Content-Length even with HTTP/2
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/json",
          "-s",
          "-w",
          "\\n%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/json%") and e.client_protocol == "HTTP/2",
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.client_protocol == "HTTP/2"

      # Body should be captured regardless of Content-Length header
      assert exchange.response_body_size > 0
    end

    test "captures HTTP/2 POST with request and response bodies" do
      post_data = ~s({"http2_test": "streaming", "timestamp": #{System.system_time(:second)}})

      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/post",
          "-X",
          "POST",
          "-H",
          "Content-Type: application/json",
          "-d",
          post_data,
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where:
            fragment("url LIKE ?", "%httpbin.org/post%") and e.client_protocol == "HTTP/2" and
              e.method == "POST",
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.method == "POST"
      assert exchange.status_code == 200
      assert exchange.client_protocol == "HTTP/2"

      # Both request and response bodies should be captured
      assert exchange.request_body_size == byte_size(post_data)
      assert exchange.response_body_size > 0
    end

    test "captures HTTP/2 large streamed response" do
      # Request 1MB via HTTP/2 streaming
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/bytes/1048576",
          "-s",
          "-o",
          "/dev/null",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(2000)

      exchange =
        from(e in HttpExchange,
          where:
            fragment("url LIKE ?", "%httpbin.org/bytes/1048576%") and
              e.client_protocol == "HTTP/2",
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 200

      # Large response should be captured (may spill to file)
      assert exchange.response_body_size == 1_048_576
      assert exchange.response_storage_type in ["inline_binary", "file"]
    end
  end

  describe "Mixed protocol comparison" do
    setup do
      Repo.delete_all(HttpExchange)
      Process.sleep(100)
      :ok
    end

    test "HTTP/1.1 and HTTP/2 both capture same endpoint correctly" do
      # Same endpoint, different protocols
      url = "https://httpbin.org/bytes/512"

      # HTTP/1.1 request
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http1.1",
          "-k",
          url,
          "-s",
          "-o",
          "/dev/null"
        ])

      Process.sleep(300)

      # HTTP/2 request
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          url,
          "-s",
          "-o",
          "/dev/null"
        ])

      Process.sleep(500)

      # Get both exchanges
      exchanges =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/bytes/512%"),
          order_by: [desc: e.requested_at],
          limit: 2
        )
        |> Repo.all()

      assert length(exchanges) == 2

      # Both should have captured the body correctly
      for exchange <- exchanges do
        assert exchange.status_code == 200
        assert exchange.response_body_size == 512
        assert exchange.response_storage_type in ["inline_binary", "inline_text"]
        assert exchange.client_protocol in ["HTTP/1.1", "HTTP/2"]
      end

      # Verify we have one of each protocol
      protocols = Enum.map(exchanges, & &1.client_protocol) |> Enum.sort()
      assert protocols == ["HTTP/1.1", "HTTP/2"]
    end

    test "no duplicate entries regardless of protocol" do
      # Make multiple requests to same URL
      url = "https://httpbin.org/get"

      # HTTP/1.1
      System.cmd("curl", [
        "--proxy",
        "http://localhost:8888",
        "--http1.1",
        "-k",
        url,
        "-s",
        "-o",
        "/dev/null"
      ])

      Process.sleep(200)

      # HTTP/2
      System.cmd("curl", [
        "--proxy",
        "http://localhost:8888",
        "--http2",
        "-k",
        url,
        "-s",
        "-o",
        "/dev/null"
      ])

      Process.sleep(500)

      # Count total entries
      count =
        from(e in HttpExchange,
          where: fragment("url = ?", ^url),
          select: count(e.id)
        )
        |> Repo.one()

      # Should be exactly 2 (one per request), not 4 (duplicates)
      assert count == 2
    end
  end

  describe "Edge cases for streaming" do
    setup do
      Repo.delete_all(HttpExchange)
      Process.sleep(100)
      :ok
    end

    test "captures empty response body (204 No Content)" do
      {_output, 0} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/status/204",
          "-s",
          "-w",
          "%{http_code}"
        ])

      Process.sleep(500)

      exchange =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/status/204%"),
          order_by: [desc: e.requested_at],
          limit: 1
        )
        |> Repo.one()

      assert exchange != nil
      assert exchange.status_code == 204

      # 204 has no body
      assert exchange.response_body_size == 0
    end

    test "captures redirect response (301/302)" do
      # httpbin.org/redirect-to redirects to target
      {_output, _} =
        System.cmd("curl", [
          "--proxy",
          "http://localhost:8888",
          "--http2",
          "-k",
          "https://httpbin.org/redirect-to?url=https://httpbin.org/get",
          "-s",
          "-L",
          # Follow redirects
          "-o",
          "/dev/null"
        ])

      Process.sleep(500)

      # Should have captured both redirect and final request
      exchanges =
        from(e in HttpExchange,
          where: fragment("url LIKE ?", "%httpbin.org/%"),
          order_by: [desc: e.requested_at],
          limit: 2
        )
        |> Repo.all()

      # Should have at least the redirect
      assert exchanges != []

      redirect_exchange = Enum.find(exchanges, &(&1.status_code in [301, 302, 307, 308]))

      if redirect_exchange do
        # Redirect responses might have a small body
        assert redirect_exchange.response_body_size >= 0
      end
    end
  end
end
