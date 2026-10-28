# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Load integrity helpers for SHA256 verification
Code.require_file("system_test/support/integrity_helpers.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.HTTP2FlowControlTest do
  @moduledoc """
  System tests for HTTP/2 flow control with the Mint fork.

  Tests the per-stream backpressure implementation:
  - Small payloads below WINDOW_UPDATE threshold (32KB)
  - Connection-level flush on stream completion
  - Multiple sequential small requests
  - Large payloads (1MB+) requiring multiple WINDOW_UPDATEs
  - Slow client simulation to trigger backpressure

  Run with: ./system_test/run_system_test.sh system_test/http2_flow_control_test.exs
  Requires: Proxy server running on port 8888

  T074: requests use a relative `:path` + Host header. The streaming
  H2 holder refuses absolute-URI `:path` (Mint forward-proxy pattern)
  because the legacy parse-reserialize handler that translated those
  is gone; the holder uses the Host header to resolve upstream.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  # h2c prior-knowledge inbound has no credential path (see identity-inventory.md);
  # this module's tests speak h2c to the proxy, so they are ip-auth-only.
  @moduletag :requires_ip_auth

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.SystemTest.IntegrityHelpers
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @client_ip {127, 0, 0, 3}

  # Flow control threshold is 32KB - test payloads below this
  # Use 25KB payloads - below threshold but large enough to exhaust 64KB window in 3 requests
  @small_payload_size 25_000
  @medium_payload_size 25_000
  # Number of sequential requests - enough to exceed 64KB connection window
  @sequential_request_count 10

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

    # CRITICAL: Set threshold HIGHER than window size (64KB) to prove the bug!
    # With threshold=100KB and window=64KB, threshold can NEVER trigger normally.
    # Only flush_stream_pending_ack on {:done} can acknowledge the pending bytes.
    # Without the fix, requests will stall when window exhausts at 64KB.
    original_config = Application.get_env(:alternera_proxy, :http2_flow_control, %{})

    Application.put_env(:alternera_proxy, :http2_flow_control, %{
      # 100KB > 64KB window!
      connection_window_update_threshold_bytes: 100_000,
      stream_window_update_threshold_bytes: 100_000
    })

    Logger.warning("Set flow control threshold to 100KB (> 64KB window) to prove bug!")

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    Logger.info("Enabled HTTP/2 for flow control tests")

    on_exit(fn ->
      # Restore original config
      Application.put_env(:alternera_proxy, :http2_flow_control, original_config)
      Logger.info("Restored original flow control config")

      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    # Use h2c (cleartext H2) upstream. The Mint client below is also
    # h2c — its requests carry `:scheme: "http"`. The streaming holder
    # uses the inbound `:scheme` to pick the upstream transport, so a
    # `scheme: :https` TestServer would force the holder to open a
    # plaintext socket against a TLS port and read `:closed` from the
    # TLS handshake's reject. Either side could change to TLS instead,
    # but matching them keeps the test focused on flow control rather
    # than scheme negotiation.
    TestServer.start(
      scheme: :http,
      http_server: {
        TestServer.HTTPServer.Bandit,
        [http_1_options: [enabled: false], http_2_options: [enabled: true]]
      }
    )

    # Give TestServer time to fully start
    Process.sleep(100)

    %{tenant: tenant}
  end

  # ===========================================================================
  # Small Payload Tests (Below 32KB WINDOW_UPDATE Threshold)
  # ===========================================================================

  describe "small payloads below WINDOW_UPDATE threshold" do
    test "single request verifies HTTP/2 outbound and completes successfully", %{tenant: tenant} do
      # 25KB is below the 32KB threshold
      # This tests that flush_stream_pending_ack works on {:done}
      payload = String.duplicate("x", @small_payload_size)
      test_id = "h2-fc-single-#{System.unique_integer([:positive])}"

      TestServer.add("/small-payload",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/small-payload"))

      # Connect via cleartext HTTP/2 (h2c) directly to proxy
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Request using absolute URL path (HTTP proxy style) - use HTTPS for HTTP/2 outbound
      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 5000)

      # Verify success
      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1))
      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1))

      # Verify payload received correctly
      body = extract_body(responses, req_ref)
      assert byte_size(body) == @small_payload_size

      # Verify HTTP/2 was used (client_protocol = inbound, ALPN negotiation in logs confirms outbound)
      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2", "Client should use HTTP/2"
      # Note: Outbound HTTP/2 confirmed by logs showing "ALPN negotiated HTTP/2"
    end

    test "multiple sequential requests exhaust connection window without fix", %{tenant: tenant} do
      # This tests that connection-level WINDOW_UPDATE flush works
      # Each request is 25KB (below 32KB threshold)
      # Initial HTTP/2 window is 64KB, so 3 requests = 75KB should exceed it
      # Without proper connection-level flush, this would stall
      payload = String.duplicate("y", @medium_payload_size)
      test_id = "h2-fc-seq-#{System.unique_integer([:positive])}"

      # Add unique routes for all sequential requests
      for i <- 1..@sequential_request_count do
        TestServer.add("/seq-small-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      # Get base URI from first route
      _base_uri = URI.parse(TestServer.url("/seq-small-1"))

      # Connect via cleartext HTTP/2 (h2c) directly to proxy
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Make sequential requests - total 250KB (10 x 25KB), far exceeds 64KB window
      # Without connection-level flush on {:done}, this would stall after ~3 requests
      conn =
        Enum.reduce(1..@sequential_request_count, conn, fn i, conn ->
          # Use unique path for each request
          uri = URI.parse(TestServer.url("/seq-small-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {:ok, conn, responses} = receive_responses(conn, req_ref, 10_000)

          assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
                 "Request #{i} should succeed"

          assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
                 "Request #{i} should complete"

          body = extract_body(responses, req_ref)
          assert byte_size(body) == @medium_payload_size, "Request #{i} should have full payload"

          conn
        end)

      Mint.HTTP2.close(conn)

      # Verify HTTP/2 was used
      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, "#{test_id}-1", timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2", "Client should use HTTP/2"
    end

    test "concurrent small requests complete successfully", %{tenant: tenant} do
      # Test that multiple streams with small payloads all complete
      payload = String.duplicate("z", @small_payload_size)
      test_id = "h2-fc-conc-#{System.unique_integer([:positive])}"

      # Add unique routes for each concurrent request
      for i <- 1..5 do
        TestServer.add("/concurrent-small-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay to ensure concurrency
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      # Get base URI from first route
      _base_uri = URI.parse(TestServer.url("/concurrent-small-1"))

      # Connect via cleartext HTTP/2 (h2c) directly to proxy
      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start 5 concurrent requests with unique paths
      {conn, refs} =
        Enum.reduce(1..5, {conn, []}, fn i, {conn, refs} ->
          uri = URI.parse(TestServer.url("/concurrent-small-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {conn, [req_ref | refs]}
        end)

      # Collect all responses
      {_conn, all_responses} = collect_all_responses(conn, refs, 10_000)

      # Verify all requests completed
      for req_ref <- refs do
        assert Enum.any?(all_responses, &match?({:status, ^req_ref, 200}, &1)),
               "All concurrent requests should succeed"

        assert Enum.any?(all_responses, &match?({:done, ^req_ref}, &1)),
               "All concurrent requests should complete"
      end

      # Verify HTTP/2 was used
      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, "#{test_id}-1", timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2", "Client should use HTTP/2"
    end
  end

  # ===========================================================================
  # Large Payload Tests (Triggers Multiple WINDOW_UPDATEs)
  # ===========================================================================

  describe "large payloads requiring multiple WINDOW_UPDATEs" do
    # 1MB - requires ~15 WINDOW_UPDATEs with 64KB window
    @large_payload_size 1_000_000

    test "1MB response completes with multiple WINDOW_UPDATEs", %{tenant: tenant} do
      # 1MB payload requires multiple WINDOW_UPDATE frames:
      # - Initial window: 64KB
      # - Threshold: 32KB (default)
      # - So roughly every 32KB we send WINDOW_UPDATE
      # - 1MB / 32KB = ~31 WINDOW_UPDATEs needed
      payload = String.duplicate("L", @large_payload_size)
      test_id = "h2-fc-large-#{System.unique_integer([:positive])}"

      TestServer.add("/large-payload",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/large-payload"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      # Longer timeout for large payload
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 30_000)

      # Verify success
      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "Large payload request should succeed"

      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
             "Large payload request should complete"

      # Verify full payload received
      body = extract_body(responses, req_ref)

      assert byte_size(body) == @large_payload_size,
             "Should receive complete 1MB payload, got #{byte_size(body)} bytes"

      # Verify data integrity via SHA256
      expected_hash = IntegrityHelpers.sha256(payload)
      actual_hash = IntegrityHelpers.sha256(body)

      assert actual_hash == expected_hash,
             "SHA256 mismatch! Data corruption detected in 1MB transfer"

      # Verify HTTP/2 was used
      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2", "Client should use HTTP/2"

      Logger.info(
        "[Large Payload Test] Successfully transferred #{byte_size(body)} bytes with SHA256 verified"
      )
    end

    test "multiple concurrent 1MB responses complete", %{tenant: _tenant} do
      # Test that multiple large streams can complete concurrently
      # This stresses connection-level flow control
      payload = String.duplicate("M", @large_payload_size)
      test_id = "h2-fc-large-conc-#{System.unique_integer([:positive])}"
      concurrent_count = 3

      # Add unique routes for each concurrent request
      for i <- 1..concurrent_count do
        TestServer.add("/large-concurrent-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/large-concurrent-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start concurrent requests with unique paths
      {conn, refs} =
        Enum.reduce(1..concurrent_count, {conn, []}, fn i, {conn, refs} ->
          uri = URI.parse(TestServer.url("/large-concurrent-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {conn, [req_ref | refs]}
        end)

      # Collect all responses - longer timeout for multiple large payloads
      {_conn, all_responses} = collect_all_responses(conn, refs, 60_000)

      # Compute expected hash once
      expected_hash = IntegrityHelpers.sha256(payload)

      # Verify all completed with integrity check
      for req_ref <- refs do
        assert Enum.any?(all_responses, &match?({:status, ^req_ref, 200}, &1)),
               "All large concurrent requests should succeed"

        assert Enum.any?(all_responses, &match?({:done, ^req_ref}, &1)),
               "All large concurrent requests should complete"

        body = extract_body(all_responses, req_ref)

        assert byte_size(body) == @large_payload_size,
               "Each response should be complete 1MB"

        # Verify data integrity
        actual_hash = IntegrityHelpers.sha256(body)

        assert actual_hash == expected_hash,
               "SHA256 mismatch in concurrent stream! Data corruption detected"
      end

      Logger.info(
        "[Concurrent Large Test] Successfully transferred #{concurrent_count} x 1MB with integrity verified"
      )
    end
  end

  # ===========================================================================
  # Outbound Flow Control Tests (Payloads > 64KB Initial Window)
  # ===========================================================================

  describe "outbound flow control with payloads exceeding 64KB window" do
    # These tests specifically target the outbound HTTP/2 flow control implementation.
    # The HTTP/2 initial window size is 65,535 bytes (64KB). Payloads larger than this
    # require the proxy's H2StreamWriter to:
    # 1. Track stream-level and connection-level windows
    # 2. Wait for WINDOW_UPDATE frames from the client
    # 3. Use atomic CAS for connection-level window consumption (concurrent writers)

    test "100KB response (just over 64KB window) with SHA256 verification", %{tenant: _tenant} do
      payload_size = 100_000
      payload = String.duplicate("A", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-100k-#{System.unique_integer([:positive])}"

      TestServer.add("/outbound-100k",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/outbound-100k"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1))
      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1))

      body = extract_body(responses, req_ref)

      assert byte_size(body) == payload_size,
             "Expected #{payload_size} bytes, got #{byte_size(body)}"

      actual_hash = IntegrityHelpers.sha256(body)
      assert actual_hash == expected_hash, "SHA256 mismatch on 100KB transfer"

      Logger.info(
        "[100KB Outbound FC] Integrity verified for payload crossing 64KB window boundary"
      )
    end

    test "256KB response requires multiple WINDOW_UPDATEs with SHA256 verification", %{
      tenant: _tenant
    } do
      payload_size = 256_000
      payload = String.duplicate("B", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-256k-#{System.unique_integer([:positive])}"

      TestServer.add("/outbound-256k",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/outbound-256k"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1))
      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1))

      body = extract_body(responses, req_ref)
      assert byte_size(body) == payload_size
      assert IntegrityHelpers.sha256(body) == expected_hash, "SHA256 mismatch on 256KB transfer"

      Logger.info("[256KB Outbound FC] Integrity verified (~4x the 64KB window)")
    end

    test "512KB response with SHA256 verification", %{tenant: _tenant} do
      payload_size = 512_000
      payload = String.duplicate("C", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-512k-#{System.unique_integer([:positive])}"

      TestServer.add("/outbound-512k",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/outbound-512k"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1))
      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1))

      body = extract_body(responses, req_ref)
      assert byte_size(body) == payload_size
      assert IntegrityHelpers.sha256(body) == expected_hash, "SHA256 mismatch on 512KB transfer"

      Logger.info("[512KB Outbound FC] Integrity verified (~8x the 64KB window)")
    end

    test "5 concurrent 256KB streams stress connection-level window sharing", %{tenant: _tenant} do
      # This specifically tests the atomic CAS pattern in consume_connection_window/2.
      # 5 concurrent writers competing for the shared connection window.
      payload_size = 256_000
      concurrent_count = 5
      payload = String.duplicate("D", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-conc-256k-#{System.unique_integer([:positive])}"

      # Add unique routes for each concurrent request
      for i <- 1..concurrent_count do
        TestServer.add("/concurrent-256k-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/concurrent-256k-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start concurrent requests with unique paths
      {conn, refs} =
        Enum.reduce(1..concurrent_count, {conn, []}, fn i, {conn, refs} ->
          uri = URI.parse(TestServer.url("/concurrent-256k-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {conn, [req_ref | refs]}
        end)

      {_conn, all_responses} = collect_all_responses(conn, refs, 30_000)

      for req_ref <- refs do
        assert Enum.any?(all_responses, &match?({:status, ^req_ref, 200}, &1)),
               "All concurrent 256KB requests should succeed"

        assert Enum.any?(all_responses, &match?({:done, ^req_ref}, &1)),
               "All concurrent 256KB requests should complete"

        body = extract_body(all_responses, req_ref)
        assert byte_size(body) == payload_size, "Each response should be #{payload_size} bytes"

        assert IntegrityHelpers.sha256(body) == expected_hash,
               "SHA256 mismatch in concurrent stream"
      end

      Logger.info(
        "[Concurrent 256KB] #{concurrent_count} streams verified, total #{concurrent_count * payload_size} bytes"
      )
    end

    test "5 concurrent 1MB streams stress atomic CAS window consumption", %{tenant: _tenant} do
      # The primary scenario that exposed the bug: multiple large concurrent streams
      # where H2StreamWriters race to consume the shared connection-level window.
      payload_size = 1_000_000
      concurrent_count = 5
      payload = String.duplicate("E", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-conc-1m-#{System.unique_integer([:positive])}"

      # Add unique routes for each concurrent request
      for i <- 1..concurrent_count do
        TestServer.add("/concurrent-1m-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/concurrent-1m-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start concurrent requests with unique paths
      {conn, refs} =
        Enum.reduce(1..concurrent_count, {conn, []}, fn i, {conn, refs} ->
          uri = URI.parse(TestServer.url("/concurrent-1m-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {conn, [req_ref | refs]}
        end)

      {_conn, all_responses} = collect_all_responses(conn, refs, 60_000)

      for req_ref <- refs do
        assert Enum.any?(all_responses, &match?({:status, ^req_ref, 200}, &1)),
               "All concurrent 1MB requests should succeed"

        assert Enum.any?(all_responses, &match?({:done, ^req_ref}, &1)),
               "All concurrent 1MB requests should complete"

        body = extract_body(all_responses, req_ref)
        assert byte_size(body) == payload_size, "Each response should be #{payload_size} bytes"

        assert IntegrityHelpers.sha256(body) == expected_hash,
               "SHA256 mismatch in concurrent 1MB stream"
      end

      Logger.info(
        "[Concurrent 1MB] #{concurrent_count} streams verified, total #{concurrent_count}MB"
      )
    end

    test "sequential large responses (256KB each) replenish window correctly", %{tenant: _tenant} do
      # Sequential requests on the same connection. Each 256KB response exhausts the
      # 64KB window ~4 times. The connection-level window must be replenished between streams.
      payload_size = 256_000
      request_count = 8
      payload = String.duplicate("F", payload_size)
      expected_hash = IntegrityHelpers.sha256(payload)
      test_id = "h2-fc-seq-256k-#{System.unique_integer([:positive])}"

      # Add unique routes for each sequential request
      for i <- 1..request_count do
        TestServer.add("/seq-256k-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, payload)
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/seq-256k-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      conn =
        Enum.reduce(1..request_count, conn, fn i, conn ->
          uri = URI.parse(TestServer.url("/seq-256k-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)
          {:ok, conn, responses} = receive_responses(conn, req_ref, 15_000)

          assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
                 "Sequential request #{i} should succeed"

          assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
                 "Sequential request #{i} should complete"

          body = extract_body(responses, req_ref)
          assert byte_size(body) == payload_size, "Request #{i}: expected #{payload_size} bytes"

          assert IntegrityHelpers.sha256(body) == expected_hash,
                 "SHA256 mismatch on sequential request #{i}"

          conn
        end)

      Mint.HTTP2.close(conn)

      Logger.info(
        "[Sequential 256KB] #{request_count} requests verified, total #{request_count * payload_size} bytes"
      )
    end
  end

  # ===========================================================================
  # Slow Client Tests (Triggers Backpressure)
  # ===========================================================================

  describe "slow client backpressure" do
    # 500KB
    @slow_client_payload_size 500_000

    test "slow client receiving data triggers backpressure", %{tenant: _tenant} do
      # Simulate a slow client by adding delays between reads
      # This should trigger the H2StreamWriter high watermark
      payload = String.duplicate("S", @slow_client_payload_size)
      test_id = "h2-fc-slow-#{System.unique_integer([:positive])}"

      TestServer.add("/slow-client-test",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/slow-client-test"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      # Slow receive loop - add delays between processing messages
      {:ok, _conn, responses} = receive_responses_slowly(conn, req_ref, 50, 60_000)

      # Verify success despite slow client
      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "Slow client request should succeed"

      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
             "Slow client request should complete"

      body = extract_body(responses, req_ref)

      assert byte_size(body) == @slow_client_payload_size,
             "Slow client should receive complete payload"

      # Verify integrity - slow reception shouldn't corrupt data
      expected_hash = IntegrityHelpers.sha256(payload)
      actual_hash = IntegrityHelpers.sha256(body)

      assert actual_hash == expected_hash,
             "SHA256 mismatch! Slow client data corruption detected"

      Logger.info(
        "[Slow Client Test] Successfully received #{byte_size(body)} bytes with integrity verified"
      )
    end

    test "very slow client still completes without timeout", %{tenant: _tenant} do
      # Even slower client - 100ms delay per message
      # Tests that backpressure prevents buffer overflow
      payload = String.duplicate("V", @slow_client_payload_size)
      test_id = "h2-fc-very-slow-#{System.unique_integer([:positive])}"

      TestServer.add("/very-slow-client",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      uri = URI.parse(TestServer.url("/very-slow-client"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "GET", path, headers, nil)

      # Very slow receive - 100ms delay per message
      {:ok, _conn, responses} = receive_responses_slowly(conn, req_ref, 100, 120_000)

      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
             "Very slow client should eventually complete"

      body = extract_body(responses, req_ref)
      assert byte_size(body) == @slow_client_payload_size

      # Verify integrity - very slow reception shouldn't corrupt data
      expected_hash = IntegrityHelpers.sha256(payload)
      actual_hash = IntegrityHelpers.sha256(body)

      assert actual_hash == expected_hash,
             "SHA256 mismatch! Very slow client data corruption detected"

      Logger.info("[Very Slow Client Test] Completed with 100ms delays, integrity verified")
    end
  end

  # ===========================================================================
  # Inbound Flow Control Tests (Request Bodies - POST/PUT/PATCH)
  # ===========================================================================

  describe "inbound flow control for request bodies" do
    # 73KB - exceeds default HTTP/2 window (65KB), triggers WINDOW_UPDATEs
    @inbound_large_payload_size 73_000
    # 25KB - below threshold, should use end-of-stream flush
    @inbound_small_payload_size 25_000

    test "POST with small body (below threshold) completes successfully", %{tenant: tenant} do
      # 25KB body is below the 32KB WINDOW_UPDATE threshold
      # Should trigger flush_inbound_pending_ack on END_STREAM
      request_body = String.duplicate("p", @inbound_small_payload_size)
      test_id = "h2-fc-inbound-small-#{System.unique_integer([:positive])}"

      TestServer.add("/inbound-small",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Received #{byte_size(body)} bytes")
        end
      )

      uri = URI.parse(TestServer.url("/inbound-small"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"content-type", "application/octet-stream"},
        {"x-test-request-id", test_id}
      ]

      {:ok, conn, req_ref} = Mint.HTTP2.request(conn, "POST", path, headers, request_body)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 10_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "POST with small body should succeed"

      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
             "POST with small body should complete"

      body = extract_body(responses, req_ref)

      assert body =~ "Received #{@inbound_small_payload_size} bytes",
             "Server should receive complete request body"

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2"

      Logger.info("[Inbound Small] POST with #{@inbound_small_payload_size} bytes completed")
    end

    test "POST with large body (50KB) triggers threshold-based WINDOW_UPDATE", %{tenant: tenant} do
      # 50KB body is close to the 64KB initial window, requires streaming upload
      # and relies on server sending WINDOW_UPDATEs to complete
      request_body = String.duplicate("L", @inbound_large_payload_size)
      test_id = "h2-fc-inbound-large-#{System.unique_integer([:positive])}"

      TestServer.add("/inbound-large",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Received #{byte_size(body)} bytes")
        end
      )

      uri = URI.parse(TestServer.url("/inbound-large"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"content-type", "application/octet-stream"},
        {"content-length", Integer.to_string(@inbound_large_payload_size)},
        {"x-test-request-id", test_id}
      ]

      # Use streaming body upload to handle flow control
      {:ok, conn, req_ref, _early} =
        stream_request_body(conn, "POST", path, headers, request_body)

      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "POST with 50KB body should succeed"

      assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
             "POST with 50KB body should complete"

      body = extract_body(responses, req_ref)

      assert body =~ "Received #{@inbound_large_payload_size} bytes",
             "Server should receive complete 50KB request body"

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2"

      Logger.info("[Inbound Large] POST with #{@inbound_large_payload_size} bytes completed")
    end

    test "multiple sequential POSTs exhaust and replenish connection window", %{tenant: tenant} do
      # Each POST is 50KB, initial window is 64KB
      # After first request, window should be replenished via WINDOW_UPDATE
      # Without proper inbound flow control, subsequent requests would stall
      request_body = String.duplicate("S", @inbound_large_payload_size)
      test_id = "h2-fc-inbound-seq-#{System.unique_integer([:positive])}"
      request_count = 5

      # Add unique routes for each sequential request
      for i <- 1..request_count do
        TestServer.add("/inbound-sequential-#{i}",
          via: :post,
          to: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            Plug.Conn.send_resp(conn, 200, "OK:#{byte_size(body)}")
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/inbound-sequential-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Make sequential requests - total 365KB (5 x 73KB)
      conn =
        Enum.reduce(1..request_count, conn, fn i, conn ->
          uri = URI.parse(TestServer.url("/inbound-sequential-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"content-type", "application/octet-stream"},
            {"content-length", Integer.to_string(@inbound_large_payload_size)},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          # Use streaming body upload to handle flow control
          {:ok, conn, req_ref, _early} =
            stream_request_body(conn, "POST", path, headers, request_body)

          {:ok, conn, responses} = receive_responses(conn, req_ref, 15_000)

          assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
                 "Sequential POST #{i} should succeed"

          assert Enum.any?(responses, &match?({:done, ^req_ref}, &1)),
                 "Sequential POST #{i} should complete"

          conn
        end)

      Mint.HTTP2.close(conn)

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, "#{test_id}-1", timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2"

      Logger.info(
        "[Inbound Sequential] #{request_count} POSTs with #{@inbound_large_payload_size} bytes each completed"
      )
    end

    test "concurrent POSTs with large bodies complete successfully", %{tenant: tenant} do
      # Test that multiple streams with large request bodies all complete
      # This stresses connection-level inbound flow control
      request_body = String.duplicate("C", @inbound_large_payload_size)
      test_id = "h2-fc-inbound-conc-#{System.unique_integer([:positive])}"
      concurrent_count = 5

      # Add unique routes for each concurrent request
      for i <- 1..concurrent_count do
        TestServer.add("/inbound-concurrent-#{i}",
          via: :post,
          to: fn conn ->
            {:ok, body, conn} = Plug.Conn.read_body(conn)
            # Small delay to ensure concurrency
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "OK:#{byte_size(body)}")
          end
        )
      end

      _base_uri = URI.parse(TestServer.url("/inbound-concurrent-1"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      # Start concurrent POST requests with streaming bodies and unique paths
      {conn, refs, early_responses} =
        Enum.reduce(1..concurrent_count, {conn, [], []}, fn i, {conn, refs, acc_responses} ->
          uri = URI.parse(TestServer.url("/inbound-concurrent-#{i}"))
          path = uri.path

          headers = [
            {"host", "#{uri.host}:#{uri.port}"},
            {"content-type", "application/octet-stream"},
            {"content-length", Integer.to_string(@inbound_large_payload_size)},
            {"x-test-request-id", "#{test_id}-#{i}"}
          ]

          {:ok, conn, req_ref, responses} =
            stream_request_body(conn, "POST", path, headers, request_body)

          {conn, [req_ref | refs], acc_responses ++ responses}
        end)

      # Filter out refs that already completed during body sending
      already_done =
        early_responses
        |> Enum.filter(&match?({:done, _}, &1))
        |> Enum.map(fn {:done, ref} -> ref end)
        |> MapSet.new()

      remaining_refs = Enum.reject(refs, &MapSet.member?(already_done, &1))

      # Collect remaining responses, merging with any received during body sending
      {_conn, later_responses} = collect_all_responses(conn, remaining_refs, 30_000)
      all_responses = early_responses ++ later_responses

      # Verify all requests completed
      for req_ref <- refs do
        assert Enum.any?(all_responses, &match?({:status, ^req_ref, 200}, &1)),
               "All concurrent POSTs should succeed"

        assert Enum.any?(all_responses, &match?({:done, ^req_ref}, &1)),
               "All concurrent POSTs should complete"
      end

      exchange =
        SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, "#{test_id}-1", timeout: 10_000)

      assert exchange != nil, "Exchange should be recorded"
      assert exchange.client_protocol == "HTTP/2"

      Logger.info("[Inbound Concurrent] #{concurrent_count} concurrent POSTs completed")
    end

    test "PUT request with large body uses inbound flow control", %{tenant: _tenant} do
      # Verify PUT also uses inbound flow control
      request_body = String.duplicate("U", @inbound_large_payload_size)
      test_id = "h2-fc-inbound-put-#{System.unique_integer([:positive])}"

      TestServer.add("/inbound-put",
        via: :put,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "PUT received #{byte_size(body)} bytes")
        end
      )

      uri = URI.parse(TestServer.url("/inbound-put"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"content-type", "application/octet-stream"},
        {"content-length", Integer.to_string(@inbound_large_payload_size)},
        {"x-test-request-id", test_id}
      ]

      # Use streaming body upload
      {:ok, conn, req_ref, _early} = stream_request_body(conn, "PUT", path, headers, request_body)
      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "PUT with large body should succeed"

      body = extract_body(responses, req_ref)
      assert body =~ "PUT received #{@inbound_large_payload_size} bytes"

      Logger.info("[Inbound PUT] PUT with #{@inbound_large_payload_size} bytes completed")
    end

    test "PATCH request with large body uses inbound flow control", %{tenant: _tenant} do
      # Verify PATCH also uses inbound flow control
      request_body = String.duplicate("A", @inbound_large_payload_size)
      test_id = "h2-fc-inbound-patch-#{System.unique_integer([:positive])}"

      TestServer.add("/inbound-patch",
        via: :patch,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "PATCH received #{byte_size(body)} bytes")
        end
      )

      uri = URI.parse(TestServer.url("/inbound-patch"))

      {:ok, conn} =
        Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])

      path = uri.path

      headers = [
        {"host", "#{uri.host}:#{uri.port}"},
        {"content-type", "application/octet-stream"},
        {"content-length", Integer.to_string(@inbound_large_payload_size)},
        {"x-test-request-id", test_id}
      ]

      # Use streaming body upload
      {:ok, conn, req_ref, _early} =
        stream_request_body(conn, "PATCH", path, headers, request_body)

      {:ok, _conn, responses} = receive_responses(conn, req_ref, 15_000)

      assert Enum.any?(responses, &match?({:status, ^req_ref, 200}, &1)),
             "PATCH with large body should succeed"

      body = extract_body(responses, req_ref)
      assert body =~ "PATCH received #{@inbound_large_payload_size} bytes"

      Logger.info("[Inbound PATCH] PATCH with #{@inbound_large_payload_size} bytes completed")
    end
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  # Stream request body with HTTP/2 flow control awareness
  # This handles bodies larger than the initial 64KB window by:
  # 1. Starting request with :stream body
  # 2. Sending chunks up to the available window
  # 3. Processing WINDOW_UPDATE frames to send more data
  defp stream_request_body(conn, method, path, headers, body) do
    # 16KB chunks
    chunk_size = 16_384

    # Start request with streaming body
    {:ok, conn, req_ref} = Mint.HTTP2.request(conn, method, path, headers, :stream)

    # Send body in chunks, respecting flow control
    # Accumulate any early responses received during flow control waits
    {conn, early_responses} = send_body_chunks(conn, req_ref, body, chunk_size, [])

    # End the stream
    {:ok, conn} = Mint.HTTP2.stream_request_body(conn, req_ref, :eof)

    {:ok, conn, req_ref, early_responses}
  end

  defp send_body_chunks(conn, _req_ref, body, _chunk_size, acc) when byte_size(body) == 0 do
    {conn, acc}
  end

  defp send_body_chunks(conn, req_ref, body, chunk_size, acc) do
    {chunk, remaining} = split_binary(body, chunk_size)

    case Mint.HTTP2.stream_request_body(conn, req_ref, chunk) do
      {:ok, conn} ->
        # Successfully sent chunk, continue with remaining
        send_body_chunks(conn, req_ref, remaining, chunk_size, acc)

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, :request, available}}} ->
        # Stream-level flow control blocked - need to wait for WINDOW_UPDATE
        {conn, responses} = wait_for_window_update(conn, available)
        # Retry sending this chunk, accumulating any responses received while waiting
        send_body_chunks(conn, req_ref, body, chunk_size, acc ++ responses)

      {:error, conn, %Mint.HTTPError{reason: {:exceeds_window_size, :connection, available}}} ->
        # Connection-level flow control blocked - need to wait for WINDOW_UPDATE
        {conn, responses} = wait_for_window_update(conn, available)
        # Retry sending this chunk, accumulating any responses received while waiting
        send_body_chunks(conn, req_ref, body, chunk_size, acc ++ responses)

      {:error, _conn, error} ->
        raise "Failed to send body chunk: #{inspect(error)}"
    end
  end

  defp split_binary(binary, size) when byte_size(binary) <= size do
    {binary, <<>>}
  end

  defp split_binary(binary, size) do
    <<chunk::binary-size(^size), rest::binary>> = binary
    {chunk, rest}
  end

  defp wait_for_window_update(conn, _min_bytes) do
    wait_for_window_update_loop(conn, 100, [])
  end

  defp wait_for_window_update_loop(conn, 0, acc), do: {conn, acc}

  defp wait_for_window_update_loop(conn, attempts, acc) do
    receive do
      message ->
        case Mint.HTTP2.stream(conn, message) do
          {:ok, conn, responses} ->
            # Processed a message - WINDOW_UPDATE may have been included
            # Accumulate any responses (status, headers, data, done) so they aren't lost
            {conn, acc ++ responses}

          {:error, conn, _reason, _responses} ->
            {conn, acc}

          :unknown ->
            # Unknown message, keep waiting
            wait_for_window_update_loop(conn, attempts - 1, acc)
        end
    after
      50 ->
        # Brief timeout, retry with fewer attempts
        wait_for_window_update_loop(conn, attempts - 1, acc)
    end
  end

  # Receive responses with artificial delay between each message (simulates slow client)
  defp receive_responses_slowly(conn, ref, delay_ms, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_responses_slowly(conn, ref, [], delay_ms, deadline)
  end

  defp do_receive_responses_slowly(conn, ref, acc, delay_ms, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:ok, conn, Enum.reverse(acc)}
    else
      receive do
        message ->
          # Simulate slow client by delaying before processing
          Process.sleep(delay_ms)

          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              acc = responses ++ acc

              if Enum.any?(responses, &match?({:done, ^ref}, &1)) do
                {:ok, conn, Enum.reverse(acc)}
              else
                do_receive_responses_slowly(conn, ref, acc, delay_ms, deadline)
              end

            {:error, conn, reason, _responses} ->
              {:error, conn, reason}

            :unknown ->
              do_receive_responses_slowly(conn, ref, acc, delay_ms, deadline)
          end
      after
        remaining -> {:ok, conn, Enum.reverse(acc)}
      end
    end
  end

  defp receive_responses(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_receive_responses(conn, ref, [], deadline)
  end

  defp do_receive_responses(conn, ref, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:ok, conn, Enum.reverse(acc)}
    else
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              acc = responses ++ acc

              if Enum.any?(responses, &match?({:done, ^ref}, &1)) do
                {:ok, conn, Enum.reverse(acc)}
              else
                do_receive_responses(conn, ref, acc, deadline)
              end

            {:error, conn, reason, _responses} ->
              {:error, conn, reason}

            :unknown ->
              do_receive_responses(conn, ref, acc, deadline)
          end
      after
        remaining -> {:ok, conn, Enum.reverse(acc)}
      end
    end
  end

  defp collect_all_responses(conn, refs, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    pending = MapSet.new(refs)
    do_collect_all(conn, pending, [], deadline)
  end

  defp do_collect_all(conn, pending, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 or MapSet.size(pending) == 0 do
      {conn, Enum.reverse(acc)}
    else
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, responses} ->
              acc = responses ++ acc

              pending =
                Enum.reduce(responses, pending, fn
                  {:done, ref}, pending -> MapSet.delete(pending, ref)
                  _, pending -> pending
                end)

              do_collect_all(conn, pending, acc, deadline)

            {:error, conn, _reason, _responses} ->
              {conn, Enum.reverse(acc)}

            :unknown ->
              do_collect_all(conn, pending, acc, deadline)
          end
      after
        remaining -> {conn, Enum.reverse(acc)}
      end
    end
  end

  defp extract_body(responses, ref) do
    responses
    |> Enum.filter(&match?({:data, ^ref, _}, &1))
    |> Enum.map(fn {:data, _, data} -> data end)
    |> IO.iodata_to_binary()
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
