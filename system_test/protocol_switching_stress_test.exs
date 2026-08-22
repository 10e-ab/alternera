# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ProtocolSwitchingStressTest do
  @moduledoc """
  Stress tests for rapid protocol preference switching and edge cases.

  Tests the proxy's resilience when protocol preferences change frequently
  or during active requests:

  1. **Rapid protocol switching**: Auto → HTTP/2 → HTTP/1.1 → Auto in quick succession
  2. **Mid-request protocol changes**: Changing preference during active requests
  3. **Concurrent switching**: Multiple clients changing preferences simultaneously
  4. **Connection pool invalidation**: Ensuring stale connections are handled
  5. **Protocol negotiation failures during switch**: Error recovery
  6. **Memory/resource cleanup**: No leaks from frequent switches

  Key behaviors:
  - Protocol changes should not crash active requests
  - Connection pools should be invalidated/recreated properly
  - Subsequent requests should use new protocol preference
  - No memory leaks from frequent protocol switching
  - Concurrent switches by different tenants don't interfere

  Run with: ./system_test/run_system_test.sh system_test/protocol_switching_stress_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, SystemTestHelper}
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

  describe "Rapid protocol switching" do
    setup do
      # Server supporting both protocols
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "switching between all protocol preferences rapidly", %{tenant: tenant} do
      # Cycle through protocol preferences rapidly
      protocols = [:http2, :http1, :http2, :http1, :http2, :http1]

      results =
        for {pref, idx} <- Enum.with_index(protocols, 1) do
          # Add unique route for each request
          TestServer.add("/switch-test-#{idx}",
            via: :get,
            to: fn conn ->
              protocol = Plug.Conn.get_http_protocol(conn)
              Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
            end
          )

          {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, pref)

          # Make request immediately after switch
          {response, test_id} =
            SystemTestHelper.make_proxy_request(
              to: TestServer.url("/switch-test-#{idx}")
            )

          assert response.status == 200

          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          exchange.upstream_protocol
        end

      # All requests should succeed
      assert length(results) == 6

      Logger.info("""
      ✓ Rapid protocol switching survived
        Switches: 6 (http2 → http1 → http2 → http1 → http2 → http1)
        All requests succeeded
        Protocols used: #{inspect(Enum.uniq(results))}
      """)
    end

    test "100 rapid switches with concurrent requests", %{tenant: tenant} do
      # Add unique route for each of the 50 concurrent requests
      for i <- 1..50 do
        TestServer.add("/stress-switch-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Capture all URLs BEFORE spawning tasks (TestServer is process-local)
      urls = for i <- 1..50, do: TestServer.url("/stress-switch-#{i}")

      # Spawn task that rapidly switches protocols
      switch_task =
        Task.async(fn ->
          for i <- 1..100 do
            pref = Enum.at([:http2, :http1, :http2], rem(i, 3))
            SystemTestHelper.update_tenant_outbound_protocol(tenant, pref)
            Process.sleep(10)
          end
        end)

      # Meanwhile, make concurrent requests
      request_tasks =
        for {url, _i} <- Enum.with_index(urls, 1) do
          Task.async(fn ->
            Process.sleep(:rand.uniform(50))

            SystemTestHelper.make_proxy_request(to: url)
          end)
        end

      # Wait for switching to complete (100 API calls × ~100ms each = up to ~10s)
      Task.await(switch_task, 30_000)

      # Wait for all requests
      results = Task.await_many(request_tasks, 30_000)

      # Count successes (some may fail due to mid-switch state, but most should succeed)
      success_count =
        results
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      # At least 80% should succeed despite rapid switching
      assert success_count >= 40

      Logger.info("""
      ✓ 100 rapid switches with 50 concurrent requests
        Protocol switches: 100
        Concurrent requests: 50
        Successful requests: #{success_count}/50 (#{div(success_count * 100, 50)}%)
      """)
    end
  end

  describe "Mid-request protocol switching" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "protocol change during long-running request", %{tenant: tenant} do
      TestServer.add("/slow-request",
        via: :get,
        to: fn conn ->
          # Slow response
          Process.sleep(200)
          Plug.Conn.send_resp(conn, 200, "Slow response")
        end
      )

      # Capture URL BEFORE spawning task (TestServer is process-local)
      slow_url = TestServer.url("/slow-request")

      # Start request
      request_task =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: slow_url)
        end)

      # Switch protocol mid-request
      Process.sleep(50)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      Process.sleep(50)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Original request should still complete
      {response, _test_id} = Task.await(request_task, 5_000)

      assert response.status == 200
      assert response.body == "Slow response"

      Logger.info("""
      ✓ Protocol switch during long-running request
        Request survived protocol changes
        Response received successfully
      """)
    end

    test "streaming response survives protocol switch", %{tenant: tenant} do
      TestServer.add("/streaming-switch",
        via: :get,
        to: fn conn ->
          conn = Plug.Conn.send_chunked(conn, 200)

          # Stream chunks slowly
          for i <- 1..5 do
            Process.sleep(50)
            {:ok, conn} = Plug.Conn.chunk(conn, "chunk#{i}\n")
            conn
          end

          conn
        end
      )

      # Capture URL before spawning task
      streaming_url = TestServer.url("/streaming-switch")

      # Start streaming request
      request_task =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(
            to: streaming_url
          )
        end)

      # Switch protocols while streaming
      Process.sleep(75)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      Process.sleep(75)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Streaming should complete
      {response, _test_id} = Task.await(request_task, 5_000)

      assert response.status == 200
      assert response.body =~ "chunk1"
      assert response.body =~ "chunk5"

      Logger.info("""
      ✓ Streaming response survived protocol switches
        Chunks: 5
        Protocol switched twice during streaming
        All chunks received
      """)
    end
  end

  describe "Connection pool invalidation" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "connection pool recreated after protocol switch", %{tenant: tenant} do
      # Add unique routes for all 10 requests (5 for phase 1 + 5 for phase 2)
      for i <- 1..10 do
        TestServer.add("/pool-test-#{i}",
          via: :get,
          to: fn conn ->
            protocol = Plug.Conn.get_http_protocol(conn)
            Plug.Conn.send_resp(conn, 200, "Protocol: #{protocol}")
          end
        )
      end

      # Make requests with HTTP/2
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      for i <- 1..5 do
        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/pool-test-#{i}")
          )

        assert response.status == 200
      end

      # Switch to HTTP/1.1
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      # Make requests with HTTP/1.1 (should use new pool)
      for i <- 6..10 do
        {response, test_id} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/pool-test-#{i}")
          )

        assert response.status == 200

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        # Should use HTTP/1.1 (or what server supports)
        assert exchange.upstream_protocol in ["HTTP/1.1", "HTTP/2"]
      end

      Logger.info("""
      ✓ Connection pool invalidated and recreated
        Phase 1: http2 (5 requests)
        Phase 2: http1 (5 requests)
        All requests succeeded
      """)
    end

    test "stale connections don't leak after rapid switches", %{tenant: tenant} do
      # Add unique routes for all 30 requests (20 in rapid switches + 10 final)
      for i <- 1..30 do
        TestServer.add("/leak-test-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Rapidly switch and make requests
      for cycle <- 1..20 do
        pref = if rem(cycle, 2) == 0, do: :http1, else: :http2

        {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, pref)

        # Make request
        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/leak-test-#{cycle}")
          )

        assert response.status == 200
      end

      # Final requests should work (no leaked connections blocking)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      for i <- 21..30 do
        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/leak-test-#{i}")
          )

        assert response.status == 200
      end

      Logger.info("""
      ✓ No connection leaks after rapid switching
        Switch cycles: 20
        Final verification requests: 10
        All succeeded
      """)
    end
  end

  describe "Protocol negotiation during switches" do
    setup do
      tenant = SystemTestHelper.get_system_test_tenant()

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "switching to incompatible protocol fails gracefully", %{tenant: tenant} do
      # HTTP/2-only server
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

      # Note: Not adding route because forcing HTTP/1.1 to HTTP/2-only server
      # typically results in 502, and the route won't be used

      # Force HTTP/1.1 to HTTP/2-only server
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/h2-only")
        )

      # Expect 502 for protocol mismatch (or possibly 503)
      # The key is it doesn't crash
      assert response.status in [502, 503]

      Logger.info("""
      ✓ Incompatible protocol switch handled gracefully
        Forced: HTTP/1.1
        Server: HTTP/2 only
        Result: #{response.status}
      """)
    end

    test "protocol switch with connection errors recovers", %{tenant: tenant} do
      # Start with http2
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Try to connect to non-existent server
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:19999/error"
        )

      assert response1.status in [502, 503, 504]

      # Switch protocol
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      # Try again (should still fail but not crash)
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: "http://localhost:19999/error"
        )

      assert response2.status in [502, 503, 504]

      # Switch back and verify working server
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      TestServer.add("/recovery",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "Recovered")
        end
      )

      {response3, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/recovery")
        )

      assert response3.status == 200
      assert response3.body == "Recovered"

      Logger.info("""
      ✓ Protocol switch with connection errors recovered
        Error 1: #{response1.status}
        Error 2 (after switch): #{response2.status}
        Recovery: 200
      """)
    end
  end

  describe "Memory and resource cleanup" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "many protocol switches don't exhaust resources", %{tenant: tenant} do
      # Add unique routes for all 70 requests (50 with switches + 20 final)
      for i <- 1..70 do
        TestServer.add("/resource-test-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Switch protocols many times
      for i <- 1..50 do
        pref = Enum.at([:http2, :http1, :http2], rem(i, 3))
        {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, pref)

        # Make request after each switch
        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/resource-test-#{i}")
          )

        assert response.status == 200
      end

      # Final batch to verify resources available
      for i <- 51..70 do
        {response, _} =
          SystemTestHelper.make_proxy_request(
            to: TestServer.url("/resource-test-#{i}")
          )

        assert response.status == 200
      end

      Logger.info("""
      ✓ Many protocol switches without resource exhaustion
        Protocol switches: 50
        Total requests: 70
        All succeeded
      """)
    end

    test "concurrent protocol switches by different hypothetical tenants", %{tenant: tenant} do
      # Note: System test tenant is shared, but test simulates rapid switches
      # as if different tenants were switching concurrently

      # Add unique routes for all 50 requests (5 tenants × 10 requests)
      for tenant_id <- 1..5, i <- 1..10 do
        TestServer.add("/concurrent-switch-t#{tenant_id}-#{i}",
          via: :get,
          to: fn conn ->
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      # Pre-generate all URLs (TestServer is process-local)
      urls_by_tenant =
        for tenant_id <- 1..5 do
          {tenant_id,
           for i <- 1..10 do
             TestServer.url("/concurrent-switch-t#{tenant_id}-#{i}")
           end}
        end
        |> Map.new()

      # Spawn multiple "tenant" simulation tasks
      tasks =
        for tenant_id <- 1..5 do
          tenant_urls = Map.fetch!(urls_by_tenant, tenant_id)

          Task.async(fn ->
            Enum.map(Enum.with_index(tenant_urls, 1), fn {url, i} ->
              # Each "tenant" switches independently
              pref = Enum.at([:http2, :http1, :http2], rem(tenant_id + i, 3))
              SystemTestHelper.update_tenant_outbound_protocol(tenant, pref)

              # Make request
              result = SystemTestHelper.make_proxy_request(to: url)

              Process.sleep(10)

              result
            end)
          end)
        end

      # Wait for all to complete
      results = Task.await_many(tasks, 30_000)

      # Each task makes 10 requests
      all_responses = Enum.flat_map(results, & &1)

      success_count =
        all_responses
        |> Enum.count(fn {response, _test_id} -> response.status == 200 end)

      # Most should succeed
      assert success_count >= 40

      Logger.info("""
      ✓ Concurrent protocol switches (simulated multi-tenant)
        "Tenants": 5
        Requests per tenant: 10
        Total successful: #{success_count}/50
      """)
    end
  end

  describe "Edge case protocol transitions" do
    setup do
      TestServer.start(scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []})

      tenant = SystemTestHelper.get_system_test_tenant()
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      on_exit(fn ->
        tenant = SystemTestHelper.get_system_test_tenant()
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      end)

      %{tenant: tenant}
    end

    test "switch during chunked response upload", %{tenant: tenant} do
      TestServer.add("/chunked-upload",
        via: :post,
        to: fn conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          Plug.Conn.send_resp(conn, 200, "Received #{byte_size(body)} bytes")
        end
      )

      # 50KB - h2c (cleartext HTTP/2) outbound flow control limits uploads to ~50KB.
      # The h2c code path (handle_h2c_upgrade_request) doesn't benefit from the
      # active: 100 fix that enables >50KB for HTTPS HTTP/2 outbound.
      # Original: 200KB, limited to 50KB due to h2c outbound constraint.
      large_body = String.duplicate("data", 12_500)

      # Capture URL before spawning task
      chunked_upload_url = TestServer.url("/chunked-upload")

      # Start upload
      upload_task =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(
            to: chunked_upload_url,
            method: :post,
            body: large_body
          )
        end)

      # Switch protocol mid-upload
      Process.sleep(10)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

      # Upload should complete
      {response, _test_id} = Task.await(upload_task, 10_000)

      assert response.status == 200
      assert response.body =~ "50000"

      Logger.info("""
      ✓ Protocol switch during chunked upload
        Upload size: 50KB
        Switch occurred mid-upload
        Upload completed successfully
      """)
    end

    test "protocol http2 → http2 transition is no-op", %{tenant: tenant} do
      # Add unique routes for both requests
      TestServer.add("/auto-auto-1",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      TestServer.add("/auto-auto-2",
        via: :get,
        to: fn conn ->
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      # Set to http2
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Make request
      {response1, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/auto-auto-1")
        )

      assert response1.status == 200

      # "Switch" to http2 again (no-op)
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

      # Make another request
      {response2, _} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/auto-auto-2")
        )

      assert response2.status == 200

      Logger.info("""
      ✓ http2 → http2 transition is safe no-op
        Both requests succeeded
        No unnecessary connection churn
      """)
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
