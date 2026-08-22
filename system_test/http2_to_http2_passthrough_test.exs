# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP2ToHTTP2PassthroughTest do
  @moduledoc """
  System tests for pure HTTP/2 end-to-end path (h2c → h2c).

  Tests the proxy's ability to handle HTTP/2 on both inbound and outbound
  without unnecessary protocol conversion. This is the optimal path for
  HTTP/2 clients talking to HTTP/2 upstreams.

  Scenarios:
  1. h2c client → proxy → h2c upstream (no HTTPS, pure HTTP/2)
  2. All HTTP methods work correctly
  3. Headers, query params, bodies preserved
  4. No protocol conversion overhead
  5. Performance should be better than h2 → HTTP/1.1 → h2

  This test ensures we're not unnecessarily converting HTTP/2 to HTTP/1.1
  and back when both client and upstream speak HTTP/2.

  Run with: ./system_test/run_system_test.sh system_test/http2_to_http2_passthrough_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, ProtocolRequestHelper, SystemTestHelper}
  # Test timeout
  @test_timeout 30_000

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

    # Configure tenant for HTTP/2 on both inbound and outbound
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    Logger.info("Enabled HTTP/2 for both inbound and outbound")

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    end)

    :ok
  end

  setup do
    # Start TestServer with HTTP/2 enabled (h2c support)
    TestServer.start(
      scheme: :http,
      http_server: {TestServer.HTTPServer.Bandit, []}
    )

    tenant = SystemTestHelper.get_system_test_tenant()

    %{tenant: tenant}
  end

  describe "HTTP/2 end-to-end passthrough" do
    test "successfully proxies h2c client to h2c upstream", %{tenant: tenant} do
      TestServer.add("/h2-passthrough",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)
          Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
        end
      )

      test_id = "h2-passthrough-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/h2-passthrough"),
          test_id: test_id,
          timeout: @test_timeout
        )

      assert response.status == 200,
             "Expected successful HTTP/2 request, got #{response.status}"

      assert response.body =~ "HTTP/2",
             "Expected upstream to receive HTTP/2 request, got: #{response.body}"

      # Verify exchange shows HTTP/2 on both ends
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil

      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :client_protocol)
      ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :upstream_protocol)

      Logger.info("""
      ✓ HTTP/2 passthrough successful:
        Client protocol: #{exchange.client_protocol}
        Upstream protocol: #{exchange.upstream_protocol}
      """)
    end

    test "GET request works correctly", %{tenant: tenant} do
      TestServer.add("/get",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET OK")
        end
      )

      test_id = "h2-get-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/get"),
          test_id: test_id
        )

      assert response.status == 200
      assert response.body == "GET OK"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "GET"
      assert exchange.client_protocol == "HTTP/2"
      assert exchange.upstream_protocol == "HTTP/2"
    end

    test "POST request with body works correctly", %{tenant: tenant} do
      TestServer.add("/post",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_body = "HTTP/2 POST body content"
      test_id = "h2-post-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :post,
          url: TestServer.url("/post"),
          body: test_body,
          headers: [{"content-type", "text/plain"}],
          test_id: test_id
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "POST"
      assert exchange.request_body_size == byte_size(test_body)

      # Verify body integrity
      ProtocolAssertion.assert_body_integrity(test_body, response.body)
    end

    test "PUT request with JSON body works correctly", %{tenant: tenant} do
      TestServer.add("/put",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_body = Jason.encode!(%{message: "HTTP/2 PUT", data: [1, 2, 3]})
      test_id = "h2-put-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :put,
          url: TestServer.url("/put"),
          body: test_body,
          headers: [{"content-type", "application/json"}],
          test_id: test_id
        )

      assert response.status == 200

      # Verify JSON round-tripped correctly
      sent_json = Jason.decode!(test_body)
      received_json = Jason.decode!(response.body)
      assert sent_json == received_json

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PUT"
    end

    test "DELETE request works correctly", %{tenant: tenant} do
      TestServer.add("/delete",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      test_id = "h2-delete-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :delete,
          url: TestServer.url("/delete"),
          test_id: test_id
        )

      assert response.status == 204

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "DELETE"
    end

    test "PATCH request works correctly", %{tenant: tenant} do
      TestServer.add("/patch",
        via: :patch,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      test_body = Jason.encode!(%{op: "replace", value: "new"})
      test_id = "h2-patch-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :patch,
          url: TestServer.url("/patch"),
          body: test_body,
          headers: [{"content-type", "application/json"}],
          test_id: test_id
        )

      assert response.status == 200
      assert response.body == test_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.method == "PATCH"
    end
  end

  describe "Headers and query parameters" do
    test "preserves custom request headers", %{tenant: tenant} do
      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          custom1 = Plug.Conn.get_req_header(conn, "x-custom-1") |> List.first() || ""
          custom2 = Plug.Conn.get_req_header(conn, "x-custom-2") |> List.first() || ""
          Plug.Conn.send_resp(conn, 200, "#{custom1}:#{custom2}")
        end
      )

      test_id = "h2-headers-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/headers"),
          headers: [
            {"x-custom-1", "value1"},
            {"x-custom-2", "value2"}
          ],
          test_id: test_id
        )

      assert response.status == 200
      assert response.body == "value1:value2"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "forwards response headers to client", %{tenant: tenant} do
      TestServer.add("/response-headers",
        via: :get,
        to: fn conn ->
          conn
          |> Plug.Conn.put_resp_header("x-response-header", "response-value")
          |> Plug.Conn.send_resp(200, "OK")
        end
      )

      test_id = "h2-resp-headers-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/response-headers"),
          test_id: test_id
        )

      assert response.status == 200

      # Find response header (case-insensitive)
      header_value =
        Enum.find_value(response.headers, fn {k, v} ->
          if String.downcase(k) == "x-response-header", do: v
        end)

      assert header_value == "response-value",
             "Response header not forwarded correctly"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "preserves query parameters", %{tenant: tenant} do
      TestServer.add("/query",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, conn.query_string)
        end
      )

      test_id = "h2-query-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/query?foo=bar&baz=qux"),
          test_id: test_id
        )

      assert response.status == 200
      assert response.body =~ "foo=bar"
      assert response.body =~ "baz=qux"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  describe "Large payloads" do
    @tag timeout: 300_000
    test "handles large request body (1MB)", %{tenant: tenant} do
      large_body = String.duplicate("x", 1_024 * 1024)

      TestServer.add("/large-post",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          size = byte_size(body)
          Plug.Conn.send_resp(conn, 200, "Received #{size} bytes")
        end
      )

      test_id = "h2-large-req-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :post,
          url: TestServer.url("/large-post"),
          body: large_body,
          headers: [{"content-type", "application/octet-stream"}],
          test_id: test_id,
          timeout: @test_timeout
        )

      assert response.status == 200
      assert response.body == "Received 1048576 bytes"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.request_body_size == 1_024 * 1024
      assert exchange.client_protocol == "HTTP/2"
      assert exchange.upstream_protocol == "HTTP/2"
    end

    test "handles large response body (1MB)", %{tenant: tenant} do
      large_body = String.duplicate("y", 1_024 * 1024)

      TestServer.add("/large-get",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, large_body)
        end
      )

      test_id = "h2-large-resp-#{System.unique_integer([:positive])}"

      {:ok, response, ^test_id} =
        ProtocolRequestHelper.make_request(
          protocol: :h2c,
          method: :get,
          url: TestServer.url("/large-get"),
          test_id: test_id,
          timeout: @test_timeout
        )

      assert response.status == 200
      assert byte_size(response.body) == 1_024 * 1024

      # Verify body integrity
      ProtocolAssertion.assert_body_integrity(large_body, response.body)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange.response_body_size == 1_024 * 1024
    end
  end

  describe "Status codes" do
    test "handles various 2xx status codes", %{tenant: tenant} do
      for {status, body} <- [{200, "OK"}, {201, "Created"}, {202, "Accepted"}] do
        path = "/status-#{status}"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, status, body)
          end
        )

        test_id = "h2-status-#{status}-#{System.unique_integer([:positive])}"

        {:ok, response, ^test_id} =
          ProtocolRequestHelper.make_request(
            protocol: :h2c,
            method: :get,
            url: TestServer.url(path),
            test_id: test_id
          )

        assert response.status == status

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == status
      end
    end

    test "handles 4xx error codes", %{tenant: tenant} do
      for status <- [400, 404, 422] do
        path = "/error-#{status}"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, status, "Error #{status}")
          end
        )

        test_id = "h2-error-#{status}-#{System.unique_integer([:positive])}"

        {:ok, response, ^test_id} =
          ProtocolRequestHelper.make_request(
            protocol: :h2c,
            method: :get,
            url: TestServer.url(path),
            test_id: test_id
          )

        assert response.status == status

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange.status_code == status
      end
    end
  end

  describe "Performance" do
    @tag :performance
    test "HTTP/2 passthrough performs well", %{tenant: tenant} do
      # Add unique routes for each of the 10 requests
      for i <- 1..10 do
        TestServer.add("/perf-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Make multiple requests and measure average time
      times =
        for i <- 1..10 do
          test_id = "h2-perf-#{i}"
          start_time = System.monotonic_time(:millisecond)

          {:ok, response, ^test_id} =
            ProtocolRequestHelper.make_request(
              protocol: :h2c,
              method: :get,
              url: TestServer.url("/perf-#{i}"),
              test_id: test_id
            )

          duration = System.monotonic_time(:millisecond) - start_time

          assert response.status == 200
          duration
        end

      avg_time = Enum.sum(times) / length(times)
      max_time = Enum.max(times)

      Logger.info("""
      HTTP/2 passthrough performance:
        Average: #{Float.round(avg_time, 2)}ms
        Max: #{max_time}ms
      """)

      # Performance should be reasonable (allowing for CI environment variance)
      assert avg_time < 500, "Average request time too high: #{avg_time}ms"
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
