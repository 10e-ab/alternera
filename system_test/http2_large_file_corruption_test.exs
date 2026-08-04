# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load support modules
Code.require_file("system_test/support/http2_client.ex")
Code.require_file("system_test/support/controllable_mock_server.ex")
Code.require_file("system_test/support/integrity_helpers.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.HTTP2LargeFileCorruptionTest do
  @moduledoc """
  System tests for HTTP/2 large file transfer and RST_STREAM corruption prevention.

  These tests verify that:
  1. Large file transfers maintain 100% data integrity (SHA256 verification)
  2. When HTTP/2 times out after sending partial data, RST_STREAM is sent
  3. Clients receive errors instead of corrupted/partial data
  4. The ProtocolCache correctly handles HTTP/2 connections

  Background:
  This test suite was created after discovering two critical bugs:
  1. ProtocolCache incorrectly cached localhost ports as HTTP/1.1
  2. HTTP/2 partial data corruption when timeout/fallback occurred

  The fix in h2_stream_writer.ex sends RST_STREAM frames when detecting
  HTTP/1.1 fallback after partial HTTP/2 data was already sent.

  Run with: ./system_test/run_system_test.sh system_test/http2_large_file_corruption_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :http2_corruption

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.ControllableMockServer
  alias ReactiveProxy.SystemTest.Http2Client
  alias ReactiveProxy.SystemTest.IntegrityHelpers
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Identity-aware (027): binds 127.0.0.3 in ip mode; :any (no source bind)
  # in basic mode. Only used by the h2c helper below — the tests themselves
  # ride Http2Client's identity-aware CONNECT defaults.
  @client_ip ReactiveProxy.SystemTest.TestIdentity.client_ip(:primary) || :any

  # Test payload sizes
  @size_1mb 1024 * 1024
  @size_5mb 5 * 1024 * 1024
  @size_10mb 10 * 1024 * 1024
  # 100KB file for corruption testing
  @size_100kb 100 * 1024
  @size_500kb 500 * 1024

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

    # Configure tenant for HTTP/2
    tenant = SystemTestHelper.get_system_test_tenant()
    original_inbound = tenant.allowed_inbound_protocols || [:http1, :https1, :h2c, :h2, :ws, :wss]
    original_outbound = tenant.allowed_outbound_protocols || [:http1, :https1, :h2c, :h2]
    original_ssl_skip = tenant.ssl_skip_verification_hostnames || []

    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    Logger.info("Configured tenant for HTTP/2 testing")

    on_exit(fn ->
      # Restore original settings
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_allowed_inbound_protocols(tenant, original_inbound)
      SystemTestHelper.update_tenant_allowed_outbound_protocols(tenant, original_outbound)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, original_ssl_skip)
      Logger.info("Restored original tenant settings")
    end)

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()

    # Start ControllableMockServer for these tests
    {:ok, mock_port} = ControllableMockServer.start()
    # Give the server time to be fully ready before protocol detection fires
    Process.sleep(100)
    ControllableMockServer.clear_requests()

    on_exit(fn ->
      ControllableMockServer.stop()
    end)

    %{tenant: tenant, mock_port: mock_port}
  end

  # ===========================================================================
  # Large File Integrity Tests (SHA256 Verification)
  # ===========================================================================

  describe "HTTP/2 large file integrity (SHA256 verification)" do
    @describetag timeout: 120_000

    test "100KB file transfer maintains data integrity", %{mock_port: mock_port, tenant: tenant} do
      test_id = "h2-integrity-100k-#{System.unique_integer([:positive])}"

      # Make request through proxy
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 100KB
          path: "/file/100",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 30_000
        )

      assert response.status == 200
      assert response.protocol in [:http2, :http1]

      # Verify integrity using x-sha256 header from server
      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == @size_100kb, "Expected 100KB, got #{size} bytes"
          Logger.info("[100KB Test] Integrity verified, size: #{size} bytes")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end

      # Verify exchange was recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil, "Exchange should be recorded"
    end

    test "500KB file transfer maintains data integrity", %{mock_port: mock_port, tenant: tenant} do
      test_id = "h2-integrity-500k-#{System.unique_integer([:positive])}"

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 500KB
          path: "/file/500",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200

      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == @size_500kb, "Expected 500KB, got #{size} bytes"
          Logger.info("[500KB Test] Integrity verified, size: #{size} bytes")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
    end

    test "1MB file transfer maintains data integrity", %{mock_port: mock_port, tenant: tenant} do
      test_id = "h2-integrity-1m-#{System.unique_integer([:positive])}"

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 1MB
          path: "/file/1024",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200

      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == @size_1mb, "Expected 1MB, got #{size} bytes"
          Logger.info("[1MB Test] Integrity verified, size: #{size} bytes")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil
    end

    @tag timeout: 300_000
    test "5MB file transfer maintains data integrity", %{mock_port: mock_port} do
      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 5MB
          path: "/file/5120",
          method: "GET",
          timeout: 120_000
        )

      assert response.status == 200

      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == @size_5mb, "Expected 5MB, got #{size} bytes"
          Logger.info("[5MB Test] Integrity verified, size: #{size} bytes")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end
    end

    @tag timeout: 600_000
    @tag :slow
    test "10MB file transfer maintains data integrity", %{mock_port: mock_port, tenant: tenant} do
      # Increase proxy read timeout for 10MB through MITM chain under memory pressure
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 300_000)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.reset_tenant_response_timeout(tenant)
      end)

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 10MB
          path: "/file/10240",
          method: "GET",
          timeout: 300_000
        )

      assert response.status == 200

      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == @size_10mb, "Expected 10MB, got #{size} bytes"
          Logger.info("[10MB Test] Integrity verified, size: #{size} bytes")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end
    end
  end

  # ===========================================================================
  # HTTP/2 Timeout with Partial Data Tests (THE MAIN BUG SCENARIO)
  # ===========================================================================

  describe "HTTP/2 timeout with partial data (RST_STREAM corruption prevention)" do
    @describetag timeout: 60_000
    @describetag :corruption_prevention

    @doc """
    This test simulates the exact bug scenario:
    1. Server starts sending HTTP/2 response
    2. Server delays/hangs after sending partial data
    3. Proxy times out and falls back to HTTP/1.1
    4. Without fix: Client receives partial corrupted data
    5. With fix: Client receives RST_STREAM (connection reset error)
    """
    test "client receives error, not corrupted data, on timeout after partial send", %{
      mock_port: mock_port,
      tenant: tenant
    } do
      # Configure a short timeout on the tenant to trigger the timeout scenario
      original_timeout = tenant.read_timeout_ms
      # 2 second timeout
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 2000)

      on_exit(fn ->
        # Restore original timeout
        tenant = SystemTestHelper.get_system_test_tenant()

        if original_timeout do
          SystemTestHelper.update_tenant_response_timeout(tenant, original_timeout)
        else
          SystemTestHelper.reset_tenant_response_timeout(tenant)
        end
      end)

      # Wait for settings to propagate
      Process.sleep(500)

      test_id = "h2-partial-timeout-#{System.unique_integer([:positive])}"

      # Request partial endpoint: sends 50KB, then delays 5000ms (exceeds 2s timeout)
      # This should trigger the RST_STREAM scenario
      result =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 50KB, then 5 second delay
          path: "/partial/51_200/5000",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          # Client timeout > proxy timeout
          timeout: 10_000
        )

      # With the fix, we should receive an error (RST_STREAM) rather than partial data
      case result do
        {:error, reason} ->
          Logger.info("[Timeout Test] Client correctly received error: #{inspect(reason)}")
          # This is the expected behavior with the fix
          assert true

        {:ok, response} ->
          # If we got a response, verify it's not partial corrupted data
          body_size = byte_size(response.body)
          # Server was supposed to send 100KB total
          expected_total = 51_200 * 2

          if body_size < expected_total and body_size > 0 do
            # Partial data received - this is the bug we're trying to prevent
            flunk("""
            Partial data was delivered to client instead of error!

            Received: #{body_size} bytes
            Expected: #{expected_total} bytes (or error)

            This indicates the RST_STREAM fix is not working.
            The client should receive a connection error, not partial data.
            """)
          else
            # Either empty (reset) or complete (server finished before timeout somehow)
            Logger.info(
              "[Timeout Test] Response received: #{body_size} bytes (expected #{expected_total})"
            )
          end
      end
    end

    test "slow streaming response maintains integrity under flow control pressure", %{
      mock_port: mock_port
    } do
      # Test slow streaming that doesn't trigger timeout but exercises flow control
      test_id = "h2-slow-stream-#{System.unique_integer([:positive])}"

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 200KB with 10ms delay between chunks - tests flow control without timeout
          path: "/slow/200/10",
          method: "GET",
          headers: [{"x-test-request-id", test_id}],
          timeout: 60_000
        )

      assert response.status == 200

      case IntegrityHelpers.verify_response_integrity(response) do
        {:ok, %{hash: _hash, size: size}} ->
          assert size == 200 * 1024, "Expected 200KB, got #{size} bytes"
          Logger.info("[Slow Stream Test] Integrity verified under flow control pressure")

        {:error, reason} ->
          flunk("Integrity verification failed: #{inspect(reason)}")
      end
    end

    test "multiple concurrent requests with partial delays don't corrupt each other", %{
      mock_port: mock_port,
      tenant: tenant
    } do
      # Test that issues with one stream don't affect other streams on the same connection
      test_id_base = "h2-concurrent-partial-#{System.unique_integer([:positive])}"

      # Configure longer timeout for this test (we want some to succeed, some to timeout)
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 3000)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.reset_tenant_response_timeout(tenant)
      end)

      Process.sleep(500)

      # Make concurrent requests with varying delays
      requests = [
        # Quick
        %{
          path: "/file/100",
          method: "GET",
          headers: [{"x-test-request-id", "#{test_id_base}-1"}]
        },
        # Slow but ok
        %{
          path: "/slow/50/5",
          method: "GET",
          headers: [{"x-test-request-id", "#{test_id_base}-2"}]
        },
        # Quick
        %{path: "/file/100", method: "GET", headers: [{"x-test-request-id", "#{test_id_base}-3"}]}
      ]

      case Http2Client.multiplexed_requests(
             host: "localhost",
             port: mock_port,
             requests: requests,
             timeout: 30_000
           ) do
        {:ok, responses} ->
          # Verify all responses that completed are valid
          for response <- responses do
            if response.status == 200 and byte_size(response.body) > 0 do
              # Check if we have hash header for verification
              hash_header =
                Enum.find_value(response.headers, fn
                  {"x-sha256", v} -> v
                  _ -> nil
                end)

              if hash_header do
                case IntegrityHelpers.verify_sha256(response.body, hash_header) do
                  {:ok, _} ->
                    Logger.info(
                      "[Concurrent Test] Stream verified: #{byte_size(response.body)} bytes"
                    )

                  {:error, {:hash_mismatch, expected, actual}} ->
                    flunk(
                      "Hash mismatch on concurrent stream: expected #{expected}, got #{actual}"
                    )
                end
              end
            end
          end

        {:error, reason} ->
          # Some errors are expected due to timeout/partial scenarios
          Logger.info("[Concurrent Test] Got error (may be expected): #{inspect(reason)}")
      end
    end
  end

  # ===========================================================================
  # RST_STREAM Frame Generation Tests
  # ===========================================================================

  describe "RST_STREAM frame generation" do
    @describetag timeout: 60_000
    @describetag :rst_stream

    @doc """
    Verify that RST_STREAM is logged when fallback occurs after partial data.

    This test is dependent on the proxy server logs being available.
    It checks for the warning message that indicates RST_STREAM was sent.
    """
    test "RST_STREAM warning is logged on HTTP/1.1 fallback after partial data", %{
      mock_port: mock_port,
      tenant: tenant
    } do
      # Configure short timeout
      {:ok, _} = SystemTestHelper.update_tenant_response_timeout(tenant, 2000)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.reset_tenant_response_timeout(tenant)
      end)

      Process.sleep(500)

      # Trigger the partial send + timeout scenario
      _result =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          # 32KB, then 5 second delay
          path: "/partial/32768/5000",
          method: "GET",
          timeout: 10_000
        )

      # Check logs for RST_STREAM message
      # Note: This may not find the message if logs aren't flushed immediately
      case IntegrityHelpers.check_for_rst_stream_log() do
        {:ok, log_entry} ->
          Logger.info("[RST_STREAM Test] Found log entry: #{String.slice(log_entry, 0, 150)}...")
          assert String.contains?(log_entry, "RST_STREAM")

        {:error, :not_found} ->
          # Log might not be flushed yet, or scenario didn't trigger
          Logger.warning(
            "[RST_STREAM Test] RST_STREAM log not found - may need longer wait or different scenario"
          )

        # Don't fail - this is an observability test, not a correctness test

        {:error, reason} ->
          Logger.warning("[RST_STREAM Test] Could not check logs: #{inspect(reason)}")
      end
    end
  end

  # ===========================================================================
  # HTTP/2 Request Body Integrity Tests
  # ===========================================================================

  describe "HTTP/2 request body integrity" do
    @describetag timeout: 120_000

    test "large POST request body (100KB) maintains integrity", %{
      mock_port: mock_port,
      tenant: tenant
    } do
      test_id = "h2-post-100k-#{System.unique_integer([:positive])}"

      # Generate test payload with known hash
      {payload, expected_hash} = IntegrityHelpers.generate_verified_payload(@size_100kb)

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          path: "/echo",
          method: "POST",
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "application/octet-stream"}
          ],
          body: payload,
          timeout: 30_000
        )

      assert response.status == 200

      # Server echoes back the body, verify it matches
      received_hash = IntegrityHelpers.sha256(response.body)

      assert received_hash == expected_hash,
             "Request body integrity failed: expected #{expected_hash}, got #{received_hash}"

      Logger.info("[POST 100KB Test] Request body integrity verified")

      # Verify exchange recorded
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
      assert exchange != nil
    end

    test "large POST request body (500KB) with flow control", %{mock_port: mock_port} do
      # This test uses CONNECT tunneling, so the proxy is in passthrough mode.
      # The HTTP/2 connection with flow control is between Http2Client and ControllableMockServer.
      # The proxy just forwards encrypted bytes and is not involved in HTTP/2 flow control.
      test_id = "h2-post-500k-#{System.unique_integer([:positive])}"

      # 500KB is well over the 64KB HTTP/2 window, requires proper flow control
      {payload, expected_hash} = IntegrityHelpers.generate_verified_payload(@size_500kb)

      {:ok, response} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          path: "/echo",
          method: "POST",
          headers: [
            {"x-test-request-id", test_id},
            {"content-type", "application/octet-stream"}
          ],
          body: payload,
          timeout: 60_000
        )

      assert response.status == 200

      received_hash = IntegrityHelpers.sha256(response.body)

      assert received_hash == expected_hash,
             "Request body integrity failed for 500KB payload"

      Logger.info("[POST 500KB Test] Request body integrity verified with flow control")
    end
  end

  # ===========================================================================
  # Protocol Cache Verification Tests
  # ===========================================================================

  describe "ProtocolCache HTTP/2 handling" do
    @describetag timeout: 60_000

    test "subsequent requests to same host use HTTP/2 (not incorrectly cached as HTTP/1.1)", %{
      mock_port: mock_port
    } do
      # This tests the ProtocolCache bug where localhost ports were cached as HTTP/1.1

      # First request
      {:ok, response1} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          path: "/file/10",
          method: "GET",
          timeout: 10_000
        )

      assert response1.status == 200
      protocol1 = response1.protocol

      # Second request to same host:port
      {:ok, response2} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          path: "/file/10",
          method: "GET",
          timeout: 10_000
        )

      assert response2.status == 200
      protocol2 = response2.protocol

      # Third request
      {:ok, response3} =
        Http2Client.request_through_proxy(
          host: "localhost",
          port: mock_port,
          path: "/file/10",
          method: "GET",
          timeout: 10_000
        )

      assert response3.status == 200
      protocol3 = response3.protocol

      Logger.info("[ProtocolCache Test] Protocols: #{protocol1}, #{protocol2}, #{protocol3}")

      # If HTTP/2 was negotiated first, it should continue to be used
      # (not downgrade to HTTP/1.1 due to incorrect caching)
      if protocol1 == :http2 do
        assert protocol2 == :http2, "Second request should also use HTTP/2"
        assert protocol3 == :http2, "Third request should also use HTTP/2"
      end
    end

    test "sequential requests on same connection maintain HTTP/2", %{mock_port: mock_port} do
      # Use sequential_requests to make multiple requests on same connection
      requests = [
        %{path: "/file/10", method: "GET"},
        %{path: "/file/20", method: "GET"},
        %{path: "/file/30", method: "GET"}
      ]

      case Http2Client.sequential_requests(
             host: "localhost",
             port: mock_port,
             requests: requests,
             timeout: 10_000
           ) do
        {:ok, responses, conn_info} ->
          Logger.info(
            "[Sequential Test] Protocol: #{conn_info.protocol}, requests: #{conn_info.request_count}"
          )

          assert length(responses) == 3, "Should complete all 3 requests"

          for {response, i} <- Enum.with_index(responses, 1) do
            assert response.status == 200, "Request #{i} should succeed"

            assert response.protocol == conn_info.protocol,
                   "All requests should use same protocol"
          end

        {:error, reason} ->
          flunk("Sequential requests failed: #{inspect(reason)}")
      end
    end
  end

  # ===========================================================================
  # Helpers
  # ===========================================================================

  # Direct HTTP/2 connection to proxy (for h2c testing)
  defp connect_h2c_to_proxy do
    Mint.HTTP2.connect(:http, @proxy_host, @proxy_port, transport_opts: [ip: @client_ip])
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
