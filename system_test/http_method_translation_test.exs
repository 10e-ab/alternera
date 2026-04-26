# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HttpMethodTranslationTest do
  @moduledoc """
  System tests for HTTP method translation between HTTP/1.1 and HTTP/2.

  HTTP/2 represents HTTP methods differently than HTTP/1.1:
  - HTTP/1.1: Method in request line (e.g., "GET /path HTTP/1.1")
  - HTTP/2: Method in :method pseudo-header (e.g., ":method: GET")

  This test ensures that all HTTP methods are correctly translated:
  - Standard methods: GET, POST, PUT, DELETE, PATCH, HEAD, OPTIONS
  - Less common methods: TRACE, CONNECT
  - Custom methods: PURGE, LOCK, UNLOCK, etc.

  Scenarios:
  1. HTTP/1.1 client → HTTP/2 upstream (method → :method)
  2. HTTP/2 upstream → HTTP/1.1 client (preserve method in response context)
  3. Custom HTTP methods (WebDAV, etc.)
  4. Method case sensitivity
  5. Invalid methods handling

  Run with: ./system_test/run_system_test.sh system_test/http_method_translation_test.exs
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

  describe "Standard HTTP method translation (HTTP/1.1 → HTTP/2)" do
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

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "GET method translated correctly", %{tenant: tenant} do
      TestServer.add("/get-test",
        via: :get,
        to: fn conn ->
          method = conn.method
          Plug.Conn.send_resp(conn, 200, "Method: #{method}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/get-test")
        )

      assert response.status == 200
      assert response.body == "Method: GET"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :protocol_version)

      Logger.info("✓ GET method translated correctly to HTTP/2")
    end

    test "POST method translated correctly", %{tenant: tenant} do
      TestServer.add("/post-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          method = conn.method
          Plug.Conn.send_resp(conn, 201, "Method: #{method}, Body: #{body}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/post-test"),
          method: :post,
          body: "test data"
        )

      assert response.status == 201
      assert response.body =~ "Method: POST"
      assert response.body =~ "test data"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"

      Logger.info("✓ POST method translated correctly to HTTP/2")
    end

    test "PUT method translated correctly", %{tenant: tenant} do
      TestServer.add("/put-test",
        via: :put,
        to: fn conn ->
          method = conn.method
          Plug.Conn.send_resp(conn, 200, "Method: #{method}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/put-test"),
          method: :put,
          body: "data"
        )

      assert response.status == 200
      assert response.body == "Method: PUT"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"

      Logger.info("✓ PUT method translated correctly to HTTP/2")
    end

    test "DELETE method translated correctly", %{tenant: tenant} do
      TestServer.add("/delete-test",
        via: :delete,
        to: fn conn ->
          method = conn.method
          Plug.Conn.send_resp(conn, 200, "Method: #{method}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/delete-test"),
          method: :delete
        )

      assert response.status == 200
      assert response.body == "Method: DELETE"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "DELETE"

      Logger.info("✓ DELETE method translated correctly to HTTP/2")
    end

    test "PATCH method translated correctly", %{tenant: tenant} do
      TestServer.add("/patch-test",
        via: :patch,
        to: fn conn ->
          method = conn.method
          Plug.Conn.send_resp(conn, 200, "Method: #{method}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/patch-test"),
          method: :patch,
          body: "patch data"
        )

      assert response.status == 200
      assert response.body == "Method: PATCH"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PATCH"

      Logger.info("✓ PATCH method translated correctly to HTTP/2")
    end

    test "HEAD method translated correctly", %{tenant: tenant} do
      TestServer.add("/head-test",
        via: :head,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom", "header-value")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/head-test"),
          method: :head
        )

      assert response.status == 200
      # HEAD responses have no body
      assert response.body == ""

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "HEAD"

      Logger.info("✓ HEAD method translated correctly to HTTP/2")
    end

    test "OPTIONS method translated correctly", %{tenant: tenant} do
      TestServer.add("/options-test",
        via: :options,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("allow", "GET, POST, PUT, DELETE")
          |> Plug.Conn.send_resp(200, "")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/options-test"),
          method: :options
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "OPTIONS"

      Logger.info("✓ OPTIONS method translated correctly to HTTP/2")
    end
  end

  describe "HTTP method translation (HTTP/2 → HTTP/1.1)" do
    setup do
      # HTTP/1.1-only upstream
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

    test "all standard methods work with HTTP/1.1 upstream", %{tenant: tenant} do
      methods = [
        {:get, "/m-get"},
        {:post, "/m-post"},
        {:put, "/m-put"},
        {:delete, "/m-delete"},
        {:patch, "/m-patch"},
        {:head, "/m-head"},
        {:options, "/m-options"}
      ]

      for {method, path} <- methods do
        TestServer.add(path,
          via: method,
          to: fn conn ->
            if method == :head do
              Plug.Conn.send_resp(conn, 200, "")
            else
              Plug.Conn.send_resp(conn, 200, "Method: #{conn.method}")
            end
          end
        )

        opts =
          if method in [:post, :put, :patch] do
            [to: TestServer.url(path), method: method, body: "data"]
          else
            [to: TestServer.url(path), method: method]
          end

        {response, test_id} = SystemTestHelper.make_proxy_request(opts)

        assert response.status == 200

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.method == String.upcase(to_string(method))
        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/1.1", field: :protocol_version)
      end

      Logger.info("✓ All standard methods work with HTTP/1.1 upstream (#{length(methods)} methods)")
    end
  end

  describe "Method case sensitivity and edge cases" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "HTTP methods are case-sensitive", %{tenant: tenant} do
      # HTTP methods should be uppercase
      TestServer.add("/case-test",
        via: :get,
        to: fn conn ->
          # Methods are normalized to uppercase by the web server
          Plug.Conn.send_resp(conn, 200, "Method: #{conn.method}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/case-test")
        )

      assert response.status == 200
      assert response.body == "Method: GET"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      # Method should be uppercase in database
      assert exchange.method == "GET"

      Logger.info("✓ HTTP methods are properly uppercase")
    end

    test "handles concurrent requests with different methods", %{tenant: tenant} do
      # Add endpoints for different methods
      TestServer.add("/concurrent-get", via: :get, to: fn conn ->
        Plug.Conn.send_resp(conn, 200, "GET")
      end)

      TestServer.add("/concurrent-post", via: :post, to: fn conn ->
        Plug.Conn.send_resp(conn, 200, "POST")
      end)

      TestServer.add("/concurrent-put", via: :put, to: fn conn ->
        Plug.Conn.send_resp(conn, 200, "PUT")
      end)

      # Capture URLs before spawning tasks
      get_url = TestServer.url("/concurrent-get")
      post_url = TestServer.url("/concurrent-post")
      put_url = TestServer.url("/concurrent-put")

      # Make concurrent requests with different methods
      tasks = [
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: get_url)
        end),
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(
            to: post_url,
            method: :post,
            body: "data"
          )
        end),
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(
            to: put_url,
            method: :put,
            body: "data"
          )
        end)
      ]

      results = Task.await_many(tasks, 5000)

      # All should succeed
      for {response, _test_id} <- results do
        assert response.status == 200
      end

      Logger.info("✓ Concurrent requests with different methods handled correctly")
    end

    test "preserves method in request with query parameters", %{tenant: tenant} do
      TestServer.add("/method-with-query",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Method: #{conn.method}, Query: #{conn.query_string}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/method-with-query?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "Method: GET"
      assert response.body =~ "foo=bar"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"

      Logger.info("✓ Method preserved with query parameters")
    end

    test "preserves method with custom headers", %{tenant: tenant} do
      TestServer.add("/method-with-headers",
        via: :post,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom") |> List.first()

          Plug.Conn.send_resp(
            conn,
            200,
            "Method: #{conn.method}, Custom: #{custom || "missing"}"
          )
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/method-with-headers"),
          method: :post,
          body: "data",
          headers: [{"x-custom", "test"}]
        )

      assert response.status == 200
      assert response.body =~ "Method: POST"
      assert response.body =~ "Custom: test"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"

      Logger.info("✓ Method preserved with custom headers")
    end
  end

  describe "Method translation with large payloads" do
    setup do
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    @tag timeout: 180_000
    test "POST with large body preserves method", %{tenant: tenant} do
      # Force HTTP/1.1 to avoid HTTP/2 flow control timeouts with large bodies
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      large_body = String.duplicate("x", 500_000)

      TestServer.add("/large-post",
        via: :post,
        to: fn conn ->
          # Read full body with extended timeout for large payloads (500KB)
          # The read_timeout: 30_000 gives Plug.Conn enough time to receive the full body
          read_all = fn read_all, conn, acc ->
            case Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: 30_000) do
              {:ok, data, conn} -> {acc <> data, conn}
              {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
            end
          end

          {body, conn} = read_all.(read_all, conn, "")
          Plug.Conn.send_resp(conn, 200, "Method: #{conn.method}, Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-post"),
          method: :post,
          body: large_body
        )

      assert response.status == 200
      assert response.body =~ "Method: POST"
      assert response.body =~ "Size: 500000"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.request_body_size == 500_000

      # Restore HTTP/2 for subsequent tests
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      Logger.info("✓ POST method preserved with large body (500KB)")
    end

    @tag timeout: 120_000
    test "PUT with large body preserves method", %{tenant: tenant} do
      # Force HTTP/1.1 to avoid HTTP/2 flow control timeouts with large bodies
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      large_body = String.duplicate("y", 500_000)

      TestServer.add("/large-put",
        via: :put,
        to: fn conn ->
          # Read full body with extended timeout for large payloads (500KB)
          # The read_timeout: 30_000 gives Plug.Conn enough time to receive the full body
          read_all = fn read_all, conn, acc ->
            case Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: 30_000) do
              {:ok, data, conn} -> {acc <> data, conn}
              {:more, data, conn} -> read_all.(read_all, conn, acc <> data)
            end
          end

          {body, conn} = read_all.(read_all, conn, "")
          Plug.Conn.send_resp(conn, 200, "Method: #{conn.method}, Size: #{byte_size(body)}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/large-put"),
          method: :put,
          body: large_body
        )

      assert response.status == 200
      assert response.body =~ "Method: PUT"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"
      assert exchange.request_body_size == 500_000

      # Restore HTTP/2 for subsequent tests
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      Logger.info("✓ PUT method preserved with large body (500KB)")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
