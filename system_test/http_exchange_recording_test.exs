# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HttpExchangeRecordingTest do
  @moduledoc """
  System tests for HTTP exchange recording.

  Tests that all fields in the HttpExchange schema are correctly recorded
  when requests pass through the proxy.

  Run with: elixir system_test/http_exchange_recording_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    # Start the resource tracker
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    # Verify proxy is running
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    {:ok, _pid} = TestServer.start()

    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  describe "request field recording" do
    test "records HTTP method correctly", %{tenant: tenant} do
      methods = [:get, :post, :put, :patch, :delete]

      test_ids =
        for method <- methods do
          TestServer.add("/test-#{method}",
            via: method,
            to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
          )

          {_response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/test-#{method}"),
              method: method,
              body: if(method in [:post, :put, :patch], do: "body", else: "")
            )

          {method, test_id}
        end

      for {method, test_id} <- test_ids do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange not found for #{method}"
        assert exchange.method == String.upcase(to_string(method))
      end
    end

    test "records full URL with path and query params", %{tenant: tenant} do
      TestServer.add("/api/users",
        via: :get,
        to: fn conn ->
          assert conn.query_string == "page=2&limit=50&filter=active"
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/api/users?page=2&limit=50&filter=active")
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.url =~ "/api/users"
      assert exchange.query_params["page"] == "2"
      assert exchange.query_params["limit"] == "50"
      assert exchange.query_params["filter"] == "active"
    end

    test "records request headers", %{tenant: tenant} do
      TestServer.add("/headers-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      custom_headers = [
        {"X-Custom-Header", "custom-value"},
        {"X-Request-ID", "req-123"},
        {"Accept", "application/json"},
        {"User-Agent", "TestClient/1.0"}
      ]

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/headers-test"),
          headers: custom_headers
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.request_headers["x-custom-header"] == "custom-value"
      assert exchange.request_headers["x-request-id"] == "req-123"
      assert exchange.request_headers["accept"] == "application/json"
      assert exchange.request_headers["user-agent"] == "TestClient/1.0"
    end

    test "records query parameters as map", %{tenant: tenant} do
      TestServer.add("/params",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/params?foo=bar&count=42&empty="))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.query_params["foo"] == "bar"
      assert exchange.query_params["count"] == "42"
      assert exchange.query_params["empty"] == ""
    end

    test "records request body for POST", %{tenant: tenant} do
      request_body = Jason.encode!(%{name: "Test User", email: "test@example.com"})

      TestServer.add("/users",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert body == request_body
          Plug.Conn.send_resp(conn, 201, ~s({"id": 1}))
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/users"),
          method: :post,
          headers: [{"Content-Type", "application/json"}],
          body: request_body
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.request_text_body =~ "Test User"
      assert exchange.request_text_body =~ "test@example.com"
      assert exchange.request_content_type =~ "application/json"
      assert exchange.request_body_size > 0
      assert exchange.request_storage_type == :inline_text
    end

    # Asserts recorded client_ip == 127.0.0.3 (ip-mode source binding)
    @tag :requires_ip_auth
    test "records client IP", %{tenant: tenant} do
      TestServer.add("/ip-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/ip-test"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.client_ip == "127.0.0.3"
    end

    # Asserts auth_method == "ip" and the seeded ip-mode proxy user
    @tag :requires_ip_auth
    test "records auth method and proxy user", %{tenant: tenant, proxy_user: proxy_user} do
      TestServer.add("/auth-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/auth-test"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.auth_method == "ip"
      assert exchange.proxy_user_id == proxy_user.id
    end

    test "records requested_at timestamp", %{tenant: tenant} do
      before_request = DateTime.utc_now()

      TestServer.add("/timestamp-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/timestamp-test"))

      after_request = DateTime.utc_now()

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert DateTime.compare(exchange.requested_at, before_request) in [:gt, :eq]
      assert DateTime.compare(exchange.requested_at, after_request) in [:lt, :eq]
    end
  end

  describe "response field recording" do
    test "records status code", %{tenant: tenant} do
      status_codes = [200, 201, 204, 301, 400, 404, 500]

      test_ids =
        for status <- status_codes do
          TestServer.add("/status/#{status}",
            via: :get,
            to: fn conn ->
              Plug.Conn.send_resp(conn, status, if(status == 204, do: "", else: "Response"))
            end
          )

          {_response, test_id} =
            SystemTestHelper.make_proxy_request(to: TestServer.url("/status/#{status}"))

          {status, test_id}
        end

      for {status, test_id} <- test_ids do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange not found for status #{status}"
        assert exchange.status_code == status
      end
    end

    test "records response headers", %{tenant: tenant} do
      TestServer.add("/response-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-custom-response", "response-value")
          |> Plug.Conn.put_resp_header("x-server-id", "server-123")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/response-headers"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.response_headers["x-custom-response"] == "response-value"
      assert exchange.response_headers["x-server-id"] == "server-123"
    end

    test "records response body", %{tenant: tenant} do
      response_body = Jason.encode!(%{id: 1, name: "Test", status: "active"})

      TestServer.add("/response-body",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, response_body)
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/response-body"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.response_text_body =~ "Test"
      assert exchange.response_text_body =~ "active"
      assert exchange.response_content_type =~ "application/json"
      assert exchange.response_body_size > 0
      assert exchange.response_storage_type == :inline_text
    end

    test "records response time in milliseconds", %{tenant: tenant} do
      delay_ms = 100

      TestServer.add("/slow",
        via: :get,
        to: fn conn ->
          Process.sleep(delay_ms)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/slow"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.response_time_us >= delay_ms * 1000
      assert exchange.response_time_us < (delay_ms + 500) * 1000
    end

    test "records responded_at timestamp", %{tenant: tenant} do
      TestServer.add("/response-timestamp",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/response-timestamp"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.responded_at != nil
      assert DateTime.compare(exchange.responded_at, exchange.requested_at) in [:gt, :eq]
    end
  end

  describe "body storage strategies" do
    test "stores small text body inline", %{tenant: tenant} do
      small_body = String.duplicate("x", 1000)

      TestServer.add("/small-body",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, small_body)
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/small-body"),
          method: :post,
          headers: [{"Content-Type", "text/plain"}],
          body: small_body
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.request_storage_type == :inline_text
      assert exchange.request_text_body == small_body
      assert exchange.request_is_truncated == false

      assert exchange.response_storage_type == :inline_text
      assert exchange.response_text_body == small_body
      assert exchange.response_is_truncated == false
    end

    test "stores binary content correctly", %{tenant: tenant} do
      binary_data = :crypto.strong_rand_bytes(100)

      TestServer.add("/binary",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/octet-stream")
          |> Plug.Conn.send_resp(200, binary_data)
        end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/binary"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.response_content_type =~ "application/octet-stream"
      assert exchange.response_body_size == 100
    end
  end

  describe "tenant and association recording" do
    test "records correct tenant_id", %{tenant: tenant} do
      TestServer.add("/tenant-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/tenant-test"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.tenant_id == tenant.id
    end

    # Attributes tenants by source IP (127.0.0.3 vs 127.0.0.5)
    @tag :requires_ip_auth
    test "different tenants have isolated exchanges", %{tenant: tenant} do
      # Get the second system test tenant
      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Add 2 routes - one for each tenant's request (TestServer consumes routes after use)
      for _ <- 1..2 do
        TestServer.add("/tenant-isolation-test",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url = TestServer.url("/tenant-isolation-test")

      # Make request through tenant 1 (IP 127.0.0.3)
      {_response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: url,
          from_ip: {127, 0, 0, 3}
        )

      # Make request through tenant 2 (IP 127.0.0.5)
      {_response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: url,
          from_ip: {127, 0, 0, 5}
        )

      # Wait for both exchanges to be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id2)

      # Verify both exchanges were recorded
      assert exchange1 != nil, "Exchange for tenant 1 not found"
      assert exchange2 != nil, "Exchange for tenant 2 not found"

      # Verify correct tenant association
      assert exchange1.tenant_id == tenant.id
      assert exchange2.tenant_id == tenant2.id

      # Verify tenant 1 cannot see tenant 2's exchange and vice versa
      wrong_exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2, timeout: 500)
      wrong_exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant2.id, test_id1, timeout: 500)

      assert wrong_exchange1 == nil, "Tenant 1 should not see tenant 2's exchange"
      assert wrong_exchange2 == nil, "Tenant 2 should not see tenant 1's exchange"

      Logger.info("Tenant isolation verified: T1=#{exchange1.id}, T2=#{exchange2.id}")
    end
  end

  describe "protocol field recording" do
    test "records client protocol", %{tenant: tenant} do
      TestServer.add("/protocol-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/protocol-test"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.client_protocol in ["HTTP/1.1", "HTTP/2"]
    end
  end

  describe "metadata field recording" do
    test "pipelines_applied defaults to false when no pipelines match", %{tenant: tenant} do
      TestServer.add("/no-pipelines",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/no-pipelines"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.pipelines_applied == false
      assert exchange.applied_pipeline_ids == [] || exchange.applied_pipeline_ids == nil
    end

    test "test_executed defaults to false when no mock matches", %{tenant: tenant} do
      TestServer.add("/no-mock",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, test_id} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/no-mock"))

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)

      assert exchange.test_executed == false
      assert exchange.executed_test_id == nil
    end
  end
end

# Run the tests and exit with proper code
ExUnit.start(autorun: false)
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
