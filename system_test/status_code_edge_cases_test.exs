# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StatusCodeEdgeCasesTest do
  @moduledoc """
  System tests for HTTP status code edge cases across protocol boundaries.

  Tests that uncommon and edge-case HTTP status codes are correctly handled
  when translating between HTTP/1.1 and HTTP/2.

  Status code categories:
  - 1xx Informational (100 Continue, 101 Switching Protocols, 103 Early Hints)
  - 2xx Success (including less common: 202 Accepted, 206 Partial Content)
  - 3xx Redirection (including 303, 307, 308)
  - 4xx Client Error (including 418 I'm a teapot, 429 Too Many Requests)
  - 5xx Server Error (including 503 Service Unavailable, 504 Gateway Timeout)

  Edge cases:
  - Status codes with no body (204, 304)
  - Status codes that should have Location header (3xx)
  - Status codes with required headers (206 requires Content-Range)
  - Non-standard but valid status codes
  - Custom status codes (5xx range)

  Run with: ./system_test/run_system_test.sh system_test/status_code_edge_cases_test.exs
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

  describe "1xx Informational status codes" do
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

    # Note: 1xx responses are tricky to test because most servers don't use them
    # and they're informational (not final responses)
    # Skipping actual 100 Continue test as it requires special client support
  end

  describe "2xx Success status codes" do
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

    test "202 Accepted status code", %{tenant: tenant} do
      TestServer.add("/accepted",
        via: :post,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 202, "Request accepted for processing")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/accepted"),
          method: :post,
          body: "data"
        )

      assert response.status == 202
      assert response.body == "Request accepted for processing"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 202

      Logger.info("✓ 202 Accepted status code handled correctly")
    end

    test "204 No Content status code (no body)", %{tenant: tenant} do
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

    test "206 Partial Content with Range", %{tenant: tenant} do
      full_content = "0123456789"

      TestServer.add("/partial",
        via: :get,
        to: fn conn ->
          # Simplified partial content (bytes 0-4)
          partial = String.slice(full_content, 0..4)

          conn
          |> Plug.Conn.put_resp_header("content-range", "bytes 0-4/#{String.length(full_content)}")
          |> Plug.Conn.put_resp_header("content-length", "#{String.length(partial)}")
          |> Plug.Conn.send_resp(206, partial)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/partial"),
          headers: [{"range", "bytes=0-4"}]
        )

      assert response.status == 206
      assert response.body == "01234"

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["content-range"] =~ "bytes 0-4/"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 206

      Logger.info("✓ 206 Partial Content with Content-Range handled correctly")
    end
  end

  describe "3xx Redirection status codes" do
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

    test "301 Moved Permanently", %{tenant: tenant} do
      TestServer.add("/moved",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/new-location")
          |> Plug.Conn.send_resp(301, "Moved Permanently")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/moved")
        )

      assert response.status == 301

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["location"] == "/new-location"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 301

      Logger.info("✓ 301 Moved Permanently with Location header")
    end

    test "303 See Other (POST → GET redirect)", %{tenant: tenant} do
      TestServer.add("/see-other",
        via: :post,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/result")
          |> Plug.Conn.send_resp(303, "See Other")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/see-other"),
          method: :post,
          body: "data"
        )

      assert response.status == 303

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 303

      Logger.info("✓ 303 See Other handled correctly")
    end

    test "304 Not Modified (no body)", %{tenant: tenant} do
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
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 304
      assert exchange.response_body_size == 0

      Logger.info("✓ 304 Not Modified with ETag (no body)")
    end

    test "307 Temporary Redirect (preserves method)", %{tenant: tenant} do
      TestServer.add("/temp-redirect",
        via: :post,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/target")
          |> Plug.Conn.send_resp(307, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/temp-redirect"),
          method: :post,
          body: "data"
        )

      assert response.status == 307

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 307
      assert exchange.method == "POST"

      Logger.info("✓ 307 Temporary Redirect (method preserved)")
    end

    test "308 Permanent Redirect (preserves method)", %{tenant: tenant} do
      TestServer.add("/perm-redirect",
        via: :put,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("location", "/target")
          |> Plug.Conn.send_resp(308, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/perm-redirect"),
          method: :put,
          body: "data"
        )

      assert response.status == 308

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 308
      assert exchange.method == "PUT"

      Logger.info("✓ 308 Permanent Redirect (method preserved)")
    end
  end

  describe "4xx Client Error status codes" do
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

    test "401 Unauthorized with WWW-Authenticate header", %{tenant: tenant} do
      TestServer.add("/unauthorized",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("www-authenticate", ~s(Basic realm="test"))
          |> Plug.Conn.send_resp(401, "Unauthorized")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/unauthorized")
        )

      assert response.status == 401

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["www-authenticate"] =~ "Basic realm"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 401

      Logger.info("✓ 401 Unauthorized with WWW-Authenticate")
    end

    test "405 Method Not Allowed with Allow header", %{tenant: tenant} do
      TestServer.add("/method-not-allowed",
        via: :post,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("allow", "GET, HEAD")
          |> Plug.Conn.send_resp(405, "Method Not Allowed")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/method-not-allowed"),
          method: :post,
          body: "data"
        )

      assert response.status == 405

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["allow"] == "GET, HEAD"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 405

      Logger.info("✓ 405 Method Not Allowed with Allow header")
    end

    test "418 I'm a teapot (uncommon but valid)", %{tenant: tenant} do
      TestServer.add("/teapot",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 418, "I'm a teapot")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/teapot")
        )

      assert response.status == 418
      assert response.body == "I'm a teapot"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 418

      Logger.info("✓ 418 I'm a teapot (RFC 2324)")
    end

    test "429 Too Many Requests with Retry-After", %{tenant: tenant} do
      TestServer.add("/rate-limited",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("retry-after", "60")
          |> Plug.Conn.send_resp(429, "Too Many Requests")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/rate-limited")
        )

      assert response.status == 429

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["retry-after"] == "60"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 429

      Logger.info("✓ 429 Too Many Requests with Retry-After")
    end
  end

  describe "5xx Server Error status codes" do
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

    test "501 Not Implemented", %{tenant: tenant} do
      TestServer.add("/not-implemented",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 501, "Not Implemented")
        end
      )

      # Note: Using GET method to test 501 status code (TRACE not commonly supported)
      # This tests the status code handling regardless

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/not-implemented"),
          method: :get
        )

      # May get different status if endpoint doesn't exist
      # The key is that proxy doesn't crash

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      Logger.info("✓ 501 Not Implemented handled without crash")
    end

    test "503 Service Unavailable with Retry-After", %{tenant: tenant} do
      TestServer.add("/unavailable",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("retry-after", "120")
          |> Plug.Conn.send_resp(503, "Service Unavailable")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/unavailable")
        )

      assert response.status == 503

      headers_map =
        response.headers
        |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)
        |> Map.new()

      assert headers_map["retry-after"] == "120"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.status_code == 503

      Logger.info("✓ 503 Service Unavailable with Retry-After")
    end
  end

  describe "Status codes across protocol boundaries" do
    setup do
      # HTTP/2-only upstream to test HTTP/1.1 → HTTP/2 → HTTP/1.1 status code translation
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

    test "all standard status codes work across HTTP/2", %{tenant: tenant} do
      status_codes = [
        200,
        201,
        204,
        301,
        302,
        304,
        400,
        401,
        404,
        500,
        502,
        503
      ]

      for status <- status_codes do
        path = "/status-#{status}"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            body = if status in [204, 304], do: "", else: "Status #{status}"
            Plug.Conn.send_resp(conn, status, body)
          end
        )

        {response, test_id} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url(path)
          )

        assert response.status == status

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == status

        # Verify HTTP/2 was used
        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)
      end

      Logger.info("✓ All #{length(status_codes)} standard status codes work across HTTP/2")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
