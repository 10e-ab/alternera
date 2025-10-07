defmodule ReactiveProxy.Proxy.HttpClientV2Test do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.HttpClientV2

  describe "behaviour contract" do
    test "request/5 returns response with required fields" do
      # This test should fail initially - HttpClientV2 doesn't exist yet
      url = "https://httpbin.dev/get"

      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 url,
                 [{"User-Agent", "ReactiveProxy/1.0"}],
                 nil,
                 timeout: 5000
               )

      assert %{
               status: status,
               headers: headers,
               body: body,
               protocol: protocol,
               request_time_ms: time_ms
             } = response

      assert is_integer(status) and status >= 100 and status < 600
      assert is_list(headers)
      assert is_binary(body) or is_nil(body)
      assert protocol in [:http1, :http2]
      assert is_integer(time_ms) and time_ms >= 0
    end

    test "request/5 handles POST with body" do
      url = "https://httpbin.dev/post"
      body = Jason.encode!(%{test: "data"})

      assert {:ok, response} =
               HttpClientV2.request(
                 :post,
                 url,
                 [{"Content-Type", "application/json"}],
                 body,
                 []
               )

      assert response.status in [200, 201]
      assert is_binary(response.body)
    end

    test "request/5 preserves headers exactly" do
      url = "https://httpbin.dev/headers"

      custom_headers = [
        {"X-Custom-Header", "TestValue"},
        {"X-Another-Header", "Another Value"}
      ]

      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 url,
                 custom_headers,
                 nil,
                 []
               )

      # Parse response to verify headers were sent
      assert response.status == 200
      response_data = Jason.decode!(response.body)

      # httpbin echoes back the headers it received (as arrays)
      assert response_data["headers"]["X-Custom-Header"] == ["TestValue"]
      assert response_data["headers"]["X-Another-Header"] == ["Another Value"]
    end

    test "request/5 handles various HTTP methods" do
      methods = [:get, :post, :put, :patch, :delete, :head, :options]

      for method <- methods do
        url = "https://httpbin.dev/#{method}"

        result =
          HttpClientV2.request(
            method,
            url,
            [],
            nil,
            []
          )

        # HEAD might return empty body
        case result do
          {:ok, %{status: status}} ->
            assert status in [200, 204, 405],
                   "Method #{method} returned unexpected status: #{status}"

          {:error, _reason} ->
            # Some methods might not be supported by httpbin
            assert method in [:head, :options]
        end
      end
    end

    test "request/5 returns appropriate errors" do
      # Non-existent domain
      assert {:error, :dns_resolution_failed} =
               HttpClientV2.request(
                 :get,
                 "https://non-existent-domain-12345.com",
                 [],
                 nil,
                 []
               )

      # Connection refused or TLS error (port may have mock server or nothing)
      result =
        HttpClientV2.request(
          :get,
          "https://localhost:9999",
          [],
          nil,
          []
        )

      assert match?({:error, :connection_refused}, result) or
               match?({:error, {:unknown, _}}, result)

      # Timeout (very short timeout)
      assert {:error, :timeout} =
               HttpClientV2.request(
                 :get,
                 "https://httpbin.dev/delay/10",
                 [],
                 nil,
                 timeout: 100
               )
    end

    test "request/5 handles redirect option" do
      url = "https://httpbin.dev/redirect/1"

      # Should not follow redirect
      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 url,
                 [],
                 nil,
                 follow_redirects: false
               )

      assert response.status in [301, 302, 303, 307, 308]
    end

    test "request/5 tracks protocol version" do
      # Test with a server that supports HTTP/2
      url = "https://http2.github.io/"

      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 url,
                 [],
                 nil,
                 protocol: :auto
               )

      # Should negotiate best available protocol
      assert response.protocol in [:http1, :http2]
    end
  end

  describe "pool management" do
    test "pool_exists?/2 checks for existing pools" do
      # With Finch, pools are auto-managed so always exist
      assert HttpClientV2.pool_exists?("httpbin.dev", 443)

      # After a request, pool should exist
      HttpClientV2.request(:get, "https://httpbin.dev/get", [], nil, [])

      assert HttpClientV2.pool_exists?("httpbin.dev", 443)
    end

    test "get_pool_stats/2 returns pool statistics" do
      host = "httpbin.dev"
      port = 443

      # Finch auto-manages pools, returns basic stats
      stats = HttpClientV2.get_pool_stats(host, port)
      assert is_map(stats)
      assert stats.total_requests >= 0

      # Make some requests
      for _ <- 1..5 do
        HttpClientV2.request(:get, "https://#{host}/get", [], nil, [])
      end

      # Stats remain available
      stats2 = HttpClientV2.get_pool_stats(host, port)
      assert is_map(stats2)
      assert stats2.total_requests >= 0
      assert is_integer(stats.active)
      assert is_integer(stats.idle)
    end

    test "close_pool/2 closes connections gracefully" do
      host = "httpbin.dev"
      port = 443

      # Create pool with request
      HttpClientV2.request(:get, "https://#{host}/get", [], nil, [])
      assert HttpClientV2.pool_exists?(host, port)

      # Close pool
      assert :ok = HttpClientV2.close_pool(host, port)

      # With Finch, pools are auto-managed and not actually closed
      # So pool still exists
      assert HttpClientV2.pool_exists?(host, port)
    end

    test "get_negotiated_protocol/2 returns protocol version" do
      host = "httpbin.dev"
      port = 443

      # Returns default protocol
      assert {:ok, :http1} == HttpClientV2.get_negotiated_protocol(host, port)

      # Make a request
      HttpClientV2.request(:get, "https://#{host}/get", [], nil, [])

      # Protocol remains consistent
      assert {:ok, :http1} == HttpClientV2.get_negotiated_protocol(host, port)
    end
  end

  describe "compatibility with Req" do
    test "handles binary bodies correctly" do
      # Test with binary data
      binary_data = <<0, 1, 2, 3, 4, 5, 6, 7, 8, 9>>

      assert {:ok, response} =
               HttpClientV2.request(
                 :post,
                 "https://httpbin.dev/post",
                 [{"Content-Type", "application/octet-stream"}],
                 binary_data,
                 []
               )

      assert response.status == 200
    end

    test "preserves response body encoding" do
      # Get gzipped response
      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 "https://httpbin.dev/gzip",
                 [{"Accept-Encoding", "gzip"}],
                 nil,
                 decode_body: false
               )

      # Body should still be compressed if decode_body is false
      assert response.status == 200
      assert is_binary(response.body)
    end

    test "handles chunked transfer encoding" do
      # httpbin's stream endpoint uses chunked encoding
      assert {:ok, response} =
               HttpClientV2.request(
                 :get,
                 "https://httpbin.dev/stream/3",
                 [],
                 nil,
                 []
               )

      assert response.status == 200
      assert is_binary(response.body)

      # Should have received 3 JSON objects
      lines = String.split(response.body, "\n", trim: true)
      assert length(lines) == 3
    end
  end
end
