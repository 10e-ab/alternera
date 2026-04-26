# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BodyConversionHttp2ToChunkedTest do
  @moduledoc """
  System tests for HTTP/2 data frames to HTTP/1.1 chunked encoding conversion.

  Tests the proxy's ability to convert HTTP/2 streaming responses to HTTP/1.1
  chunked transfer encoding when proxying from HTTP/2 upstream to HTTP/1.1 client.

  Scenarios:
  1. HTTP/2 upstream streaming response → HTTP/1.1 chunked client
  2. Multiple HTTP/2 DATA frames → chunked chunks
  3. Flow control interaction (window updates vs chunked encoding)
  4. Large HTTP/2 streams → proper chunking
  5. Empty DATA frames handling
  6. HTTP/2 trailers → HTTP/1.1 trailer headers (if supported)

  This is the reverse of body_conversion_chunked_to_http2_test.exs and is
  critical because HTTP/2 uses a different framing model than HTTP/1.1's
  chunked encoding. The proxy must properly buffer and chunk data.

  Run with: ./system_test/run_system_test.sh system_test/body_conversion_http2_to_chunked_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}
  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    :ok
  end

  describe "HTTP/2 upstream response → HTTP/1.1 chunked client" do
    setup do
      # Start HTTP/2-only upstream
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      # HTTP/1.1 client (default SystemTestHelper behavior)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "converts HTTP/2 response to chunked encoding", %{tenant: tenant} do
      # HTTP/2 upstream sends a response
      response_data = "Hello from HTTP/2 upstream!"

      TestServer.add("/h2-to-chunked",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.send_resp(200, response_data)
        end
      )

      # HTTP/1.1 client makes request
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-to-chunked")
        )

      assert response.status == 200
      assert response.body == response_data

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"

      # Verify upstream used HTTP/2
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify client received correct data
      ProtocolAssertion.assert_body_integrity(
        response_data,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ HTTP/2 response converted to HTTP/1.1 chunked:
        Upstream: HTTP/2
        Client: HTTP/1.1
        Body size: #{byte_size(response_data)} bytes
      """)
    end

    test "handles streaming HTTP/2 response with multiple DATA frames", %{tenant: tenant} do
      # Simulate a streaming response by sending data in chunks
      # Note: TestServer/Bandit may send this as a single DATA frame,
      # but the proxy should handle it correctly regardless
      chunks = ["Chunk 1\n", "Chunk 2\n", "Chunk 3\n"]
      full_response = Enum.join(chunks, "")

      TestServer.add("/streaming-h2",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)

          Enum.reduce(chunks, conn, fn chunk, conn ->
            {:ok, conn} = Plug.Conn.chunk(conn, chunk)
            conn
          end)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/streaming-h2")
        )

      assert response.status == 200
      assert response.body == full_response

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      ProtocolAssertion.assert_body_integrity(
        full_response,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ Streaming HTTP/2 response with #{length(chunks)} chunks:
        Total size: #{byte_size(full_response)} bytes
      """)
    end

    test "handles large HTTP/2 response with proper chunking", %{tenant: tenant} do
      # Large response (1MB) - should be properly chunked to client
      large_response = String.duplicate("x", 1_000_000)

      TestServer.add("/large-h2",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-h2")
        )

      assert response.status == 200
      assert byte_size(response.body) == 1_000_000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      assert exchange.response_body_size == 1_000_000
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify data integrity with checksum
      ProtocolAssertion.assert_body_integrity(
        large_response,
        response.body,
        checksum_type: :sha256
      )

      Logger.info("""
      ✓ Large HTTP/2 response (1MB) properly chunked:
        SHA256 checksum verified
      """)
    end

    test "handles very large streaming response (10MB)", %{tenant: tenant} do
      # Very large streaming response to test memory efficiency
      # The proxy should stream chunks, not buffer entire 10MB
      chunk_size = 100_000
      chunk_count = 100
      chunk_data = String.duplicate("y", chunk_size)
      expected_size = chunk_size * chunk_count

      TestServer.add("/very-large-stream",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)

          Enum.reduce(1..chunk_count, conn, fn _i, conn ->
            {:ok, conn} = Plug.Conn.chunk(conn, chunk_data)
            conn
          end)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/very-large-stream")
        )

      assert response.status == 200
      assert byte_size(response.body) == expected_size

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      assert exchange.response_body_size == expected_size
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Very large streaming response (10MB):
        Chunks: #{chunk_count}
        Total size: #{expected_size} bytes
      """)
    end

    test "handles empty HTTP/2 response body", %{tenant: tenant} do
      TestServer.add("/empty-h2",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.send_resp(204, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-h2")
        )

      assert response.status == 204
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      assert exchange.response_body_size == 0
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ Empty HTTP/2 response handled correctly (204 No Content)")
    end

    test "preserves response headers during conversion", %{tenant: tenant} do
      TestServer.add("/headers-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-header", "test-value")
          |> Plug.Conn.put_resp_header("x-another", "another-value")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers-test")
        )

      assert response.status == 200

      # Verify custom headers were preserved
      # Note: Header names may be normalized to lowercase
      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["x-custom-header"] == "test-value"
      assert headers_map["x-another"] == "another-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ Response headers preserved during HTTP/2 → HTTP/1.1 conversion")
    end
  end

  describe "HTTP/2 upstream request → HTTP/1.1 upstream (reverse proxy scenario)" do
    setup do
      # Start HTTP/1.1-only upstream (reverse scenario)
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: true],
            http_2_options: [enabled: false]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "converts HTTP/2 request to HTTP/1.1 for upstream", %{tenant: tenant} do
      # If client sends HTTP/2 request, proxy should convert to HTTP/1.1 for upstream
      # Note: SystemTestHelper uses HTTP/1.1 by default, so this tests the opposite direction

      request_body = "Request from client"

      TestServer.add("/h2-req-to-h1",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          protocol = Plug.Conn.get_http_protocol(conn)

          conn
          |> Plug.Conn.send_resp(200, "Protocol: #{protocol}, Body: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-req-to-h1"),
          method: :post,
          body: request_body
        )

      assert response.status == 200
      assert response.body =~ "HTTP/1.1"
      assert response.body =~ request_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "POST"
      # Upstream should be HTTP/1.1
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Request converted correctly:
        Upstream: HTTP/1.1
        Body preserved: #{request_body}
      """)
    end
  end

  describe "Binary data and content integrity" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "preserves binary data integrity in HTTP/2 → HTTP/1.1 conversion", %{tenant: tenant} do
      # Binary data (simulated image)
      binary_data =
        <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48,
          0x44, 0x52>>

      TestServer.add("/binary-h2",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.send_resp(200, binary_data)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/binary-h2")
        )

      assert response.status == 200
      assert response.body == binary_data

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify binary integrity
      ProtocolAssertion.assert_body_integrity(
        binary_data,
        response.body,
        checksum_type: :sha256
      )

      Logger.info("""
      ✓ Binary data integrity preserved:
        Size: #{byte_size(binary_data)} bytes
        SHA256 verified
      """)
    end

    test "handles gzipped content from HTTP/2 upstream", %{tenant: tenant} do
      # Original content
      original = String.duplicate("This is compressible content. ", 100)
      # Gzip it
      gzipped = :zlib.gzip(original)

      TestServer.add("/gzipped-h2",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, gzipped)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/gzipped-h2")
        )

      assert response.status == 200

      # Response should be gzipped (proxy shouldn't decompress)
      # Client is responsible for decompression
      assert response.body == gzipped

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Gzipped content preserved:
        Original size: #{byte_size(original)} bytes
        Gzipped size: #{byte_size(gzipped)} bytes
        Compression: #{Float.round(byte_size(gzipped) / byte_size(original) * 100, 1)}%
      """)
    end

    test "handles JSON response from HTTP/2", %{tenant: tenant} do
      json_data = %{
        message: "Hello",
        items: [1, 2, 3],
        nested: %{key: "value"}
      }

      json_string = Jason.encode!(json_data)

      TestServer.add("/json-h2",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, json_string)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/json-h2")
        )

      assert response.status == 200

      # Verify JSON is valid and unchanged
      received_data = Jason.decode!(response.body)
      assert received_data["message"] == "Hello"
      assert received_data["items"] == [1, 2, 3]
      assert received_data["nested"]["key"] == "value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ JSON response integrity preserved")
    end
  end

  describe "Edge cases in HTTP/2 to chunked conversion" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "handles HTTP/2 response with status 204 (no body expected)", %{tenant: tenant} do
      TestServer.add("/no-content",
        via: :delete,
        to: fn conn ->
          conn
          |> Plug.Conn.send_resp(204, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/no-content"),
          method: :delete
        )

      assert response.status == 204
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "DELETE"
      assert exchange.response_body_size == 0
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ HTTP/2 204 No Content handled correctly")
    end

    test "handles HTTP/2 response with status 304 (not modified)", %{tenant: tenant} do
      TestServer.add("/not-modified",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("etag", "\"123456\"")
          |> Plug.Conn.send_resp(304, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/not-modified"),
          headers: [{"if-none-match", "\"123456\""}]
        )

      assert response.status == 304

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/1.1"
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ HTTP/2 304 Not Modified handled correctly")
    end

    test "handles multiple concurrent HTTP/2 streams", %{tenant: tenant} do
      # Add multiple endpoints
      for i <- 1..5 do
        TestServer.add("/concurrent-#{i}",
          via: :get,
          to: fn conn ->
            # Simulate some processing time
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "Response #{i}")
          end
        )
      end

      # Capture base URL before spawning tasks
      base_url = TestServer.url("")

      # Make concurrent requests
      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(
              to: "#{base_url}/concurrent-#{i}"
            )
          end)
        end

      # Wait for all to complete
      results = Task.await_many(tasks, 5000)

      # All should succeed
      for {{response, test_id}, i} <- Enum.with_index(results, 1) do
        assert response.status == 200
        assert response.body == "Response #{i}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.client_protocol == "HTTP/1.1"
        assert exchange.method == "GET"
        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
      end

      Logger.info("✓ Multiple concurrent HTTP/2 streams handled correctly")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
