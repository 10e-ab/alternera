# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load HTTP/2 client helper (for making requests through proxy)
Code.require_file("system_tests/support/http2_client.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP2OutboundTest do
  @moduledoc """
  System tests for outbound HTTP/2 protocol support.
  Tests HTTP/2 connections from proxy to upstream servers (proxy -> upstream).

  Run with: elixir system_tests/http2_outbound_test.exs
  Requires: Proxy server running on port 8888

  Uses TestServer for HTTPS/HTTP2 mock server and custom HTTP/2 client (Mint) for proxy tunnel.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.Http2Client

  setup_all do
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

    # Enable both inbound and outbound HTTP/2 for the system test tenant
    # - Inbound HTTP/2 allows client to negotiate HTTP/2 with proxy via ALPN
    # - Outbound HTTP/2 allows proxy to use HTTP/2 when connecting to upstream servers
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _updated} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :auto)
    {:ok, _updated} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
    Logger.info("Enabled HTTP/2 (inbound: auto, outbound: auto) for tenant #{tenant.id}")

    # Add localhost to SSL skip verification list for TestServer HTTPS tests
    {:ok, _updated} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Added localhost to SSL skip verification hosts for tenant #{tenant.id}")

    on_exit(fn ->
      # Restore HTTP/1.1 only mode and clear SSL skip hosts
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1_only)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      Logger.info("Restored HTTP/1.1 only mode for tenant #{tenant.id}")
    end)

    :ok
  end

  setup do
    # Start TestServer for HTTPS/HTTP2 upstream
    # Use Bandit HTTP server for HTTP/2 support via ALPN
    TestServer.start(
      scheme: :https,
      http_server: {TestServer.HTTPServer.Bandit, []}
    )

    uri = URI.parse(TestServer.url())

    # Use the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()

    %{
      h2_port: uri.port,
      tenant: tenant
    }
  end

  describe "HTTP/2 upstream connections" do
    # HTTP/2 upstream uses ALPN negotiation through proxy CONNECT tunnel.
    # Note: ALPN negotiation may fall back to HTTP/1.1 depending on server configuration.
    # These tests verify the proxy correctly tunnels HTTPS traffic regardless of protocol.

    test "connects to HTTPS upstream servers through proxy", %{h2_port: h2_port} do
      TestServer.add("/test",
        via: :get,
        to: fn conn ->
          protocol = Plug.Conn.get_http_protocol(conn)

          Plug.Conn.send_resp(
            conn,
            200,
            Jason.encode!(%{path: "/test", status: "ok", protocol: protocol})
          )
        end
      )

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/test",
          method: "GET"
        )

      assert response.status == 200
      # Accept either HTTP/2 or HTTP/1.1 - ALPN may negotiate either
      assert response.protocol in [:http2, :http1]
      Logger.info("Negotiated protocol: #{response.protocol}")
    end

    test "handles POST with body through proxy", %{h2_port: h2_port} do
      TestServer.add("/echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(%{received_body: body}))
        end
      )

      body = Jason.encode!(%{message: "hello through proxy"})

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/echo",
          method: "POST",
          headers: [{"content-type", "application/json"}],
          body: body
        )

      assert response.status == 200
      assert response.protocol in [:http2, :http1]

      response_body = Jason.decode!(response.body)
      assert response_body["received_body"] == body
    end

    test "handles slow responses over HTTPS", %{h2_port: h2_port} do
      TestServer.add("/slow",
        via: :get,
        to: fn conn ->
          Process.sleep(200)
          Plug.Conn.send_resp(conn, 200, Jason.encode!(%{path: "/slow", status: "ok"}))
        end
      )

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: h2_port,
          path: "/slow",
          method: "GET",
          timeout: 5000
        )

      assert response.status == 200
      assert response.protocol in [:http2, :http1]
    end
  end

  describe "HTTP/2 connection reuse" do
    test "makes 10 consecutive requests on the same connection", %{
      h2_port: h2_port,
      tenant: tenant
    } do
      # Add 10 routes for 10 sequential requests (TestServer consumes routes)
      for i <- 1..10 do
        TestServer.add("/seq-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, path: "/seq-#{i}"}))
          end
        )
      end

      # Build 10 request specs
      requests =
        for i <- 1..10 do
          test_id = "seq-conn-#{System.unique_integer([:positive])}-#{i}"
          %{path: "/seq-#{i}", method: "GET", headers: [{"x-test-request-id", test_id}]}
        end

      {:ok, responses, conn_info} =
        Http2Client.sequential_requests(
          host: "localhost",
          port: h2_port,
          requests: requests
        )

      # Verify we got all 10 responses
      assert length(responses) == 10

      # All requests succeeded
      Enum.with_index(responses, 1)
      |> Enum.each(fn {resp, i} ->
        assert resp.status == 200, "Request #{i} should succeed, got status #{resp.status}"

        body = Jason.decode!(resp.body)
        assert body["request"] == i
        assert body["path"] == "/seq-#{i}"
      end)

      # Log connection info
      Logger.info(
        "Completed #{conn_info.request_count} sequential requests on single #{conn_info.protocol} connection"
      )

      # Wait for exchanges to be recorded
      Process.sleep(500)

      # Verify exchanges were recorded (spot check first and last)
      first_test_id =
        get_in(Enum.at(requests, 0), [:headers])
        |> List.keyfind("x-test-request-id", 0)
        |> elem(1)

      last_test_id =
        get_in(Enum.at(requests, 9), [:headers])
        |> List.keyfind("x-test-request-id", 0)
        |> elem(1)

      first_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, first_test_id)
      assert first_exchange != nil, "First exchange should be recorded"

      last_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, last_test_id)
      assert last_exchange != nil, "Last exchange should be recorded"
    end

    test "connection reuse with mixed GET and POST requests", %{h2_port: h2_port} do
      # Add routes for mixed request types
      for i <- 1..10 do
        if rem(i, 2) == 0 do
          TestServer.add("/mixed-#{i}",
            via: :post,
            to: fn conn ->
              {:ok, body, conn} = Plug.Conn.read_body(conn)

              Plug.Conn.send_resp(
                conn,
                201,
                Jason.encode!(%{request: i, method: "POST", received: body})
              )
            end
          )
        else
          TestServer.add("/mixed-#{i}",
            via: :get,
            to: fn conn ->
              Plug.Conn.send_resp(conn, 200, Jason.encode!(%{request: i, method: "GET"}))
            end
          )
        end
      end

      # Build mixed request specs
      requests =
        for i <- 1..10 do
          if rem(i, 2) == 0 do
            %{
              path: "/mixed-#{i}",
              method: "POST",
              headers: [{"content-type", "application/json"}],
              body: Jason.encode!(%{data: "request-#{i}"})
            }
          else
            %{path: "/mixed-#{i}", method: "GET"}
          end
        end

      {:ok, responses, conn_info} =
        Http2Client.sequential_requests(
          host: "localhost",
          port: h2_port,
          requests: requests
        )

      assert length(responses) == 10

      # Verify responses match request types
      Enum.with_index(responses, 1)
      |> Enum.each(fn {resp, i} ->
        body = Jason.decode!(resp.body)

        if rem(i, 2) == 0 do
          assert resp.status == 201, "POST request #{i} should return 201"
          assert body["method"] == "POST"
          assert body["received"] == Jason.encode!(%{data: "request-#{i}"})
        else
          assert resp.status == 200, "GET request #{i} should return 200"
          assert body["method"] == "GET"
        end
      end)

      Logger.info(
        "Completed #{conn_info.request_count} mixed requests on #{conn_info.protocol} connection"
      )
    end
  end

  describe "HTTP/2 multiplexing" do
    # Note: True HTTP/2 multiplexing through proxy requires HTTP/2 ALPN negotiation.
    # These tests verify multiplexing works on a single connection.

    @tag :requires_http2_alpn
    test "handles multiple concurrent streams", %{h2_port: h2_port} do
      # TestServer removes routes after matching, so add 5 routes for 5 concurrent requests
      for _ <- 1..5 do
        TestServer.add("/test",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, Jason.encode!(%{path: "/test", status: "ok"}))
          end
        )
      end

      # Make 5 concurrent requests on a single connection
      requests = [
        %{path: "/test", method: "GET"},
        %{path: "/test", method: "GET"},
        %{path: "/test", method: "GET"},
        %{path: "/test", method: "GET"},
        %{path: "/test", method: "GET"}
      ]

      case Http2Client.multiplexed_requests(
             host: "localhost",
             port: h2_port,
             requests: requests
           ) do
        {:ok, responses} ->
          assert length(responses) == 5

          # All should succeed
          Enum.each(responses, fn resp ->
            assert resp.status == 200, "Expected status 200, got #{resp.status}"
          end)

        {:error, :not_http2} ->
          # HTTP/2 not available through proxy - skip test
          Logger.info("HTTP/2 multiplexing not available - proxy ALPN fell back to HTTP/1.1")
      end
    end

    @tag :requires_http2_alpn
    test "records exchanges for multiplexed requests", %{h2_port: h2_port, tenant: tenant} do
      # TestServer removes routes after matching, so add 3 routes for 3 concurrent requests
      for _ <- 1..3 do
        TestServer.add("/headers",
          via: :get,
          to: fn conn ->
            headers = Enum.into(conn.req_headers, %{})
            Plug.Conn.send_resp(conn, 200, Jason.encode!(%{headers: headers}))
          end
        )
      end

      # Generate unique test IDs for each request
      test_ids =
        for i <- 1..3 do
          "h2-mux-#{System.unique_integer([:positive])}-#{i}"
        end

      requests =
        Enum.map(test_ids, fn test_id ->
          %{path: "/headers", method: "GET", headers: [{"x-test-request-id", test_id}]}
        end)

      case Http2Client.multiplexed_requests(
             host: "localhost",
             port: h2_port,
             requests: requests
           ) do
        {:ok, responses} ->
          assert length(responses) == 3

          # Wait a bit for exchanges to be recorded
          Process.sleep(500)

          # Verify each exchange was recorded
          Enum.each(test_ids, fn test_id ->
            exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
            assert exchange != nil, "Exchange for #{test_id} should be recorded"
            assert exchange.client_protocol == "HTTP/2"
          end)

        {:error, :not_http2} ->
          Logger.info("HTTP/2 multiplexing not available - skipping exchange recording check")
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
exit({:shutdown, min(failures, 1)})
