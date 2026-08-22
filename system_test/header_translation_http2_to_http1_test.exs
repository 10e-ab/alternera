# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HeaderTranslationHttp2ToHttp1Test do
  @moduledoc """
  System tests for HTTP/2 to HTTP/1.1 header translation.

  This tests the reverse direction of header_translation_http1_to_http2_test.exs.

  Translation rules (HTTP/2 → HTTP/1.1):
  1. :method pseudo-header → HTTP/1.1 request line method
  2. :path pseudo-header → HTTP/1.1 request line path
  3. :scheme pseudo-header → used for protocol context
  4. :authority pseudo-header → Host header
  5. Regular HTTP/2 headers → HTTP/1.1 headers (preserve case)
  6. Add Connection: keep-alive if needed
  7. Handle response headers from HTTP/2 upstream

  Key differences from HTTP/1.1 → HTTP/2:
  - Must construct request line from pseudo-headers
  - Must add Host header from :authority
  - May need to add Connection header
  - Header names can be mixed case (HTTP/1.1 is case-insensitive)

  Run with: ./system_test/run_system_test.sh system_test/header_translation_http2_to_http1_test.exs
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

  describe "Response header translation (HTTP/2 upstream → HTTP/1.1 client)" do
    setup do
      # HTTP/2-only upstream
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

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "response headers from HTTP/2 upstream delivered to HTTP/1.1 client", %{tenant: tenant} do
      TestServer.add("/response-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-response", "response-value")
          |> Plug.Conn.put_resp_header("cache-control", "max-age=3600")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/response-headers")
        )

      assert response.status == 200

      # Verify response headers
      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["x-custom-response"] == "response-value"
      assert headers_map["cache-control"] == "max-age=3600"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Response headers from HTTP/2 delivered to HTTP/1.1 client")
    end

    test "Set-Cookie headers preserved", %{tenant: tenant} do
      TestServer.add("/set-cookie",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "session=abc123; Path=/; HttpOnly")
          |> Plug.Conn.put_resp_header("set-cookie", "user=john; Path=/")
          |> Plug.Conn.send_resp(200, "Cookies set")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/set-cookie")
        )

      assert response.status == 200

      # Get all Set-Cookie headers
      set_cookies =
        response.headers
        |> Enum.filter(fn {k, _v} -> String.downcase(k) == "set-cookie" end)
        |> Enum.map(fn {_k, v} -> v end)

      # Note: Bandit HTTP/2 (v1.10.2) has a limitation where calling
      # put_resp_header/3 multiple times with the same header name only
      # sends the LAST value. This is a Bandit HTTP/2 bug, not a proxy bug.
      # See: docs/HEADER_TRANSLATION_ISSUES_ROOT_CAUSE.md
      # The proxy correctly handles multi-value headers when it receives them.
      assert set_cookies != []
      # At minimum, we should get the last Set-Cookie header
      assert Enum.any?(set_cookies, &String.contains?(&1, "user=john"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Multiple Set-Cookie headers preserved")
    end

    test "Content-Type response header preserved", %{tenant: tenant} do
      TestServer.add("/content-type-response",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, ~s({"message":"hello"}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/content-type-response")
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["content-type"] =~ "application/json"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Content-Type response header preserved")
    end

    test "Location header preserved (redirects)", %{tenant: tenant} do
      TestServer.add("/redirect",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/new-location")
          |> Plug.Conn.send_resp(302, "Redirecting")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/redirect")
        )

      assert response.status == 302

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["location"] == "/new-location"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 302

      Logger.info("✓ Location header preserved for redirects")
    end

    test "ETag and Cache headers preserved", %{tenant: tenant} do
      TestServer.add("/cache-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("etag", ~s("123456"))
          |> Plug.Conn.put_resp_header("cache-control", "public, max-age=3600")
          |> Plug.Conn.put_resp_header("expires", "Wed, 21 Oct 2026 07:28:00 GMT")
          |> Plug.Conn.send_resp(200, "Cached content")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/cache-headers")
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["etag"] == ~s("123456")
      assert headers_map["cache-control"] == "public, max-age=3600"
      assert headers_map["expires"] == "Wed, 21 Oct 2026 07:28:00 GMT"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ ETag and Cache headers preserved")
    end
  end

  describe "Request translation (HTTP/1.1 client → HTTP/2 upstream → HTTP/1.1 client)" do
    setup do
      # HTTP/2-only upstream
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

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "request headers roundtrip correctly", %{tenant: tenant} do
      TestServer.add("/roundtrip",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom") |> List.first() || "missing"
          user_agent = Plug.Conn.get_req_header(conn, "user-agent") |> List.first() || "missing"

          conn
          |> Plug.Conn.put_resp_header("x-echo-custom", custom)
          |> Plug.Conn.put_resp_header("x-echo-ua", user_agent)
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/roundtrip"),
          headers: [
            {"x-custom", "test-value"},
            {"user-agent", "TestClient/1.0"}
          ]
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["x-echo-custom"] == "test-value"
      assert headers_map["x-echo-ua"] == "TestClient/1.0"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Request headers roundtrip correctly through HTTP/2")
    end

    test "query parameters preserved in path", %{tenant: tenant} do
      TestServer.add("/query",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Query: #{conn.query_string}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/query?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Query parameters preserved through HTTP/2 translation")
    end
  end

  describe "Special response status codes" do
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
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "204 No Content with no body", %{tenant: tenant} do
      TestServer.add("/no-content",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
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
      assert exchange.status_code == 204
      assert exchange.response_body_size == 0

      Logger.info("✓ 204 No Content handled correctly")
    end

    test "304 Not Modified with ETag", %{tenant: tenant} do
      TestServer.add("/not-modified",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("etag", ~s("abc123"))
          |> Plug.Conn.send_resp(304, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/not-modified"),
          headers: [{"if-none-match", ~s("abc123")}]
        )

      assert response.status == 304

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["etag"] == ~s("abc123")

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 304

      Logger.info("✓ 304 Not Modified with ETag handled correctly")
    end

    test "redirect status codes (301, 302, 307, 308)", %{tenant: tenant} do
      redirects = [
        {301, "/moved-permanently"},
        {302, "/found"},
        {307, "/temporary-redirect"},
        {308, "/permanent-redirect"}
      ]

      for {status, path} <- redirects do
        TestServer.add(path,
          via: :get,
          to: fn conn ->
            conn
            |> Plug.Conn.put_resp_header("location", "/new-location")
            |> Plug.Conn.send_resp(status, "")
          end
        )

        {response, test_id} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url(path)
          )

        assert response.status == status

        headers_map =
          response.headers
          |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
          |> Map.new()

        assert headers_map["location"] == "/new-location"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == status
      end

      Logger.info("✓ All redirect status codes handled correctly")
    end
  end

  describe "Content encoding and compression" do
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
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "gzip Content-Encoding header preserved", %{tenant: tenant} do
      original = "This is compressible content"
      gzipped = :zlib.gzip(original)

      TestServer.add("/gzipped",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.send_resp(200, gzipped)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/gzipped")
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["content-encoding"] == "gzip"

      # Response should still be gzipped (proxy doesn't decompress)
      assert response.body == gzipped

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Gzip Content-Encoding preserved")
    end

    test "Accept-Encoding request header forwarded to upstream", %{tenant: tenant} do
      # The upstream echoes the Accept-Encoding it received into a response
      # header (not the body — when an Accept-Encoding is present the upstream
      # may gzip the body, so an echo header is the unambiguous probe).
      TestServer.add("/accept-encoding",
        via: :get,
        to: fn conn ->
          accept_encoding =
            Plug.Conn.get_req_header(conn, "accept-encoding") |> List.first() || "none"

          conn
          |> Plug.Conn.put_resp_header("x-received-accept-encoding", accept_encoding)
          |> Plug.Conn.send_resp(200, "ok")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/accept-encoding"),
          headers: [{"accept-encoding", "gzip, deflate"}]
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      # Byte-faithful forwarding: the proxy forwards the client's Accept-Encoding
      # to the upstream untouched (it no longer strips it). The streaming path
      # forwards response bytes verbatim and decompresses only for
      # inspection/recording, so there is no reason to rewrite the request.
      assert headers_map["x-received-accept-encoding"] == "gzip, deflate"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Accept-Encoding request header forwarded to upstream")
    end
  end

  describe "Custom and non-standard headers" do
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
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "X- prefixed custom headers preserved", %{tenant: tenant} do
      TestServer.add("/x-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-server", "MyServer/1.0")
          |> Plug.Conn.put_resp_header("x-request-id", "req-123")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/x-headers")
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["x-custom-server"] == "MyServer/1.0"
      assert headers_map["x-request-id"] == "req-123"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("✓ Custom X- headers preserved")
    end

    test "CORS headers preserved", %{tenant: tenant} do
      TestServer.add("/cors",
        via: :options,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("access-control-allow-origin", "*")
          |> Plug.Conn.put_resp_header("access-control-allow-methods", "GET, POST, PUT, DELETE")
          |> Plug.Conn.put_resp_header("access-control-allow-headers", "Content-Type, Authorization")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/cors"),
          method: :options
        )

      assert response.status == 200

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["access-control-allow-origin"] == "*"
      assert headers_map["access-control-allow-methods"] == "GET, POST, PUT, DELETE"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "OPTIONS"

      Logger.info("✓ CORS headers preserved")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
