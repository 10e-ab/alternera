# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helper
Code.require_file("system_test/support/protocol_request_helper.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolCommonFeaturesTest do
  @moduledoc """
  Parameterized system tests for common HTTP features across protocols.

  These tests run the same test logic for both HTTP/1.1 and HTTP/2,
  ensuring feature parity across protocol implementations.

  Uses Elixir 1.18+ parameterized test feature to run the entire module
  multiple times with different protocol configurations.

  Run with: ./system_test/run_system_test.sh system_test/protocol_common_features_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case,
    async: false,
    # Run all tests twice: once for HTTP/1.1, once for HTTP/2 (h2c).
    # In basic identity mode (TEST_AUTH_MODE=basic) the h2c parameter is
    # dropped: h2c prior-knowledge has no credential path (per-parameter
    # requires_ip_auth tagging is impossible — see identity-inventory.md).
    parameterize:
      Enum.reject(
        [
          %{protocol: :http1, protocol_name: "HTTP/1.1"},
          %{protocol: :h2c, protocol_name: "HTTP/2 (h2c)"}
        ],
        fn config ->
          # Fully qualified: the `alias` below is not in scope yet inside
          # this `use` expression.
          # credo:disable-for-next-line Credo.Check.Design.AliasUsage
          config.protocol == :h2c and ReactiveProxy.SystemTest.TestIdentity.mode() == :basic
        end
      )

  require Logger

  alias Plug.Conn.Query
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.ProtocolRequestHelper
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.SystemTest.TestIdentity

  @moduletag :system_test
  @moduletag :parameterized

  setup_all context do
    # Log which protocol variant is running
    Logger.info("=== Running tests with #{context.protocol_name} ===")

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

    Authenticator.init_cache()

    # Configure tenant for the protocol
    tenant = SystemTestHelper.get_system_test_tenant()

    case context.protocol do
      :http1 ->
        {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)

      :h2c ->
        # Enable HTTP/2 inbound for h2c tests
        {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)

      _ ->
        :ok
    end

    Logger.info("Configured tenant #{tenant.id} for #{context.protocol_name}")

    on_exit(fn ->
      # Restore HTTP/1.1 only mode
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    end)

    :ok
  end

  setup context do
    # Start TestServer for each test
    TestServer.start(scheme: :http)

    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      tenant: tenant,
      protocol: context.protocol,
      protocol_name: context.protocol_name
    }
  end

  describe "HTTP methods" do
    test "handles GET requests", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/get-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          method: :get,
          url: TestServer.url("/get-test")
        )

      assert response.status == 200, "#{name}: Expected 200, got #{response.status}"
      assert response.body == "GET OK", "#{name}: Body mismatch"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "#{name}: Exchange should be recorded"
      assert exchange.method == "GET", "#{name}: Method should be GET"
    end

    test "handles POST requests with body", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      TestServer.add("/post-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = "test body content for #{name}"

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          method: :post,
          url: TestServer.url("/post-test"),
          body: body,
          headers: [{"content-type", "text/plain"}]
        )

      assert response.status == 200, "#{name}: Expected 200"
      assert response.body == body, "#{name}: Response body should echo request"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "#{name}: Exchange should be recorded"
      assert exchange.method == "POST", "#{name}: Method should be POST"
    end

    test "handles PUT requests", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/put-test",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = Jason.encode!(%{key: "value", protocol: name})

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          method: :put,
          url: TestServer.url("/put-test"),
          body: body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200
      assert response.body == body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "PUT"
    end

    test "handles DELETE requests", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/delete-test",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          method: :delete,
          url: TestServer.url("/delete-test")
        )

      assert response.status == 204, "#{name}: Expected 204"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "DELETE"
    end

    test "handles PATCH requests", %{tenant: tenant, protocol: protocol, protocol_name: _name} do
      TestServer.add("/patch-test",
        via: :patch,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      body = Jason.encode!(%{patch: "data"})

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          method: :patch,
          url: TestServer.url("/patch-test"),
          body: body,
          headers: [{"content-type", "application/json"}]
        )

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "PATCH"
    end
  end

  describe "Headers" do
    test "preserves custom headers", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/headers-test",
        via: :get,
        to: fn conn ->
          custom_value = Plug.Conn.get_req_header(conn, "x-custom-header") |> List.first()
          Plug.Conn.send_resp(conn, 200, custom_value || "missing")
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/headers-test"),
          headers: [{"x-custom-header", "test-value-#{name}"}]
        )

      assert response.status == 200
      assert response.body == "test-value-#{name}", "#{name}: Custom header not preserved"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "forwards multiple custom headers", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      TestServer.add("/multi-headers-test",
        via: :get,
        to: fn conn ->
          h1 = Plug.Conn.get_req_header(conn, "x-header-one") |> List.first() || ""
          h2 = Plug.Conn.get_req_header(conn, "x-header-two") |> List.first() || ""
          Plug.Conn.send_resp(conn, 200, "#{h1}:#{h2}")
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/multi-headers-test"),
          headers: [
            {"x-header-one", "first"},
            {"x-header-two", "second"}
          ]
        )

      assert response.status == 200
      assert response.body == "first:second", "#{name}: Multiple headers not preserved"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  describe "Query parameters" do
    test "preserves query parameters", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/query-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.query_string)
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/query-test?foo=bar&baz=qux")
        )

      assert response.status == 200
      assert response.body =~ "foo=bar", "#{name}: Query param foo missing"
      assert response.body =~ "baz=qux", "#{name}: Query param baz missing"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles URL-encoded query parameters", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      TestServer.add("/encoded-query-test",
        via: :get,
        to: fn conn ->
          params = Query.decode(conn.query_string)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(params))
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/encoded-query-test?message=hello%20world&special=%26%3D")
        )

      assert response.status == 200
      body = Jason.decode!(response.body)
      assert body["message"] == "hello world", "#{name}: URL encoding not handled"
      assert body["special"] == "&=", "#{name}: Special chars not decoded"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  describe "Response status codes" do
    test "handles 2xx success responses", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      for status <- [200, 201, 202, 204] do
        path = "/status-#{status}-test"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            body = if status == 204, do: "", else: "Status #{status}"
            Plug.Conn.send_resp(conn, status, body)
          end
        )

        {:ok, response, test_id} =
          ProtocolRequestHelper.make_request(
            protocol: protocol,
            url: TestServer.url(path)
          )

        assert response.status == status, "#{name}: Expected #{status}, got #{response.status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == status
      end
    end

    test "handles 4xx client error responses", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      for status <- [400, 401, 403, 404, 422] do
        path = "/error-#{status}-test"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, status, "Error #{status}")
          end
        )

        {:ok, response, test_id} =
          ProtocolRequestHelper.make_request(
            protocol: protocol,
            url: TestServer.url(path)
          )

        assert response.status == status, "#{name}: Expected #{status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == status
      end
    end

    test "handles 5xx server error responses", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      for status <- [500, 502, 503] do
        path = "/server-error-#{status}-test"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, status, "Server Error #{status}")
          end
        )

        {:ok, response, test_id} =
          ProtocolRequestHelper.make_request(
            protocol: protocol,
            url: TestServer.url(path)
          )

        assert response.status == status, "#{name}: Expected #{status}"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == status
      end
    end
  end

  describe "Recording verification" do
    test "records request URL correctly", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      TestServer.add("/recording-url-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {:ok, _response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/recording-url-test")
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.url =~ "/recording-url-test", "#{name}: URL not recorded correctly"
    end

    test "records request headers", %{tenant: tenant, protocol: protocol, protocol_name: name} do
      TestServer.add("/recording-headers-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {:ok, _response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/recording-headers-test"),
          headers: [{"x-recorded-header", "should-be-recorded"}]
        )

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      # Check that headers are recorded (as map or list)
      headers = exchange.request_headers

      header_found =
        case headers do
          %{} ->
            Map.get(headers, "x-recorded-header") != nil or
              Map.get(headers, "X-Recorded-Header") != nil

          list when is_list(list) ->
            Enum.any?(list, fn
              {k, _v} -> String.downcase(k) == "x-recorded-header"
              _ -> false
            end)

          _ ->
            false
        end

      assert header_found, "#{name}: Custom header not recorded"
    end

    test "records response body size", %{
      tenant: tenant,
      protocol: protocol,
      protocol_name: name
    } do
      response_body = String.duplicate("x", 1000)

      TestServer.add("/recording-size-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, response_body)
        end
      )

      {:ok, response, test_id} =
        ProtocolRequestHelper.make_request(
          protocol: protocol,
          url: TestServer.url("/recording-size-test")
        )

      assert response.status == 200
      assert byte_size(response.body) == 1000

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.response_body_size == 1000, "#{name}: Body size not recorded correctly"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
