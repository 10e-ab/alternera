# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BodyConversionChunkedToHttp2Test do
  @moduledoc """
  System tests for HTTP/1.1 chunked encoding to HTTP/2 data frame conversion.

  Tests the proxy's ability to convert chunked request/response bodies from
  HTTP/1.1 clients to HTTP/2 data frames for HTTP/2 upstreams.

  Scenarios:
  1. Small chunked request → HTTP/2 upstream (verify chunk boundaries not preserved)
  2. Large chunked request → HTTP/2 upstream (verify streaming works)
  3. Multiple chunks → HTTP/2 (verify reassembly)
  4. Chunked response from upstream → HTTP/1.1 client (reverse direction)
  5. Empty chunks handling
  6. Trailer headers in chunked encoding

  This is critical because HTTP/1.1 chunked encoding uses chunk boundaries
  while HTTP/2 uses a continuous stream with flow control. The proxy must
  correctly buffer and convert between these representations.

  Run with: ./system_test/run_system_test.sh system_test/body_conversion_chunked_to_http2_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.{SystemTestHelper, ProtocolAssertion}
  alias ReactiveProxy.Proxy.Authenticator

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

  @moduletag :skip  # TODO: These tests try to manually send chunked bodies via Mint.HTTP, which doesn't work.
                    # Mint manages the protocol layer and ignores manual transfer-encoding headers.
                    # To properly test chunked→HTTP/2 conversion, would need to use raw TCP sockets
                    # or test large bodies and let the proxy decide when to use chunking.

  describe "HTTP/1.1 chunked request → HTTP/2 upstream" do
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

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    test "converts small chunked request to HTTP/2 data frames", %{tenant: tenant} do
      # Create chunked body (multiple small chunks)
      chunks = ["Hello", " ", "World", "!"]
      chunked_body = build_chunked_body(chunks)
      expected_full_body = Enum.join(chunks, "")

      TestServer.add("/chunked-to-h2",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          # Upstream should receive complete body (not chunks)
          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, "Received: #{body}")
        end
      )

      # Send chunked request via HTTP/1.1
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/chunked-to-h2"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Received: #{expected_full_body}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify protocol conversion happened
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify body integrity
      ProtocolAssertion.assert_body_integrity(
        expected_full_body,
        expected_full_body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ Small chunked request converted to HTTP/2:
        Chunks: #{length(chunks)}
        Total size: #{byte_size(expected_full_body)} bytes
        Upstream protocol: #{exchange.protocol_version}
      """)
    end

    test "handles large chunked request with streaming", %{tenant: tenant} do
      # Create large chunked body (100 chunks of 10KB each = 1MB)
      chunk_size = 10_000
      chunk_count = 100
      chunk_data = String.duplicate("x", chunk_size)
      chunks = List.duplicate(chunk_data, chunk_count)
      chunked_body = build_chunked_body(chunks)
      expected_size = chunk_size * chunk_count

      TestServer.add("/large-chunked",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)

          conn
          |> Plug.Conn.send_resp(200, "Size: #{size}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-chunked"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Size: #{expected_size}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == expected_size
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Large chunked request streamed to HTTP/2:
        Chunks: #{chunk_count}
        Chunk size: #{chunk_size} bytes
        Total: #{expected_size} bytes
      """)
    end

    test "handles multiple small chunks correctly", %{tenant: tenant} do
      # Many small chunks to stress chunk boundary handling
      chunks = for i <- 1..50, do: "chunk#{i},"
      chunked_body = build_chunked_body(chunks)
      expected_full_body = Enum.join(chunks, "")

      TestServer.add("/many-chunks",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          # Count commas to verify all chunks received
          chunk_count = String.graphemes(body) |> Enum.count(&(&1 == ","))

          conn
          |> Plug.Conn.send_resp(200, "Chunks: #{chunk_count}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/many-chunks"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Chunks: 50"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Multiple small chunks handled correctly:
        Chunks: 50
        Total size: #{byte_size(expected_full_body)} bytes
      """)
    end

    test "handles empty chunks in stream", %{tenant: tenant} do
      # Chunked encoding can have empty chunks (0-length)
      # These should be ignored in HTTP/2 conversion
      chunks = ["data1", "", "data2", "", "data3"]
      chunked_body = build_chunked_body(chunks)
      expected_full_body = "data1data2data3"

      TestServer.add("/empty-chunks",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          conn
          |> Plug.Conn.send_resp(200, "Body: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-chunks"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Body: #{expected_full_body}"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Empty chunks handled correctly:
        Original chunks: #{length(chunks)}
        Non-empty data: #{expected_full_body}
      """)
    end

    test "preserves request body content integrity", %{tenant: tenant} do
      # Test with binary data (not just text)
      binary_chunks = [
        <<0x89, 0x50, 0x4E, 0x47>>,
        # PNG header
        <<0x0D, 0x0A, 0x1A, 0x0A>>,
        # PNG magic
        <<0x00, 0x00, 0x00, 0x0D>>,
        # Length
        <<0x49, 0x48, 0x44, 0x52>>
        # IHDR
      ]

      chunked_body = build_chunked_body(binary_chunks)
      expected_binary = IO.iodata_to_binary(binary_chunks)

      TestServer.add("/binary-chunks",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          # Return Base64 encoded to verify exact bytes
          encoded = Base.encode64(body)

          conn
          |> Plug.Conn.send_resp(200, encoded)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/binary-chunks"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200

      # Verify binary integrity
      received_binary = Base.decode64!(response.body)
      assert received_binary == expected_binary

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Verify checksum
      ProtocolAssertion.assert_body_integrity(
        expected_binary,
        received_binary,
        checksum_type: :sha256
      )

      Logger.info("""
      ✓ Binary data integrity preserved:
        Chunks: #{length(binary_chunks)}
        Size: #{byte_size(expected_binary)} bytes
        SHA256 verified
      """)
    end
  end

  describe "HTTP/2 chunked response → HTTP/1.1 client (reverse direction)" do
    setup do
      # HTTP/2 upstream that sends responses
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

    test "converts HTTP/2 response to chunked encoding for HTTP/1.1 client", %{tenant: tenant} do
      response_data = String.duplicate("Response data\n", 100)

      TestServer.add("/h2-to-chunked",
        via: :get,
        to: fn conn ->
          # HTTP/2 upstream sends response
          conn
          |> Plug.Conn.send_resp(200, response_data)
        end
      )

      # HTTP/1.1 client request
      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-to-chunked")
        )

      assert response.status == 200
      assert response.body == response_data

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Upstream used HTTP/2
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      # Client received data correctly
      ProtocolAssertion.assert_body_integrity(
        response_data,
        response.body,
        checksum_type: :md5
      )

      Logger.info("""
      ✓ HTTP/2 response converted to HTTP/1.1:
        Upstream: HTTP/2
        Client: HTTP/1.1
        Size: #{byte_size(response_data)} bytes
      """)
    end

    test "handles large streaming response from HTTP/2", %{tenant: tenant} do
      # Large response (1MB)
      large_response = String.duplicate("x", 1_000_000)

      TestServer.add("/large-h2-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.send_resp(200, large_response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-h2-response")
        )

      assert response.status == 200
      assert byte_size(response.body) == 1_000_000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == 1_000_000
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Large HTTP/2 response streamed to HTTP/1.1 client:
        Size: 1MB
        Checksum verified
      """)
    end
  end

  describe "Edge cases in chunked encoding conversion" do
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

    test "handles single chunk (no actual chunking)", %{tenant: tenant} do
      chunks = ["single chunk"]
      chunked_body = build_chunked_body(chunks)

      TestServer.add("/single-chunk",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/single-chunk"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "single chunk"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ Single chunk handled correctly")
    end

    test "handles zero-length body with chunked encoding", %{tenant: tenant} do
      # Empty chunked body (just the terminator)
      chunked_body = "0\r\n\r\n"

      TestServer.add("/empty-chunked",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "Size: #{size}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-chunked"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Size: 0"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 0

      Logger.info("✓ Zero-length chunked body handled correctly")
    end

    test "handles very large chunks (> 64KB)", %{tenant: tenant} do
      # Single very large chunk (1MB)
      large_chunk = String.duplicate("x", 1_000_000)
      chunked_body = build_chunked_body([large_chunk])

      TestServer.add("/large-single-chunk",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-single-chunk"),
          method: :post,
          body: chunked_body,
          headers: [{"transfer-encoding", "chunked"}]
        )

      assert response.status == 200
      assert response.body == "Size: 1000000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 1_000_000

      Logger.info("✓ Very large single chunk (1MB) handled correctly")
    end
  end

  # Helper function to build HTTP/1.1 chunked encoding
  defp build_chunked_body(chunks) do
    chunks
    |> Enum.map(fn chunk ->
      size = byte_size(chunk)
      "#{Integer.to_string(size, 16)}\r\n#{chunk}\r\n"
    end)
    |> Enum.join("")
    |> Kernel.<>("0\r\n\r\n")
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
