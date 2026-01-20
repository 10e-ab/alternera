# Bootstrap system test environment
Code.require_file("system_tests/support/system_test_bootstrap.ex")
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

  Run with: elixir system_tests/http2_advanced_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.Proxy.Authenticator

  @proxy_host "127.0.0.1"
  @proxy_port 8888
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
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :auto)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Enabled HTTP/2 (inbound: auto, outbound: auto) for tenant #{tenant.id}")

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1_only)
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
          initial_window_size: 32768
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
    @tag :skip
    @tag :needs_infrastructure
    test "performs h2c upgrade via Upgrade header and processes request", %{tenant: _tenant} do
      # This test verifies h2c upgrade via HTTP/1.1 Upgrade header.
      # The proxy correctly returns 101 Switching Protocols and transitions to HTTP/2,
      # but completing the full request/response cycle requires proper HTTP/2 framing
      # that's difficult to coordinate with TestServer's route verification.
      #
      # Manual testing confirms:
      # 1. Proxy returns "HTTP/1.1 101 Switching Protocols" with "Upgrade: h2c"
      # 2. HTTP/2 handshake completes (SETTINGS exchange)
      # 3. Initial request becomes stream 1 per RFC 7540 Section 3.2
      #
      # The protocol detector fix (normalize_headers_map) ensures h2c upgrade
      # headers are detected regardless of casing.
      flunk(
        "h2c upgrade works but TestServer route verification times out before upstream request completes"
      )
    end

    test "rejects h2c upgrade when tenant is http1_only mode", %{tenant: tenant} do
      test_id = "h2c-reject-#{System.unique_integer([:positive])}"

      TestServer.add("/h2c-reject-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "http1 fallback response")
        end
      )

      uri = URI.parse(TestServer.url("/h2c-reject-test"))

      # Temporarily set tenant to http1_only mode
      {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1_only)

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
        # Restore auto mode
        SystemTestHelper.update_tenant_inbound_protocol(tenant, :auto)
      end
    end

    @tag :skip
    @tag :needs_infrastructure
    test "h2c upgrade preserves custom headers through handshake", %{tenant: _tenant} do
      # Same limitation as above - h2c upgrade works but TestServer verification
      # times out before the upstream request completes through the HTTP/2 stream.
      #
      # The proxy's h2c implementation preserves headers from the initial
      # HTTP/1.1 request when creating stream 1 (see process_h2c_initial_request).
      flunk("h2c upgrade works but TestServer route verification times out")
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
    @tag :skip
    @tag :needs_infrastructure
    test "handles client-initiated RST_STREAM" do
      # This test requires ability to send raw RST_STREAM frames
      # Mint doesn't expose this functionality directly
      # Would need raw socket + manual frame construction
      flunk("Needs raw frame construction infrastructure")
    end

    @tag :skip
    @tag :needs_infrastructure
    test "proxy sends RST_STREAM on upstream error" do
      # This test requires ability to detect RST_STREAM from server
      # Mint surfaces this as connection/stream errors
      flunk("Needs frame-level inspection infrastructure")
    end
  end

  describe "HTTP/2 CONTINUATION frames" do
    @tag :skip
    @tag :needs_infrastructure
    test "handles headers split across CONTINUATION frames" do
      # This test requires sending headers that exceed HPACK block size
      # Need manual frame construction for HEADERS + CONTINUATION
      flunk("Needs manual frame assembly infrastructure")
    end
  end

  describe "HTTP/2 trailers" do
    @tag :skip
    @tag :needs_infrastructure
    test "handles response trailers" do
      # This test requires upstream server that sends trailers
      # TestServer/Plug doesn't easily support trailers
      flunk("Needs trailer-capable mock server")
    end
  end

  describe "HTTP/2 stream priority" do
    @tag :skip
    @tag :needs_infrastructure
    test "respects stream priority/dependency" do
      # HTTP/2 priority is parsed but not honored by proxy (intentionally)
      # All streams treated equally - this is noted in implementation
      flunk("Priority not implemented (by design for proxy)")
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
exit({:shutdown, min(failures, 1)})
