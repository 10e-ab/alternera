# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP1InboundTest do
  @moduledoc """
  System tests for inbound HTTP/1.1 protocol support.
  Tests HTTP/1.1 client connections to the proxy (client -> proxy).

  Run with: elixir system_tests/http1_inbound_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.IntegrationTestHelper
  alias ReactiveProxy.Proxy.Authenticator

  setup_all do
    # Start the resource tracker
    case IntegrationTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify services
    {proxy_running, _phoenix_running} = IntegrationTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    # Ensure HTTP/1.1 only mode for inbound
    tenant = IntegrationTestHelper.get_system_test_tenant()
    {:ok, _updated} = IntegrationTestHelper.update_tenant_inbound_protocol(tenant, :http1_only)
    Logger.info("Set inbound HTTP/1.1 only mode for tenant #{tenant.id}")

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = IntegrationTestHelper.get_system_test_tenant()

    %{tenant: tenant}
  end

  describe "HTTP/1.1 inbound connections" do
    test "records client_protocol as HTTP/1.1", %{tenant: tenant} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/test")
        )

      assert response.status == 200

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.client_protocol == "HTTP/1.1"
    end

    test "handles GET requests", %{tenant: tenant} do
      TestServer.add("/get-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/get-test"),
          method: :get
        )

      assert response.status == 200
      assert response.body == "GET OK"

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"
    end

    test "handles POST requests with body", %{tenant: tenant} do
      TestServer.add("/post-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = "test body content"

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/post-test"),
          method: :post,
          body: body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200
      assert response.body == body

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
    end

    test "handles PUT requests", %{tenant: tenant} do
      TestServer.add("/put-test",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = Jason.encode!(%{key: "value"})

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/put-test"),
          method: :put,
          body: body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"
    end

    test "handles DELETE requests", %{tenant: tenant} do
      TestServer.add("/delete-test",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/delete-test"),
          method: :delete
        )

      assert response.status == 204

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "DELETE"
    end

    test "preserves custom headers", %{tenant: tenant} do
      TestServer.add("/headers-test",
        via: :get,
        to: fn conn ->
          custom_header = Plug.Conn.get_req_header(conn, "x-custom-header")
          Plug.Conn.send_resp(conn, 200, Enum.join(custom_header, ","))
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/headers-test"),
          headers: [{"x-custom-header", "test-value"}]
        )

      assert response.status == 200
      assert response.body == "test-value"

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles query parameters", %{tenant: tenant} do
      TestServer.add("/query-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.query_string)
        end
      )

      {response, test_id} =
        IntegrationTestHelper.make_proxy_request(
          to: TestServer.url("/query-test?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"

      exchange = IntegrationTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
exit({:shutdown, min(failures, 1)})
