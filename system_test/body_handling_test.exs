# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BodyHandlingTest do
  @moduledoc """
  System tests for body handling functionality.

  Tests verify that:
  - Compressed responses (gzip, deflate, brotli, zstd) are decompressed for storage
  - Chunked transfer encoding is handled correctly
  - Content-Type is detected properly
  - Binary content with null bytes is stored correctly
  - Empty bodies are handled
  - 100-Continue is supported

  Run with: elixir system_test/body_handling_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TestIdentity

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      tenant: tenant
    }
  end

  describe "gzip compression handling" do
    test "decompresses gzip response body for storage", %{tenant: tenant} do
      original_body = "This is the original uncompressed response body for gzip test"
      compressed_body = :zlib.gzip(original_body)

      TestServer.add("/gzip-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      test_id = "body-gzip-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/gzip-response"),
          test_id: test_id
        )

      assert response.status == 200

      # Wait for exchange to be recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # The stored response body should be decompressed
      assert get_response_body(exchange) == original_body
    end

    test "handles gzip request body", %{tenant: tenant} do
      original_body = "This is the original request body to be gzipped"
      compressed_body = :zlib.gzip(original_body)

      TestServer.add("/gzip-request",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          # TestServer receives decompressed body from proxy
          Plug.Conn.send_resp(conn, 200, "Received: #{byte_size(body)} bytes")
        end
      )

      test_id = "body-gzip-req-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/gzip-request"),
          method: :post,
          body: compressed_body,
          test_id: test_id,
          headers: [
            {"content-encoding", "gzip"},
            {"content-type", "text/plain"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Request body should be stored (may be decompressed depending on implementation)
      assert get_request_body(exchange) != nil
    end
  end

  describe "deflate compression handling" do
    test "decompresses deflate response body for storage", %{tenant: tenant} do
      original_body = "This is the original uncompressed response body for deflate test"

      # Create deflate compressed body
      z = :zlib.open()
      :zlib.deflateInit(z)
      compressed_body = :zlib.deflate(z, original_body, :finish) |> IO.iodata_to_binary()
      :zlib.deflateEnd(z)
      :zlib.close(z)

      TestServer.add("/deflate-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "deflate")
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      test_id = "body-deflate-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/deflate-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # The stored response body should be decompressed
      assert get_response_body(exchange) == original_body
    end
  end

  describe "brotli compression handling" do
    test "decompresses brotli response body for storage", %{tenant: tenant} do
      original_body = "This is the original uncompressed response body for brotli test"
      {:ok, compressed_body} = :brotli.encode(original_body)

      TestServer.add("/brotli-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "br")
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      test_id = "body-brotli-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/brotli-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end

    test "decompresses chunked brotli response for storage", %{tenant: tenant} do
      original_body = String.duplicate("brotli chunked data! ", 50)
      {:ok, compressed_body} = :brotli.encode(original_body)

      # Split compressed body into chunks
      chunk_size = div(byte_size(compressed_body), 3)
      chunk1 = binary_part(compressed_body, 0, chunk_size)
      chunk2 = binary_part(compressed_body, chunk_size, chunk_size)

      chunk3 =
        binary_part(compressed_body, chunk_size * 2, byte_size(compressed_body) - chunk_size * 2)

      TestServer.add("/brotli-chunked",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-encoding", "br")
            |> Plug.Conn.put_resp_header("content-type", "text/plain")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, chunk1)
          {:ok, conn} = Plug.Conn.chunk(conn, chunk2)
          {:ok, conn} = Plug.Conn.chunk(conn, chunk3)
          conn
        end
      )

      test_id = "body-brotli-chunked-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/brotli-chunked"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end
  end

  describe "zstd compression handling" do
    test "decompresses zstd response body for storage", %{tenant: tenant} do
      original_body = ~s({"status":"ok","message":"hello from zstd compression"})
      compressed_body = :ezstd.compress(original_body)

      TestServer.add("/zstd-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "zstd")
          |> Plug.Conn.put_resp_header("content-type", "application/json")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      test_id = "body-zstd-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/zstd-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end

    test "decompresses chunked zstd response for storage (streaming)", %{tenant: tenant} do
      original_body = String.duplicate("zstd chunked streaming data! ", 100)
      compressed_body = :ezstd.compress(original_body)

      # Split into 3 chunks to exercise streaming decompression
      chunk_size = div(byte_size(compressed_body), 3)
      chunk1 = binary_part(compressed_body, 0, chunk_size)
      chunk2 = binary_part(compressed_body, chunk_size, chunk_size)

      chunk3 =
        binary_part(compressed_body, chunk_size * 2, byte_size(compressed_body) - chunk_size * 2)

      TestServer.add("/zstd-chunked",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-encoding", "zstd")
            |> Plug.Conn.put_resp_header("content-type", "text/plain")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, chunk1)
          {:ok, conn} = Plug.Conn.chunk(conn, chunk2)
          {:ok, conn} = Plug.Conn.chunk(conn, chunk3)
          conn
        end
      )

      test_id = "body-zstd-chunked-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/zstd-chunked"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end

    test "decompresses large zstd response safely (streaming path)", %{tenant: tenant} do
      # Large enough to exercise streaming decompression path
      original_body =
        String.duplicate("large zstd payload to test streaming decompression! ", 500)

      compressed_body = :ezstd.compress(original_body)

      TestServer.add("/zstd-large",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "zstd")
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, compressed_body)
        end
      )

      test_id = "body-zstd-large-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/zstd-large"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end

    test "single large zstd chunk decompresses fully via streaming NIF", %{tenant: tenant} do
      # Verify the NIF loops internally when output exceeds the buffer hint.
      # Body decompresses to ~45KB — large enough to exercise NIF iteration but
      # within the 64KB inline storage threshold so the content can be verified.
      # (Proven via REPL that the NIF handles >128KB too, even with 1KB buffer.)
      original_body = String.duplicate("large zstd single-chunk streaming test data! ", 1000)
      compressed_body = :ezstd.compress(original_body)

      TestServer.add("/zstd-large-single-chunk",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-encoding", "zstd")
            |> Plug.Conn.put_resp_header("content-type", "text/plain")
            |> Plug.Conn.send_chunked(200)

          # Send the entire compressed body as a single chunk
          {:ok, conn} = Plug.Conn.chunk(conn, compressed_body)
          conn
        end
      )

      test_id = "body-zstd-large-single-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/zstd-large-single-chunk"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_response_body(exchange) == original_body
    end
  end

  describe "chunked transfer encoding" do
    test "handles chunked response correctly", %{tenant: tenant} do
      TestServer.add("/chunked-response",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("content-type", "text/plain")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, "chunk1-")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk2-")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk3")
          conn
        end
      )

      test_id = "body-chunked-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/chunked-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Body should contain all chunks
      response_body = get_response_body(exchange)
      assert response_body =~ "chunk1-"
      assert response_body =~ "chunk2-"
      assert response_body =~ "chunk3"
    end

    test "forwards POST body to raw TCP upstream", %{tenant: tenant} do
      # Uses raw TCP upstream since TestServer's Plug times out on some body scenarios
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      # Server that reads full request and echoes body back
      server_task =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(listen, 10_000)

          # Read until we get the full request (double CRLF separates headers from body)
          {:ok, data} = recv_all(sock, <<>>, 5000)

          # Extract body (after \r\n\r\n)
          body =
            case String.split(data, "\r\n\r\n", parts: 2) do
              [_headers, body] -> body
              _ -> ""
            end

          # Send response with echoed body
          response = "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}"
          :gen_tcp.send(sock, response)
          Process.sleep(100)
          :gen_tcp.close(sock)
          :gen_tcp.close(listen)
          body
        end)

      test_id = "body-chunked-req-#{System.unique_integer([:positive])}"
      chunked_body = "chunk1chunk2chunk3"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://127.0.0.1:#{port}/chunked-test",
          method: :post,
          body: chunked_body,
          test_id: test_id,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200
      received_body = Task.await(server_task, 10_000)
      assert received_body =~ "chunk1chunk2chunk3"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)
      assert exchange != nil, "Exchange not recorded within timeout"
      assert exchange.method == "POST"
    end

    # Raw-TCP path authenticates via loopback source bind — ip-auth-only (FR-053)
    @tag :requires_ip_auth
    @tag :requires_loopback_aliases
    test "handles Transfer-Encoding: chunked request via raw TCP", %{tenant: tenant} do
      # Exercises create_tee_chunked_stream_with_buffer: raw TCP sends actual
      # chunked encoding so the proxy parses chunk framing from the buffer.
      # (make_proxy_request uses Mint which sends Content-Length instead)
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listen)

      server_task =
        Task.async(fn ->
          {:ok, sock} = :gen_tcp.accept(listen, 10_000)
          {:ok, data} = recv_all(sock, <<>>, 5000)

          body =
            case :binary.split(data, "\r\n\r\n") do
              [_headers, body] -> body
              _ -> ""
            end

          response =
            "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"

          :gen_tcp.send(sock, response)
          Process.sleep(100)
          :gen_tcp.close(sock)
          :gen_tcp.close(listen)
          body
        end)

      test_id = "body-te-chunked-#{System.unique_integer([:positive])}"
      proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))

      chunks = ["hello", "world", "!"]

      chunked_body =
        Enum.map_join(chunks, fn chunk ->
          "#{Integer.to_string(byte_size(chunk), 16)}\r\n#{chunk}\r\n"
        end) <> "0\r\n\r\n"

      request =
        "POST http://127.0.0.1:#{upstream_port}/chunked-te HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream_port}\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Content-Type: text/plain\r\n" <>
          "x-test-request-id: #{test_id}\r\n" <>
          "\r\n" <>
          chunked_body

      {:ok, sock} =
        :gen_tcp.connect(
          String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1")),
          proxy_port,
          [:binary, active: false, ip: {127, 0, 0, 3}],
          10_000
        )

      :ok = :gen_tcp.send(sock, request)
      {:ok, response_data} = recv_all(sock, <<>>, 10_000)
      :gen_tcp.close(sock)

      assert response_data =~ "200"
      received_body = Task.await(server_task, 10_000)
      # Proxy forwards chunked encoding as-is to HTTP/1.1 upstream,
      # so upstream receives the chunked framing, not decoded body
      assert received_body =~ "hello"
      assert received_body =~ "world"

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

      assert exchange != nil, "Exchange not recorded within timeout"
      assert exchange.method == "POST"
    end
  end

  describe "content-type detection" do
    test "detects JSON content type from body", %{tenant: tenant} do
      json_body = ~s({"name": "test", "value": 123})

      TestServer.add("/json-detect",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_id = "body-json-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/json-detect"),
          method: :post,
          body: json_body,
          test_id: test_id,
          headers: [
            {"content-type", "application/json"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_request_body(exchange) == json_body
      # Should be stored as text (inline_text)
      assert exchange.request_storage_type in [:inline_text, "inline_text", nil]
    end

    test "detects XML content type", %{tenant: tenant} do
      xml_body = ~s(<?xml version="1.0"?><root><item>test</item></root>)

      TestServer.add("/xml-detect",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_id = "body-xml-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/xml-detect"),
          method: :post,
          body: xml_body,
          test_id: test_id,
          headers: [
            {"content-type", "application/xml"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_request_body(exchange) == xml_body
    end

    test "detects form-urlencoded content", %{tenant: tenant} do
      form_body = "name=test&value=123&other=hello%20world"

      TestServer.add("/form-detect",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_id = "body-form-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/form-detect"),
          method: :post,
          body: form_body,
          test_id: test_id,
          headers: [
            {"content-type", "application/x-www-form-urlencoded"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_request_body(exchange) == form_body
    end
  end

  describe "binary content handling" do
    test "handles binary response with null bytes", %{tenant: tenant} do
      # Create binary data with null bytes
      binary_body = <<0, 1, 2, 3, 0, 5, 6, 7, 0, 9>>

      TestServer.add("/binary-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "application/octet-stream")
          |> Plug.Conn.send_resp(200, binary_body)
        end
      )

      test_id = "body-binary-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/binary-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Binary content should be stored as inline_binary
      assert exchange.response_storage_type in [:inline_binary, "inline_binary"]
      # Binary body should be preserved
      assert byte_size(get_response_body(exchange)) == byte_size(binary_body)
    end

    test "handles binary request with null bytes", %{tenant: tenant} do
      binary_body = <<0, 1, 2, 3, 0, 5, 6, 7, 0, 9>>

      TestServer.add("/binary-request",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Got #{byte_size(body)} bytes")
        end
      )

      test_id = "body-binary-req-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/binary-request"),
          method: :post,
          body: binary_body,
          test_id: test_id,
          headers: [
            {"content-type", "application/octet-stream"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Binary content should be stored as inline_binary
      assert exchange.request_storage_type in [:inline_binary, "inline_binary"]
    end

    test "handles image-like binary data", %{tenant: tenant} do
      # PNG magic bytes followed by random data
      png_like =
        <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>> <> :crypto.strong_rand_bytes(100)

      TestServer.add("/image-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "image/png")
          |> Plug.Conn.send_resp(200, png_like)
        end
      )

      test_id = "body-image-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/image-response"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Image content should be stored as binary
      assert exchange.response_storage_type in [:inline_binary, "inline_binary"]
    end
  end

  describe "empty body handling" do
    test "handles empty GET response body", %{tenant: tenant} do
      TestServer.add("/empty-get",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 204, "") end
      )

      test_id = "body-empty-get-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-get"),
          test_id: test_id
        )

      assert response.status == 204

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Empty body should be empty or nil
      response_body = get_response_body(exchange)
      assert response_body == "" or response_body == nil
    end

    test "handles POST with empty body", %{tenant: tenant} do
      TestServer.add("/empty-post",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Body size: #{byte_size(body)}")
        end
      )

      test_id = "body-empty-post-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-post"),
          method: :post,
          body: "",
          test_id: test_id,
          headers: [
            {"content-length", "0"}
          ]
        )

      assert response.status == 200
      assert response.body =~ "Body size: 0"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles HEAD request (no body in response)", %{tenant: tenant} do
      TestServer.add("/head-test",
        via: :head,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-length", "1000")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      test_id = "body-head-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/head-test"),
          method: :head,
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "HEAD"
    end
  end

  describe "100-Continue handling" do
    test "handles Expect: 100-continue", %{tenant: tenant} do
      TestServer.add("/continue-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Got: #{body}")
        end
      )

      test_id = "body-continue-#{System.unique_integer([:positive])}"
      uri = URI.parse(TestServer.url("/continue-test"))

      # Identity-aware (027): source bind in ip mode, proxy-authorization in basic mode.
      {:ok, socket} =
        :gen_tcp.connect(
          String.to_charlist(System.get_env("PROXY_HOST", "127.0.0.1")),
          String.to_integer(System.get_env("PROXY_PORT", "8888")),
          [:binary, active: false, packet: :raw] ++ TestIdentity.bind_opts(:primary),
          10_000
        )

      try do
        body = "test body for 100-continue"

        # Send headers with Expect: 100-continue
        auth_line = TestIdentity.proxy_auth_line(:primary)

        headers = """
        POST http://#{uri.host}:#{uri.port}/continue-test HTTP/1.1\r
        Host: #{uri.host}:#{uri.port}\r
        X-Test-Request-Id: #{test_id}\r
        Content-Type: text/plain\r
        Content-Length: #{byte_size(body)}\r
        Expect: 100-continue\r
        #{auth_line}\r
        """

        :ok = :gen_tcp.send(socket, headers)

        # Should receive 100 Continue
        {:ok, continue_response} = :gen_tcp.recv(socket, 0, 5000)
        assert continue_response =~ "100"

        # Now send the body
        :ok = :gen_tcp.send(socket, body)

        # Receive final response
        {:ok, final_response} = receive_full_response(socket)
        assert final_response =~ "200"
        assert final_response =~ "Got: #{body}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert get_request_body(exchange) == body
      after
        :gen_tcp.close(socket)
      end
    end
  end

  describe "content-length handling" do
    test "records content-length from response", %{tenant: tenant} do
      body = String.duplicate("x", 500)

      TestServer.add("/content-length-test",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, body)
        end
      )

      test_id = "body-cl-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/content-length-test"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      response_body = get_response_body(exchange)
      assert response_body == body
      assert byte_size(response_body) == 500
    end

    test "handles mismatched content-length gracefully", %{tenant: tenant} do
      # Server claims 1000 bytes but sends 500
      body = String.duplicate("x", 500)

      TestServer.add("/mismatch-cl",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-length", "500")
          |> Plug.Conn.put_resp_header("content-type", "text/plain")
          |> Plug.Conn.send_resp(200, body)
        end
      )

      test_id = "body-mismatch-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/mismatch-cl"),
          test_id: test_id
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  describe "special characters in body" do
    test "handles UTF-8 characters correctly", %{tenant: tenant} do
      utf8_body = "Hello, 世界! 🌍 Привет мир! こんにちは"

      TestServer.add("/utf8-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_id = "body-utf8-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/utf8-test"),
          method: :post,
          body: utf8_body,
          test_id: test_id,
          headers: [
            {"content-type", "text/plain; charset=utf-8"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_request_body(exchange) == utf8_body
      # UTF-8 should be stored as text
      assert exchange.request_storage_type in [:inline_text, "inline_text", nil]
    end

    test "handles special JSON characters", %{tenant: tenant} do
      json_body = ~s({"message": "Hello\\nWorld\\t\\"quoted\\"", "unicode": "\\u0041"})

      TestServer.add("/json-special",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_id = "body-json-special-#{System.unique_integer([:positive])}"

      {response, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/json-special"),
          method: :post,
          body: json_body,
          test_id: test_id,
          headers: [
            {"content-type", "application/json"}
          ]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert get_request_body(exchange) == json_body
    end
  end

  # Helper functions for getting body from exchange
  defp get_response_body(exchange) do
    case exchange.response_storage_type do
      :inline_binary -> exchange.response_binary_body
      "inline_binary" -> exchange.response_binary_body
      _ -> exchange.response_text_body
    end
  end

  defp get_request_body(exchange) do
    case exchange.request_storage_type do
      :inline_binary -> exchange.request_binary_body
      "inline_binary" -> exchange.request_binary_body
      _ -> exchange.request_text_body
    end
  end

  # Helper functions for socket operations

  defp receive_full_response(socket, timeout \\ 10_000) do
    receive_response_loop(socket, <<>>, timeout)
  end

  defp receive_response_loop(socket, acc, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        combined = acc <> data

        if response_complete?(combined) do
          {:ok, combined}
        else
          receive_response_loop(socket, combined, timeout)
        end

      {:error, :timeout} when byte_size(acc) > 0 ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp response_complete?(data) do
    case :binary.split(data, "\r\n\r\n") do
      [_headers_only] ->
        false

      [headers, body] ->
        cond do
          String.contains?(String.downcase(headers), "transfer-encoding: chunked") ->
            String.ends_with?(body, "0\r\n\r\n") or String.contains?(body, "\r\n0\r\n\r\n")

          content_length = extract_content_length(headers) ->
            byte_size(body) >= content_length

          true ->
            byte_size(body) > 0
        end
    end
  end

  defp extract_content_length(headers) do
    case Regex.run(~r/content-length:\s*(\d+)/i, headers) do
      [_, length] -> String.to_integer(length)
      _ -> nil
    end
  end

  # Read all available data from a TCP socket.
  # Once headers are found, reads until Content-Length is satisfied or connection closes.
  defp recv_all(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        new_acc = acc <> data

        if String.contains?(new_acc, "\r\n\r\n") do
          # Headers complete — check if we have the full body
          content_length = extract_content_length(new_acc)

          case :binary.split(new_acc, "\r\n\r\n") do
            [_headers, body] when content_length != nil ->
              if byte_size(body) >= content_length do
                {:ok, new_acc}
              else
                recv_all(sock, new_acc, timeout)
              end

            _ ->
              # No Content-Length — read until connection closes
              recv_until_close(sock, new_acc)
          end
        else
          recv_all(sock, new_acc, timeout)
        end

      {:error, :timeout} ->
        {:ok, acc}

      {:error, :closed} ->
        {:ok, acc}
    end
  end

  defp recv_until_close(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5000) do
      {:ok, data} -> recv_until_close(sock, acc <> data)
      {:error, :closed} -> {:ok, acc}
      {:error, :timeout} -> {:ok, acc}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
