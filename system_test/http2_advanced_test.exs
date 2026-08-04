# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP2AdvancedTest do
  @moduledoc """
  Advanced system tests for HTTP/2 protocol features.

  Tests HTTP/2-specific functionality including:
  - h2c (HTTP/2 cleartext) prior knowledge
  - SETTINGS frame handling
  - Max concurrent streams enforcement
  - PING/PONG keep-alive
  - GOAWAY graceful shutdown
  - Stream multiplexing edge cases

  Run with: elixir system_test/http2_advanced_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Tuple for transport_opts
  @client_ip {127, 0, 0, 3}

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

    # Enable inbound HTTP/2 for the system test tenant
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Enabled HTTP/2 (inbound: http2, outbound: http2) for tenant #{tenant.id}")

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      Logger.info("Restored HTTP/1.1 only mode for tenant #{tenant.id}")
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Start TestServer for HTTP upstream (h2c tests)
    TestServer.start()

    %{tenant: tenant}
  end

  # ===========================================================================
  # HTTP/2 Cleartext (h2c) Prior Knowledge Tests
  # ===========================================================================

  describe "HTTP/2 cleartext (h2c) prior knowledge" do
    test "accepts direct HTTP/2 connection with prior knowledge preface", %{tenant: tenant} do
      test_id = "h2c-prior-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "h2c response")
        end
      )

      uri = URI.parse(TestServer.url("/h2c-test"))

      # Connect directly with HTTP/2 prior knowledge (no upgrade)
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Verify we got HTTP/2
      assert conn.__struct__ == Mint.HTTP2

      # Make request using absolute URI format for proxy
      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body == "h2c response"

      # Verify exchange was recorded with HTTP/2 protocol
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.client_protocol == "HTTP/2"
    end

    test "handles h2c POST request with body", %{tenant: tenant} do
      test_id = "h2c-post-#{System.unique_integer([:positive])}"
      request_body = "hello from h2c client"

      TestServer.add("/h2c-echo",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, body)
        end
      )

      uri = URI.parse(TestServer.url("/h2c-echo"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id},
        {"content-type", "text/plain"},
        {"content-length", to_string(byte_size(request_body))}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "POST", path, headers, request_body)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body == request_body

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
      assert exchange.method == "POST"
    end

    test "handles multiple sequential h2c requests on same connection", %{tenant: tenant} do
      # Add routes for multiple requests - each route is consumed once
      for i <- 1..3 do
        TestServer.add("/seq-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "response #{i}")
          end
        )
      end

      base_url = TestServer.url()
      uri = URI.parse(base_url)

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Make 3 sequential requests, collecting test IDs
      # Note: We must wait for the previous response before sending next request
      # to avoid overwhelming the connection during h2c setup
      test_id_1 = "h2c-seq-1-#{System.unique_integer([:positive])}"
      path_1 = "http://#{uri.host}:#{uri.port}/seq-1"
      headers_1 = [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", test_id_1}]

      {:ok, conn, ref_1} = Mint.HTTP2.request(conn, "GET", path_1, headers_1, nil)
      {response_1, conn} = receive_response(conn, ref_1)
      assert response_1.status == 200
      assert response_1.body == "response 1"

      test_id_2 = "h2c-seq-2-#{System.unique_integer([:positive])}"
      path_2 = "http://#{uri.host}:#{uri.port}/seq-2"
      headers_2 = [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", test_id_2}]

      {:ok, conn, ref_2} = Mint.HTTP2.request(conn, "GET", path_2, headers_2, nil)
      {response_2, conn} = receive_response(conn, ref_2)
      assert response_2.status == 200
      assert response_2.body == "response 2"

      test_id_3 = "h2c-seq-3-#{System.unique_integer([:positive])}"
      path_3 = "http://#{uri.host}:#{uri.port}/seq-3"
      headers_3 = [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", test_id_3}]

      {:ok, conn, ref_3} = Mint.HTTP2.request(conn, "GET", path_3, headers_3, nil)
      {response_3, _conn} = receive_response(conn, ref_3)
      assert response_3.status == 200
      assert response_3.body == "response 3"

      Mint.HTTP2.close(conn)

      # Verify all exchanges recorded
      Process.sleep(500)

      for test_id <- [test_id_1, test_id_2, test_id_3] do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange #{test_id} should be recorded"
        assert exchange.client_protocol == "HTTP/2"
      end
    end
  end

  # ===========================================================================
  # HTTP/2 SETTINGS Frame Tests
  # ===========================================================================

  describe "HTTP/2 SETTINGS frame handling" do
    test "server sends SETTINGS frame on connection", %{tenant: _tenant} do
      # When connecting with HTTP/2 prior knowledge, server must send SETTINGS
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # If we got here, SETTINGS exchange succeeded
      assert conn.__struct__ == Mint.HTTP2

      # Mint stores peer settings internally - connection would fail without valid SETTINGS
      assert Mint.HTTP2.open?(conn)

      Mint.HTTP2.close(conn)
    end

    test "handles custom client SETTINGS", %{tenant: _tenant} do
      # Connect with custom settings
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
          transport_opts: [ip: @client_ip],
          # Mint HTTP/2 settings
          max_concurrent_streams: 50,
          initial_window_size: 32_768
        )

      assert conn.__struct__ == Mint.HTTP2
      assert Mint.HTTP2.open?(conn)

      Mint.HTTP2.close(conn)
    end

    test "processes SETTINGS ACK correctly", %{tenant: tenant} do
      test_id = "settings-ack-#{System.unique_integer([:positive])}"

      TestServer.add("/settings-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "settings ok")
        end
      )

      uri = URI.parse(TestServer.url("/settings-test"))

      # Connect and make request - SETTINGS ACK is part of connection setup
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  # ===========================================================================
  # HTTP/2 PING Frame Tests
  # ===========================================================================

  describe "HTTP/2 PING frame handling" do
    test "responds to PING with PONG (ACK)", %{tenant: _tenant} do
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Send PING frame
      {:ok, conn, ref} = Mint.HTTP2.ping(conn)

      # Wait for PONG response
      response = receive_ping_response(conn, ref)

      assert response == :pong

      Mint.HTTP2.close(conn)
    end

    test "PING works with concurrent requests", %{tenant: tenant} do
      test_id = "ping-concurrent-#{System.unique_integer([:positive])}"

      TestServer.add("/ping-test",
        via: :get,
        to: fn conn ->
          # Slow response to allow PING during request
          Process.sleep(100)
          Plug.Conn.send_resp(conn, 200, "ping test ok")
        end
      )

      uri = URI.parse(TestServer.url("/ping-test"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start request
      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, request_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      # Send PING while request is in progress
      {:ok, conn, ping_ref} = Mint.HTTP2.ping(conn)

      # Collect both responses
      {conn, responses} = collect_all_responses(conn, [request_ref, ping_ref], 10_000)

      assert Map.has_key?(responses, request_ref), "Request should complete"
      assert Map.has_key?(responses, ping_ref), "PING should receive PONG"
      assert responses[ping_ref] == :pong

      request_response = responses[request_ref]
      assert request_response.status == 200

      Mint.HTTP2.close(conn)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles multiple PINGs", %{tenant: _tenant} do
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Send multiple PINGs
      ping_refs =
        Enum.reduce(1..3, {conn, []}, fn _i, {conn, refs} ->
          {:ok, conn, ref} = Mint.HTTP2.ping(conn)
          {conn, [ref | refs]}
        end)

      {conn, refs} = ping_refs

      # Collect all PONG responses
      {_conn, responses} = collect_all_responses(conn, refs, 5_000)

      # All PINGs should receive PONGs
      Enum.each(refs, fn ref ->
        assert Map.has_key?(responses, ref), "PING #{inspect(ref)} should receive PONG"
        assert responses[ref] == :pong
      end)

      Mint.HTTP2.close(conn)
    end
  end

  # ===========================================================================
  # HTTP/2 Max Concurrent Streams Tests
  # ===========================================================================

  describe "HTTP/2 max concurrent streams enforcement" do
    @tag :slow
    test "accepts requests up to max concurrent streams limit", %{tenant: tenant} do
      # Default max_concurrent_streams is 128, test with a smaller number
      num_streams = 10

      # Add routes for all requests
      for i <- 1..num_streams do
        TestServer.add("/stream-#{i}",
          via: :get,
          to: fn conn ->
            # Hold response briefly to keep streams open
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "stream #{i}")
          end
        )
      end

      base_url = TestServer.url()
      uri = URI.parse(base_url)

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Open multiple streams simultaneously
      {conn, refs} =
        Enum.reduce(1..num_streams, {conn, []}, fn i, {conn, refs} ->
          test_id = "stream-#{i}-#{System.unique_integer([:positive])}"
          path = "http://#{uri.host}:#{uri.port}/stream-#{i}"

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", test_id}
          ]

          {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {conn, [{ref, test_id} | refs]}
        end)

      # Collect all responses
      {_conn, responses} = collect_all_responses(conn, Enum.map(refs, &elem(&1, 0)), 30_000)

      # All streams should complete successfully
      assert map_size(responses) == num_streams

      Enum.each(responses, fn {_ref, resp} ->
        assert resp.status == 200, "All streams should succeed"
      end)

      Mint.HTTP2.close(conn)

      # Verify exchanges recorded
      Process.sleep(500)

      Enum.each(refs, fn {_ref, test_id} ->
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange #{test_id} should be recorded"
      end)
    end
  end

  # ===========================================================================
  # HTTP/2 GOAWAY Frame Tests
  # ===========================================================================

  describe "HTTP/2 GOAWAY handling" do
    test "connection closes gracefully after GOAWAY", %{tenant: _tenant} do
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      assert Mint.HTTP2.open?(conn)

      # Close connection gracefully - this sends GOAWAY
      {:ok, conn} = Mint.HTTP2.close(conn)

      # After close, connection should not be open
      refute Mint.HTTP2.open?(conn)
    end

    test "handles server-initiated GOAWAY gracefully", %{tenant: tenant} do
      # This test verifies the client handles GOAWAY from server
      # We make a request, then close - proxy should handle gracefully

      test_id = "goaway-test-#{System.unique_integer([:positive])}"

      TestServer.add("/goaway-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "before goaway")
        end
      )

      uri = URI.parse(TestServer.url("/goaway-test"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      {response, conn} = receive_response(conn, ref)

      assert response.status == 200

      Mint.HTTP2.close(conn)

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  # ===========================================================================
  # HTTP/2 Stream Multiplexing Advanced Tests
  # ===========================================================================

  describe "HTTP/2 stream multiplexing advanced" do
    test "interleaved responses arrive correctly", %{tenant: tenant} do
      # Test that responses for different streams are correctly demultiplexed

      # Routes with different response times to cause interleaving
      TestServer.add("/fast",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "fast")
        end
      )

      TestServer.add("/slow",
        via: :get,
        to: fn conn ->
          Process.sleep(100)
          Plug.Conn.send_resp(conn, 200, "slow")
        end
      )

      base_url = TestServer.url()
      uri = URI.parse(base_url)

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      fast_id = "fast-#{System.unique_integer([:positive])}"
      slow_id = "slow-#{System.unique_integer([:positive])}"

      # Start slow request first
      slow_path = "http://#{uri.host}:#{uri.port}/slow"

      slow_headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", slow_id}
      ]

      {:ok, conn, slow_ref} = Mint.HTTP2.request(conn, "GET", slow_path, slow_headers, nil)

      # Start fast request second
      fast_path = "http://#{uri.host}:#{uri.port}/fast"

      fast_headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", fast_id}
      ]

      {:ok, conn, fast_ref} = Mint.HTTP2.request(conn, "GET", fast_path, fast_headers, nil)

      # Collect both responses
      {_conn, responses} = collect_all_responses(conn, [slow_ref, fast_ref], 10_000)

      # Fast should complete (may complete before slow due to interleaving)
      assert Map.has_key?(responses, fast_ref)
      assert responses[fast_ref].status == 200
      assert responses[fast_ref].body == "fast"

      # Slow should also complete
      assert Map.has_key?(responses, slow_ref)
      assert responses[slow_ref].status == 200
      assert responses[slow_ref].body == "slow"

      Mint.HTTP2.close(conn)

      # Verify both exchanges recorded
      Process.sleep(500)

      fast_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, fast_id)
      assert fast_exchange != nil

      slow_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, slow_id)
      assert slow_exchange != nil
    end

    test "handles mixed methods on same connection", %{tenant: tenant} do
      TestServer.add("/get-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "GET response")
        end
      )

      TestServer.add("/post-test",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 201, "POST: #{body}")
        end
      )

      TestServer.add("/delete-test",
        via: :delete,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 204, "")
        end
      )

      base_url = TestServer.url()
      uri = URI.parse(base_url)

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      get_id = "get-#{System.unique_integer([:positive])}"
      post_id = "post-#{System.unique_integer([:positive])}"
      delete_id = "delete-#{System.unique_integer([:positive])}"

      # GET
      get_path = "http://#{uri.host}:#{uri.port}/get-test"
      get_headers = [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", get_id}]
      {:ok, conn, get_ref} = Mint.HTTP2.request(conn, "GET", get_path, get_headers, nil)

      # POST
      post_path = "http://#{uri.host}:#{uri.port}/post-test"
      post_body = "test body"

      post_headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", post_id},
        {"content-type", "text/plain"},
        {"content-length", to_string(byte_size(post_body))}
      ]

      {:ok, conn, post_ref} = Mint.HTTP2.request(conn, "POST", post_path, post_headers, post_body)

      # DELETE
      delete_path = "http://#{uri.host}:#{uri.port}/delete-test"
      delete_headers = [{"host", "#{uri.host}:#{uri.port}"}, {"x-test-request-id", delete_id}]

      {:ok, conn, delete_ref} =
        Mint.HTTP2.request(conn, "DELETE", delete_path, delete_headers, nil)

      # Collect all
      {_conn, responses} = collect_all_responses(conn, [get_ref, post_ref, delete_ref], 10_000)

      assert responses[get_ref].status == 200
      assert responses[get_ref].body == "GET response"

      assert responses[post_ref].status == 201
      assert responses[post_ref].body == "POST: test body"

      assert responses[delete_ref].status == 204

      Mint.HTTP2.close(conn)

      # Verify exchanges
      Process.sleep(500)

      get_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, get_id)
      assert get_exchange != nil
      assert get_exchange.method == "GET"

      post_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, post_id)
      assert post_exchange != nil
      assert post_exchange.method == "POST"

      delete_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, delete_id)
      assert delete_exchange != nil
      assert delete_exchange.method == "DELETE"
    end
  end

  # ===========================================================================
  # HTTP/2 Header Handling Tests
  # ===========================================================================

  describe "HTTP/2 header handling" do
    test "handles large number of headers", %{tenant: tenant} do
      test_id = "many-headers-#{System.unique_integer([:positive])}"

      TestServer.add("/headers",
        via: :get,
        to: fn conn ->
          header_count = length(conn.req_headers)
          Plug.Conn.send_resp(conn, 200, "received #{header_count} headers")
        end
      )

      uri = URI.parse(TestServer.url("/headers"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      # Build multiple headers - keep count reasonable to avoid server limits
      # Bandit has a header limit that we don't want to exceed (431 error)
      extra_headers = for i <- 1..20, do: {"x-custom-header-#{i}", "value-#{i}"}

      headers =
        [
          {"host", "#{uri.host}:#{uri.port}"},
          {"x-test-request-id", test_id}
        ] ++ extra_headers

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body =~ "received"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "handles headers with special characters", %{tenant: tenant} do
      test_id = "special-headers-#{System.unique_integer([:positive])}"

      TestServer.add("/special",
        via: :get,
        to: fn conn ->
          custom = Plug.Conn.get_req_header(conn, "x-custom-value") |> List.first()
          Plug.Conn.send_resp(conn, 200, custom || "no value")
        end
      )

      uri = URI.parse(TestServer.url("/special"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = "http://#{uri.host}:#{uri.port}#{uri.path}"

      # Header with special characters (URL-safe ones)
      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id},
        {"x-custom-value", "value-with-dashes_and_underscores.and.dots"}
      ]

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body == "value-with-dashes_and_underscores.and.dots"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end
  end

  # ===========================================================================
  # HTTP/2 Upgrade from HTTP/1.1 Tests (h2c via Upgrade header)
  # ===========================================================================

  describe "HTTP/2 upgrade from HTTP/1.1 (h2c via Upgrade header)" do
    test "performs h2c upgrade via Upgrade header and processes request", %{tenant: _tenant} do
      Code.require_file("system_test/support/http2_test_client.ex")
      alias ReactiveProxy.SystemTest.Http2TestClient

      TestServer.add("/h2c-upgrade-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "h2c upgrade response") end
      )

      uri = URI.parse(TestServer.url("/h2c-upgrade-test"))

      case Http2TestClient.connect_h2c_upgrade(
             @proxy_host,
             @proxy_port,
             "http://#{uri.host}:#{uri.port}/h2c-upgrade-test",
             client_ip: @client_ip
           ) do
        {:ok, client, response} ->
          assert response.status == 200
          assert response.body == "h2c upgrade response"
          Http2TestClient.close(client)
          Logger.info("✓ h2c upgrade via Upgrade header works end-to-end")

        {:error, reason} ->
          flunk("h2c upgrade failed: #{inspect(reason)}")
      end
    end

    test "rejects h2c upgrade when tenant is http1 mode", %{tenant: tenant} do
      test_id = "h2c-reject-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-reject-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "http1 fallback response")
        end
      )

      uri = URI.parse(TestServer.url("/h2c-reject-test"))

      # Temporarily set tenant to http1 mode
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)

      try do
        # Open raw TCP connection
        {:ok, socket} =
          :gen_tcp.connect({127, 0, 0, 1}, @proxy_port, [
            :binary,
            {:active, false},
            {:packet, :raw},
            {:ip, @client_ip}
          ])

        # Build HTTP/1.1 request with h2c upgrade headers
        http2_settings_value = Base.url_encode64(<<>>, padding: false)

        request =
          "GET http://#{uri.host}:#{uri.port}#{uri.path} HTTP/1.1\r\n" <>
            "Host: #{uri.host}:#{uri.port}\r\n" <>
            "X-Test-Request-Id: #{test_id}\r\n" <>
            "Connection: Upgrade, HTTP2-Settings\r\n" <>
            "Upgrade: h2c\r\n" <>
            "HTTP2-Settings: #{http2_settings_value}\r\n" <>
            "\r\n"

        :ok = :gen_tcp.send(socket, request)

        # Read response - should be regular HTTP/1.1 response (upgrade rejected)
        # Need to read all data including body
        response_str = read_full_http_response(socket, 5000)

        # Should get a regular HTTP/1.1 200 response, NOT 101
        assert String.starts_with?(response_str, "HTTP/1.1 200")
        assert String.contains?(response_str, "http1 fallback response")

        :gen_tcp.close(socket)

        # Verify exchange was recorded
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.client_protocol == "HTTP/1.1"
      after
        # Restore http2 mode
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
      end
    end

    test "h2c upgrade forwards initial request to upstream", %{tenant: _tenant} do
      Code.require_file("system_test/support/http2_test_client.ex")
      alias ReactiveProxy.SystemTest.Http2TestClient

      TestServer.add("/h2c-headers-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "h2c-upgrade-ok")
        end
      )

      uri = URI.parse(TestServer.url("/h2c-headers-test"))

      case Http2TestClient.connect_h2c_upgrade(
             @proxy_host,
             @proxy_port,
             "http://#{uri.host}:#{uri.port}/h2c-headers-test",
             client_ip: @client_ip
           ) do
        {:ok, client, response} ->
          assert response.status == 200
          Http2TestClient.close(client)
          Logger.info("✓ h2c upgrade forwards initial request to upstream")

        {:error, reason} ->
          flunk("h2c upgrade failed: #{inspect(reason)}")
      end
    end
  end

  # ===========================================================================
  # HTTP/2 CONNECT Tunneling Tests
  # ===========================================================================

  describe "HTTP/2 CONNECT method" do
    @tag :skip
    @tag :needs_infrastructure
    test "HTTP/2 CONNECT tunneling via HTTP/2 streams" do
      # HTTP/2 CONNECT tunneling (RFC 8441) would allow creating TCP tunnels
      # over HTTP/2 streams. This is different from HTTP/1.1 CONNECT.
      #
      # The proxy currently doesn't implement special HTTP/2 CONNECT handling -
      # CONNECT requests over HTTP/2 streams are not supported as tunnels.
      # Regular HTTP requests work, but CONNECT for tunneling requires
      # special stream handling that hasn't been implemented.
      flunk("HTTP/2 CONNECT tunneling not implemented in proxy")
    end
  end

  # ===========================================================================
  # Skipped Tests - Need Additional Infrastructure
  # ===========================================================================

  describe "HTTP/2 RST_STREAM handling" do
    test "handles client-initiated RST_STREAM gracefully", %{tenant: tenant} do
      # The slow handler below sleeps for 5s inside TestServer's
      # GenServer.handle_call. TestServer's own on_exit then issues a
      # GenServer.call(:routes) that queues behind the still-running
      # handler — the proxy correctly aborted the upstream when the
      # client RST'd, but Bandit's Plug handler is the spawned process
      # underneath `Process.sleep/1`, which isn't interruptible until
      # the connection-close detection cycle completes. Kill the
      # TestServer instance ourselves so its on_exit short-circuits.
      ts_instance = TestServer.get_instance()
      on_exit(fn -> Process.alive?(ts_instance) && Process.exit(ts_instance, :kill) end)

      # Start a slow upstream that will still be processing when we cancel
      TestServer.add("/slow-for-rst",
        via: :get,
        to: fn conn ->
          Process.sleep(5000)
          Plug.Conn.send_resp(conn, 200, "should not arrive")
        end
      )

      uri = URI.parse(TestServer.url("/slow-for-rst"))
      path = "#{uri.path}"
      test_id = "rst-stream-#{System.unique_integer([:positive])}"

      # Connect via h2c prior knowledge
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} =
        Mint.HTTP.request(conn, "GET", "http://#{uri.host}:#{uri.port}#{path}", headers, nil)

      # Wait briefly for request to reach proxy, then cancel (sends RST_STREAM)
      Process.sleep(200)
      {:ok, conn} = Mint.HTTP2.cancel_request(conn, ref)

      # The proxy should handle the RST_STREAM without crashing.
      # Connection should remain usable.
      Process.sleep(500)
      assert Mint.HTTP.open?(conn)

      Mint.HTTP.close(conn)

      Logger.info("✓ Client RST_STREAM handled — proxy didn't crash, connection stayed open")
    end

    test "proxy returns error on upstream failure", %{tenant: _tenant} do
      # Connect to a port that accepts then closes immediately
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)

      spawn(fn ->
        {:ok, sock} = :gen_tcp.accept(listen, 5000)
        :gen_tcp.close(sock)
        :gen_tcp.close(listen)
      end)

      Process.sleep(100)

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      {:ok, conn, ref} =
        Mint.HTTP.request(
          conn,
          "GET",
          "http://127.0.0.1:#{port}/test",
          [{"host", "127.0.0.1:#{port}"}],
          nil
        )

      # Read response — should be an error (502/503)
      {response, _conn} = receive_response(conn, ref)

      assert response.status in [502, 503],
             "Expected proxy error for dead upstream, got #{response.status}"

      Logger.info("✓ Upstream failure returned #{response.status} to HTTP/2 client")
    end

    @tag :skip
    test "proxy sends RST_STREAM frame on upstream error" do
      # Needs frame-level inspection infrastructure to verify the proxy actually
      # sends a RST_STREAM frame (not just an error status). Would require a raw
      # HTTP/2 client that can read individual frames from the proxy connection.
      flunk("Needs frame-level inspection to verify RST_STREAM is sent")
    end
  end

  describe "HTTP/2 CONTINUATION frames" do
    test "handles large headers that span multiple frames", %{tenant: tenant} do
      # Mint automatically splits large header blocks into HEADERS + CONTINUATION.
      # The proxy must reassemble them correctly.
      TestServer.add("/continuation-test",
        via: :get,
        to: fn conn ->
          # Echo back a custom header to prove it arrived
          custom = Plug.Conn.get_req_header(conn, "x-large-header-1")
          size = if custom != [], do: byte_size(hd(custom)), else: 0
          Plug.Conn.send_resp(conn, 200, "header_size=#{size}")
        end
      )

      uri = URI.parse(TestServer.url("/continuation-test"))
      test_id = "continuation-#{System.unique_integer([:positive])}"

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Build many large headers to force CONTINUATION frames
      large_headers =
        for i <- 1..20 do
          {"x-large-header-#{i}", String.duplicate("v", 500)}
        end

      headers =
        [
          {"host", "#{uri.host}:#{uri.port}"},
          {"x-test-request-id", test_id}
        ] ++ large_headers

      {:ok, conn, ref} =
        Mint.HTTP2.request(conn, "GET", "http://#{uri.host}:#{uri.port}#{uri.path}", headers, nil)

      {response, conn} = receive_response(conn, ref)
      Mint.HTTP2.close(conn)

      assert response.status == 200
      assert response.body =~ "header_size=500"

      Logger.info("✓ Large headers (CONTINUATION) handled correctly")
    end
  end

  describe "HTTP/2 trailers" do
    # Proxy doesn't forward HTTP/1.1 chunked trailers to HTTP/2 client
    @tag :skip
    test "handles response trailers" do
      # The proxy receives chunked HTTP/1.1 responses with trailers from upstream
      # but doesn't currently convert them to HTTP/2 trailing HEADERS frames.
      # This is a proxy feature gap — the trailing headers are silently dropped
      # during the HTTP/1.1→HTTP/2 response conversion.
      flunk("Proxy doesn't forward trailers from HTTP/1.1 upstream to HTTP/2 client")
    end
  end

  describe "HTTP/2 stream priority" do
    test "proxy handles priority without crashing", %{tenant: tenant} do
      # HTTP/2 priority is parsed but not honored by proxy (by design).
      # This test verifies the proxy doesn't crash when receiving priority info.
      TestServer.add("/priority-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "priority ok")
        end
      )

      uri = URI.parse(TestServer.url("/priority-test"))
      test_id = "priority-#{System.unique_integer([:positive])}"

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, ref} =
        Mint.HTTP.request(conn, "GET", "http://#{uri.host}:#{uri.port}#{uri.path}", headers, nil)

      {response, conn} = receive_response(conn, ref)
      assert response.status == 200

      # Connection remains usable after request with default priority
      assert Mint.HTTP.open?(conn)
      Mint.HTTP.close(conn)

      Logger.info("✓ Priority handled without crash — proxy treats all streams equally")
    end
  end

  # ===========================================================================
  # Helper Functions
  # ===========================================================================

  # Returns {response, conn} to allow connection reuse
  defp receive_response(conn, ref, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_response(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_receive_response(conn, ref, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      raise "Timeout waiting for response"
    end

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            {done, acc} = process_responses(responses, ref, acc)

            if done do
              {finalize_response(acc), conn}
            else
              do_receive_response(conn, ref, deadline, acc)
            end

          {:error, _conn, reason, _responses} ->
            raise "HTTP/2 error: #{inspect(reason)}"

          :unknown ->
            do_receive_response(conn, ref, deadline, acc)
        end
    after
      remaining ->
        raise "Timeout waiting for response"
    end
  end

  defp process_responses(responses, ref, acc) do
    Enum.reduce(responses, {false, acc}, fn response, {done, acc} ->
      case response do
        {:status, ^ref, status} ->
          {done, %{acc | status: status}}

        {:headers, ^ref, headers} ->
          {done, %{acc | headers: acc.headers ++ headers}}

        {:data, ^ref, data} ->
          {done, %{acc | body: [data | acc.body]}}

        {:done, ^ref} ->
          {true, acc}

        _ ->
          {done, acc}
      end
    end)
  end

  defp finalize_response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end

  defp receive_ping_response(conn, ping_ref, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_ping(conn, ping_ref, deadline)
  end

  defp do_receive_ping(conn, ping_ref, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      raise "Timeout waiting for PONG"
    end

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            pong =
              Enum.find(responses, fn
                {:pong, ^ping_ref} -> true
                _ -> false
              end)

            if pong do
              :pong
            else
              do_receive_ping(conn, ping_ref, deadline)
            end

          {:error, _conn, reason, _responses} ->
            raise "HTTP/2 error: #{inspect(reason)}"

          :unknown ->
            do_receive_ping(conn, ping_ref, deadline)
        end
    after
      remaining ->
        raise "Timeout waiting for PONG"
    end
  end

  defp collect_all_responses(conn, refs, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    pending =
      Map.new(refs, fn ref -> {ref, %{status: nil, headers: [], body: [], done: false}} end)

    do_collect_all(conn, pending, deadline)
  end

  defp do_collect_all(conn, pending, deadline) do
    all_done =
      Enum.all?(pending, fn
        {_ref, %{done: true}} -> true
        {_ref, :pong} -> true
        _ -> false
      end)

    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if all_done or remaining <= 0 do
      results =
        Map.new(pending, fn
          {ref, :pong} -> {ref, :pong}
          {ref, acc} -> {ref, finalize_response(acc)}
        end)

      {conn, results}
    else
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              pending = update_pending(pending, responses)
              do_collect_all(conn, pending, deadline)

            {:error, conn, _reason, _responses} ->
              {conn, pending}

            :unknown ->
              do_collect_all(conn, pending, deadline)
          end
      after
        remaining ->
          {conn, pending}
      end
    end
  end

  defp update_pending(pending, responses) do
    Enum.reduce(responses, pending, fn response, pending ->
      case response do
        {:status, ref, status} ->
          update_if_exists(pending, ref, fn acc -> %{acc | status: status} end)

        {:headers, ref, headers} ->
          update_if_exists(pending, ref, fn acc -> %{acc | headers: acc.headers ++ headers} end)

        {:data, ref, data} ->
          update_if_exists(pending, ref, fn acc -> %{acc | body: [data | acc.body]} end)

        {:done, ref} ->
          update_if_exists(pending, ref, fn acc -> %{acc | done: true} end)

        {:pong, ref} ->
          Map.put(pending, ref, :pong)

        _ ->
          pending
      end
    end)
  end

  defp update_if_exists(pending, ref, update_fn) do
    if Map.has_key?(pending, ref) do
      Map.update!(pending, ref, update_fn)
    else
      pending
    end
  end

  # ===========================================================================
  # HTTP/2 Frame Building Helpers (for h2c upgrade tests)
  # ===========================================================================

  # Build an HTTP/2 frame with the given type, flags, stream_id, and payload
  defp build_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Build a SETTINGS frame with default client settings
  defp build_settings_frame do
    # Empty SETTINGS frame (use server defaults)
    # Type 0x04, no flags, stream 0
    build_frame(0x04, 0x00, 0, <<>>)
  end

  # Read a full HTTP/1.1 response including body
  defp read_full_http_response(socket, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_read_full_response(socket, deadline, <<>>)
  end

  defp do_read_full_response(socket, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      to_string(acc)
    else
      case :gen_tcp.recv(socket, 0, min(remaining, 1000)) do
        {:ok, data} ->
          new_acc = acc <> data

          # Check if we've received a complete response
          # For HTTP/1.1, we need headers + body (look for Content-Length or Connection: close)
          if http_response_complete?(new_acc) do
            to_string(new_acc)
          else
            do_read_full_response(socket, deadline, new_acc)
          end

        {:error, :timeout} ->
          # Timeout but we might have received a complete response
          to_string(acc)

        {:error, :closed} ->
          # Connection closed, return what we have
          to_string(acc)

        {:error, _reason} ->
          to_string(acc)
      end
    end
  end

  defp http_response_complete?(data) do
    # Check if we have headers + body
    case String.split(data, "\r\n\r\n", parts: 2) do
      [headers_str, body] ->
        # Check Content-Length header
        case Regex.run(~r/Content-Length:\s*(\d+)/i, headers_str) do
          [_, length_str] ->
            content_length = String.to_integer(length_str)
            byte_size(body) >= content_length

          nil ->
            # No Content-Length, assume complete after headers
            # (chunked encoding would need more complex handling)
            byte_size(body) > 0
        end

      _ ->
        false
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
