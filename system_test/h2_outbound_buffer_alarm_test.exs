# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.H2OutboundBufferAlarmTest do
  @moduledoc """
  Regression test for the H2 outbound pool buffer alarm deadlock.

  ## The Bug

  When an HTTP/1.1 client connects through the proxy to an HTTP/2 upstream
  (e.g. Maven → proxy → Maven Central), data from the H2 upstream is
  buffered in the pool's connection_buffer_size counter. The pool sends
  {:pool_info, pool_pid, ref} to the streaming callback so the proxy can
  send {:data_sent, ...} acknowledgements back as data is forwarded to
  the client, keeping the buffer counter drained.

  Without the fix, {:pool_info, pool_pid, ref} was forwarded to target_pid
  only when inline_mode=true (callback running in the proxy server process).
  For the H1→H2 path the callback runs in the pool's GenServer, so
  inline_mode=false and pool_info was silently discarded. The buffer counter
  accumulated with no acknowledgements, the alarm fired at 16MB, all
  WINDOW_UPDATE frames stopped, the H2 connection stalled, and the proxy
  timed out after 60 seconds.

  ## What This Test Verifies

  - HTTP/1.1 client → proxy → HTTP/2 upstream (h2c)
  - Response body larger than the 16MB buffer alarm threshold (20MB)
  - Request completes within 10 seconds (local loopback should be ~instant)
  - Body is intact and matches expected SHA-256 hash

  Run with:
    ./system_test/run_system_test.sh system_test/h2_outbound_buffer_alarm_test.exs

  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  @moduletag :byte_faithful_incompatible
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  # Must exceed the 16MB buffer alarm threshold (max_connection_buffer_size_bytes)
  @payload_size 20_000_000

  # Maximum acceptable elapsed time in milliseconds.
  # Local loopback should be essentially instant with the fix; 60s stall without it.
  @max_request_ms 10_000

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
    :ok
  end

  describe "H2 outbound buffer alarm" do
    setup do
      # H2-only upstream (no HTTP/1.1 fallback) — proxy must use h2c
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [
            http_1_options: [enabled: false],
            http_2_options: [enabled: true]
          ]
        }
      )

      # Give TestServer time to fully start
      Process.sleep(100)

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      end)

      %{tenant: tenant}
    end

    @tag timeout: 120_000
    test "20MB download through H2 upstream completes without buffer alarm stall", %{
      tenant: tenant
    } do
      payload = String.duplicate("x", @payload_size)
      expected_hash = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      TestServer.add("/large-h2-response",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, payload)
        end
      )

      url = TestServer.url("/large-h2-response")

      Logger.info(
        "[BufferAlarmTest] Starting #{@payload_size}-byte download via H1→H2 proxy path"
      )

      start_ms = System.monotonic_time(:millisecond)

      {response, test_id} = SystemTestHelper.make_proxy_request(to: url)

      elapsed_ms = System.monotonic_time(:millisecond) - start_ms

      Logger.info("[BufferAlarmTest] Download completed in #{elapsed_ms}ms")

      # Status must be 200
      assert response.status == 200,
             "Expected status 200, got #{response.status}"

      # Body must be complete — truncation means the alarm stalled the stream
      actual_size = byte_size(response.body)

      assert actual_size == @payload_size,
             "Expected #{@payload_size} bytes, got #{actual_size}. " <>
               "Truncated body indicates H2 buffer alarm was not cleared (missing {:data_sent} acks)."

      # Body must not be corrupted
      actual_hash = :crypto.hash(:sha256, response.body) |> Base.encode16(case: :lower)

      assert actual_hash == expected_hash,
             "SHA-256 mismatch — body corruption detected"

      # Request must complete well within the proxy's 60s outbound timeout
      assert elapsed_ms < @max_request_ms,
             "Request took #{elapsed_ms}ms (limit #{@max_request_ms}ms). " <>
               "Slow completion indicates H2 buffer alarm stalled the connection."

      # Verify exchange is recorded with protocol info
      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)
      assert exchange != nil, "Exchange should be recorded"
      assert exchange.status_code == 200
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
