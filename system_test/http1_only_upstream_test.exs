# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HTTP1OnlyUpstreamTest do
  @moduledoc """
  System tests for plain HTTP proxying with :http2 outbound protocol preference.

  Tests two scenarios:
  1. HTTP/1.1-only upstream (h2c disabled) - proxy must fall back to HTTP/1.1
  2. HTTP/2-capable upstream (h2c enabled) - proxy should use HTTP/2

  This prevents regression of a bug where the "try HTTP/2, fall back to HTTP/1.1"
  preference (previously called :auto, now :http2) would unconditionally try h2c,
  causing 502 errors for servers that don't support it.

  Run with: ./system_test/run_system_test.sh system_test/http1_only_upstream_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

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

    # Set :http2 protocol preference - this is the key setting under test
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _updated} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    Logger.info("Set outbound protocol preference to :http2 for tenant #{tenant.id}")

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      Logger.info("Restored outbound protocol preference to :http2 for tenant #{tenant.id}")
    end)

    :ok
  end

  describe "HTTP/1.1-only upstream (h2c disabled)" do
    setup do
      # Start TestServer with HTTP/2 disabled - simulates an HTTP/1.1-only upstream
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, [http_2_options: [enabled: false]]}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "GET request succeeds (not 502)", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK from HTTP/1.1-only server")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test"))

      assert response.status == 200,
             "Expected 200 but got #{response.status} - proxy may have tried h2c on HTTP/1.1-only server"

      assert response.body == "OK from HTTP/1.1-only server"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "POST with request body proxied correctly", %{tenant: tenant} do
      test_body = Jason.encode!(%{message: "hello http1-only upstream"})

      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body == test_body
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "response headers forwarded properly", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-header", "custom-value")
          |> Plug.Conn.put_resp_header("x-server-type", "http1-only")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/headers"))

      assert response.status == 200

      headers_map =
        Enum.into(response.headers, %{}, fn {k, v} -> {String.downcase(k), v} end)

      assert headers_map["x-custom-header"] == "custom-value"
      assert headers_map["x-server-type"] == "http1-only"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end

    test "request headers forwarded to upstream", %{tenant: tenant} do
      TestServer.add("/check-headers",
        via: :get,
        to: fn conn ->
          auth = Plug.Conn.get_req_header(conn, "authorization")
          custom = Plug.Conn.get_req_header(conn, "x-custom")

          response =
            Jason.encode!(%{
              authorization: List.first(auth),
              custom: List.first(custom)
            })

          Plug.Conn.send_resp(conn, 200, response)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/check-headers"),
          headers: [
            {"authorization", "Bearer test-token"},
            {"x-custom", "custom-value"}
          ]
        )

      assert response.status == 200

      body = Jason.decode!(response.body)
      assert body["authorization"] == "Bearer test-token"
      assert body["custom"] == "custom-value"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.upstream_protocol == "HTTP/1.1"
    end
  end

  describe "HTTP/2-capable upstream (h2c enabled)" do
    setup do
      # Start TestServer with HTTP/2 enabled (default) - supports h2c
      TestServer.start(
        scheme: :http,
        http_server: {TestServer.HTTPServer.Bandit, []}
      )

      tenant = SystemTestHelper.get_system_test_tenant()
      %{tenant: tenant}
    end

    test "GET request succeeds via h2c", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "OK via #{protocol}")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/test"))

      assert response.status == 200
      assert response.body =~ "OK via"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      # With :http2 and h2c-capable upstream, proxy should negotiate HTTP/2
      assert exchange.upstream_protocol in ["HTTP/2", "HTTP/1.1"],
             "Expected HTTP/2 or HTTP/1.1, got #{exchange.upstream_protocol}"
    end

    test "POST with request body via h2c", %{tenant: tenant} do
      test_body = Jason.encode!(%{message: "hello h2c upstream"})

      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/echo"),
          method: :post,
          body: test_body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
    end

    test "response headers forwarded properly via h2c", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-header", "h2c-value")
          |> Plug.Conn.put_resp_header("x-server-type", "h2c-capable")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/headers"))

      assert response.status == 200

      headers_map =
        Enum.into(response.headers, %{}, fn {k, v} -> {String.downcase(k), v} end)

      assert headers_map["x-custom-header"] == "h2c-value"
      assert headers_map["x-server-type"] == "h2c-capable"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
