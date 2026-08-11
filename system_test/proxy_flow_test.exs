# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProxyFlowTest do
  @moduledoc """
  System tests for core proxy request flow functionality.
  Tests various HTTP methods, headers, cookies, query parameters,
  error handling, timeouts, and payload handling.

  Run with: elixir system_test/proxy_flow_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    # Start the resource tracker (handle already started)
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
    # Start TestServer mock server for this test
    TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    # IMPORTANT: System tests must NEVER create random tenants!
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  defp test_url(path) do
    TestServer.url(path)
  end

  describe "HTTP methods" do
    test "forwards GET requests correctly", %{tenant: tenant} do
      TestServer.add("/echo",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/echo"),
          method: :get
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"

      # Timing fields: total and TTFB are always recorded; a bodyless GET
      # has no upload to time.
      assert is_integer(exchange.response_time_us) and exchange.response_time_us > 0
      assert is_integer(exchange.first_byte_response_time_us)
      assert exchange.first_byte_response_time_us <= exchange.response_time_us
      assert exchange.request_body_received_us == nil
    end

    test "forwards POST requests with body", %{tenant: tenant} do
      request_body = Jason.encode!(%{"name" => "Test User", "email" => "test@example.com"})

      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body == request_body
          Plug.Conn.send_resp(conn, 200, "POST OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/echo"),
          method: :post,
          headers: [{"Content-Type", "application/json"}],
          body: request_body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "POST"
      assert exchange.request_text_body =~ "Test User"

      # Timing decomposition on a request WITH a body: the upload finished
      # before the upstream's response head arrived, which preceded the
      # response completing.
      assert is_integer(exchange.request_body_received_us)
      assert exchange.request_body_received_us >= 0
      assert is_integer(exchange.first_byte_response_time_us)
      assert exchange.request_body_received_us <= exchange.first_byte_response_time_us
      assert exchange.first_byte_response_time_us <= exchange.response_time_us
    end

    test "forwards PUT requests", %{tenant: tenant} do
      request_body = Jason.encode!(%{"id" => 123, "status" => "updated"})

      TestServer.add("/resource/123",
        via: :put,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "PUT OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/resource/123"),
          method: :put,
          headers: [{"Content-Type", "application/json"}],
          body: request_body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "PUT"
    end

    test "forwards PATCH requests", %{tenant: tenant} do
      request_body = Jason.encode!(%{"status" => "patched"})

      TestServer.add("/resource/456",
        via: :patch,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "PATCH OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/resource/456"),
          method: :patch,
          headers: [{"Content-Type", "application/json"}],
          body: request_body
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "PATCH"
    end

    test "forwards DELETE requests", %{tenant: tenant} do
      TestServer.add("/resource/789",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "DELETE OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/resource/789"),
          method: :delete
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "DELETE"
    end
  end

  describe "Headers handling" do
    test "preserves custom headers in requests", %{tenant: tenant} do
      TestServer.add("/echo",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      custom_headers = [
        {"X-Custom-Header", "custom-value"},
        {"X-Request-ID", "abc-123-def"},
        {"Accept", "application/json"}
      ]

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/echo"),
          headers: custom_headers
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
      assert exchange.request_headers["x-custom-header"] == "custom-value"
      assert exchange.request_headers["x-request-id"] == "abc-123-def"
    end
  end

  describe "Query parameters" do
    test "forwards query parameters correctly", %{tenant: tenant} do
      TestServer.add("/search",
        via: :get,
        to: fn conn ->
          assert conn.query_string == "q=elixir&page=2&limit=50"
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: test_url("/search?q=elixir&page=2&limit=50"))

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
      assert exchange.query_params["q"] == "elixir"
      assert exchange.query_params["page"] == "2"
    end
  end

  describe "Exchange recording" do
    # Asserts recorded client_ip == 127.0.0.3 (ip-mode source binding)
    @tag :requires_ip_auth
    test "records all request details in database", %{tenant: tenant} do
      request_body = Jason.encode!(%{"test" => "data"})

      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, ~s({"result": "ok"}))
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/echo?param=value"),
          method: :post,
          headers: [
            {"Content-Type", "application/json"},
            {"X-Custom", "header-value"}
          ],
          body: request_body
        )

      assert response.status == 201

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Verify recorded details
      assert exchange.method == "POST"
      assert exchange.url =~ "/echo"
      assert exchange.status_code == 201
      assert exchange.request_text_body =~ "test"
      assert exchange.request_headers["content-type"] == "application/json"
      assert exchange.request_headers["x-custom"] == "header-value"
      assert exchange.client_ip == "127.0.0.3"
      assert exchange.response_time_us >= 0
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
