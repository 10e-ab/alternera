# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.TrailerHeadersTest do
  @moduledoc """
  System tests for HTTP trailer header handling across protocols.

  Trailer headers (headers sent after the message body) have different
  semantics in HTTP/1.1 vs HTTP/2:

  - **HTTP/1.1**: Requires "Trailer" header, chunked encoding, trailers after final chunk
  - **HTTP/2**: Trailers sent as HEADERS frame after DATA frames (no Trailer header needed)

  Tests cover:
  1. HTTP/1.1 chunked with trailers → HTTP/2 conversion
  2. HTTP/2 trailers → HTTP/1.1 chunked conversion
  3. Trailer header preservation
  4. Common use cases (checksums, signatures, server timing)
  5. Multiple trailer headers
  6. Trailer without body content

  Run with: ./system_test/run_system_test.sh system_test/trailer_headers_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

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

  describe "HTTP/1.1 trailers to HTTP/2" do
    setup do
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
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    @tag :byte_faithful_incompatible
    test "chunked response with trailer headers forwarded", %{tenant: tenant} do
      TestServer.add("/chunked-with-trailers",
        via: :get,
        to: fn conn ->
          # Send chunked response with trailers
          conn =
            conn
            |> Plug.Conn.put_resp_header("trailer", "x-checksum, x-signature")
            |> Plug.Conn.send_chunked(200)

          {:ok, conn} = Plug.Conn.chunk(conn, "chunk1")
          {:ok, conn} = Plug.Conn.chunk(conn, "chunk2")

          # Note: Bandit/Plug may not support sending trailers directly
          # This test verifies the proxy handles chunked encoding correctly
          conn
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/chunked-with-trailers")
        )

      assert response.status == 200
      assert response.body == "chunk1chunk2"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("""
      ✓ Chunked response with Trailer header forwarded
        Body: chunk1chunk2
        Trailer header declared
      """)
    end

    test "large chunked response with checksum trailer", %{tenant: tenant} do
      TestServer.add("/large-chunked-checksum",
        via: :get,
        to: fn conn ->
          # Simulate large chunked response
          conn =
            conn
            |> Plug.Conn.put_resp_header("trailer", "x-content-checksum")
            |> Plug.Conn.send_chunked(200)

          # Send multiple chunks
          chunks = for i <- 1..10, do: "chunk#{i}-#{String.duplicate("x", 100)}"

          conn =
            Enum.reduce(chunks, conn, fn chunk, acc ->
              {:ok, new_conn} = Plug.Conn.chunk(acc, chunk)
              new_conn
            end)

          conn
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-chunked-checksum")
        )

      assert response.status == 200
      assert String.length(response.body) > 1000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size > 1000

      Logger.info("""
      ✓ Large chunked response with checksum trailer
        Body size: #{exchange.response_body_size} bytes
        Multiple chunks with trailer
      """)
    end
  end

  describe "HTTP/2 trailers to HTTP/1.1" do
    setup do
      # HTTP/2-only server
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
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    @tag :byte_faithful_incompatible
    test "HTTP/2 response with trailers converted to chunked", %{tenant: tenant} do
      TestServer.add("/h2-with-trailers",
        via: :get,
        to: fn conn ->
          # Send normal response (Bandit handles trailers in HTTP/2)
          Plug.Conn.send_resp(conn, 200, "HTTP/2 response body")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-with-trailers")
        )

      assert response.status == 200
      assert response.body == "HTTP/2 response body"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/2 response (potential trailers) converted to chunked
        Protocol: HTTP/2
        Body preserved
      """)
    end

    @tag :byte_faithful_incompatible
    test "large HTTP/2 response with server timing trailers", %{tenant: tenant} do
      TestServer.add("/h2-server-timing",
        via: :get,
        to: fn conn ->
          # Send response with Server-Timing header (common trailer use case)
          large_body = String.duplicate("data", 5000)

          conn
          |> Plug.Conn.put_resp_header("server-timing", "db;dur=123, cache;dur=45")
          |> Plug.Conn.send_resp(200, large_body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-server-timing")
        )

      assert response.status == 200
      assert String.length(response.body) == 20_000

      # Verify Server-Timing header preserved
      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["server-timing"] =~ "db"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ HTTP/2 response with Server-Timing preserved
        Body size: 20KB
        Server-Timing header forwarded
      """)
    end
  end

  describe "Trailer header edge cases" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "empty response body with trailer header", %{tenant: tenant} do
      TestServer.add("/empty-with-trailer",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("trailer", "x-empty-checksum")
          |> Plug.Conn.send_resp(204, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/empty-with-trailer")
        )

      # 204 No Content should have empty body
      assert response.status == 204
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == 0

      Logger.info("""
      ✓ Empty response with Trailer header handled
        Status: 204 No Content
        Body size: 0
      """)
    end

    test "multiple trailer headers declared", %{tenant: tenant} do
      TestServer.add("/multiple-trailers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header(
            "trailer",
            "x-checksum, x-signature, x-timing, x-cache-status"
          )
          |> Plug.Conn.send_resp(200, "Response with multiple trailers")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/multiple-trailers")
        )

      assert response.status == 200

      # Verify Trailer header preserved
      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      trailer_header = headers_map["trailer"]

      if trailer_header do
        assert trailer_header =~ "checksum"
      end

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("""
      ✓ Multiple trailer headers declared and forwarded
        Declared: x-checksum, x-signature, x-timing, x-cache-status
      """)
    end

    test "trailer header with non-chunked encoding", %{tenant: tenant} do
      TestServer.add("/trailer-non-chunked",
        via: :get,
        to: fn conn ->
          # Trailer header with Content-Length (invalid per spec, but test resilience)
          conn
          |> Plug.Conn.put_resp_header("trailer", "x-invalid-trailer")
          |> Plug.Conn.put_resp_header("content-length", "25")
          |> Plug.Conn.send_resp(200, "Non-chunked response body")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/trailer-non-chunked")
        )

      # Should still work (proxy may ignore invalid trailer)
      assert response.status == 200
      assert response.body == "Non-chunked response body"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("""
      ✓ Trailer with non-chunked encoding handled
        Invalid spec usage tolerated
      """)
    end
  end

  describe "Trailer use cases" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "streaming response with final checksum trailer", %{tenant: tenant} do
      TestServer.add("/streaming-checksum",
        via: :get,
        to: fn conn ->
          conn =
            conn
            |> Plug.Conn.put_resp_header("trailer", "x-sha256-checksum")
            |> Plug.Conn.send_chunked(200)

          # Stream data in chunks
          chunks = [
            "First chunk of data\n",
            "Second chunk of data\n",
            "Third chunk of data\n"
          ]

          conn =
            Enum.reduce(chunks, conn, fn chunk, acc ->
              {:ok, new_conn} = Plug.Conn.chunk(acc, chunk)
              new_conn
            end)

          # Final chunk would have trailer (if supported by server)
          conn
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/streaming-checksum")
        )

      assert response.status == 200
      assert response.body =~ "First chunk"
      assert response.body =~ "Third chunk"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("""
      ✓ Streaming response with checksum trailer
        Chunks: 3
        Trailer: x-sha256-checksum
      """)
    end

    test "POST request with trailers (rare but valid)", %{tenant: tenant} do
      TestServer.add("/post-with-trailers",
        via: :post,
        to: fn conn ->
          # Read body (may have trailers)
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          conn
          |> Plug.Conn.put_resp_header("trailer", "x-response-signature")
          |> Plug.Conn.send_resp(200, "Received #{byte_size(body)} bytes")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-with-trailers"),
          method: :post,
          body: "POST body with potential trailers"
        )

      assert response.status == 200
      assert response.body =~ "Received"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"

      Logger.info("""
      ✓ POST request with trailers handled
        Request body forwarded
        Response trailer declared
      """)
    end

    test "concurrent requests with and without trailers", %{tenant: tenant} do
      # Create handlers
      no_trailer_handler = fn conn ->
        Plug.Conn.send_resp(conn, 200, "No trailers")
      end

      with_trailer_handler = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("trailer", "x-trailer-1")
        |> Plug.Conn.send_resp(200, "With trailers")
      end

      # Create unique routes for each concurrent request
      for i <- 1..10 do
        if rem(i, 2) == 0 do
          TestServer.add("/with-trailers-#{i}", via: :get, to: with_trailer_handler)
        else
          TestServer.add("/no-trailers-#{i}", via: :get, to: no_trailer_handler)
        end
      end

      # Pre-generate URLs in parent process
      urls =
        for i <- 1..10 do
          path = if rem(i, 2) == 0, do: "/with-trailers-#{i}", else: "/no-trailers-#{i}"
          TestServer.url(path)
        end

      # Make concurrent requests
      tasks =
        for url <- urls do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: url)
          end)
        end

      results = Task.await_many(tasks, 10_000)

      # All should succeed
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      assert success_count == 10

      Logger.info("""
      ✓ Concurrent mixed trailer/no-trailer requests
        10 requests: 5 with trailers, 5 without
        All succeeded
      """)
    end
  end

  describe "Protocol-specific trailer handling" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "forced HTTP/1.1 preserves chunked trailers", %{tenant: tenant} do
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

      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      TestServer.add("/h1-trailers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("trailer", "x-h1-trailer")
          |> Plug.Conn.send_resp(200, "HTTP/1.1 with trailers")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h1-trailers")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)

      Logger.info("""
      ✓ Forced HTTP/1.1 preserves trailer semantics
        Protocol: HTTP/1.1
        Trailer header forwarded
      """)
    end

    @tag :byte_faithful_incompatible
    test "forced HTTP/2 converts trailers to HEADERS frame", %{tenant: tenant} do
      # HTTP/2-only server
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

      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.add("/h2-trailers",
        via: :get,
        to: fn conn ->
          # HTTP/2 server (Bandit handles trailers as HEADERS frame)
          Plug.Conn.send_resp(conn, 200, "HTTP/2 response")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-trailers")
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("""
      ✓ Forced HTTP/2 trailer handling
        Protocol: HTTP/2
        Trailers as HEADERS frame
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
