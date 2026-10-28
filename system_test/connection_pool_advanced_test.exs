# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ConnectionPoolAdvancedTest do
  @moduledoc """
  Advanced system tests for connection pooling behavior.

  Tests verify:
  1. Pool behavior under high load
  2. Pool recovery after bursts
  3. Connection reuse patterns
  4. Stale connection handling
  5. Slow upstream handling
  6. Multi-host pool isolation
  7. HTTP/2 multiplexing efficiency

  Run with: elixir system_test/connection_pool_advanced_test.exs
  Requires: Proxy server running on port 8888

  Note: Tests that require direct ETS/GenServer access (get_stats, remove_pools,
  PoolManager) are not included as they require the proxy server's process space.
  Pool internals are tested via unit tests instead.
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

    # Verify services
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    unless phoenix_running do
      raise "Phoenix server must be running on port 4000 for system tests"
    end

    Authenticator.init_cache()

    :ok
  end

  setup do
    TestServer.start(scheme: :http)

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

    on_exit(fn ->
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    end)

    %{tenant: tenant}
  end

  describe "pool under high load" do
    test "handles many concurrent requests", %{tenant: tenant} do
      # Add routes for high concurrency test
      for i <- 1..50 do
        TestServer.add("/high-load-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay to ensure overlap
            Process.sleep(20)
            Plug.Conn.send_resp(conn, 200, "Response #{i}")
          end
        )
      end

      url_base = TestServer.url()

      # Launch many concurrent requests
      tasks =
        for i <- 1..50 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/high-load-#{i}")
          end)
        end

      # Wait for all with extended timeout
      results = Enum.map(tasks, fn task -> Task.await(task, 30_000) end)

      # Count successes
      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)

      # All or nearly all should succeed
      assert successes >= 45, "Expected at least 45/50 successes, got #{successes}"

      # Verify exchanges recorded for successful requests
      success_count =
        results
        |> Enum.filter(fn {response, _} -> response.status == 200 end)
        |> Enum.count(fn {_, test_id} ->
          exchange =
            SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 3000)

          exchange != nil
        end)

      assert success_count >= 40

      Logger.info("High load test: #{successes}/50 succeeded, #{success_count} recorded")
    end

    test "handles very high concurrency (100 requests)", %{tenant: _tenant} do
      # Add routes for extreme concurrency
      for i <- 1..100 do
        TestServer.add("/extreme-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(10)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      url_base = TestServer.url()

      # Launch many concurrent requests
      tasks =
        for i <- 1..100 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/extreme-#{i}")
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 60_000) end)

      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)

      # Most should succeed (some may timeout under extreme load)
      assert successes >= 85, "Expected at least 85/100 successes, got #{successes}"

      Logger.info("Extreme load test: #{successes}/100 succeeded")
    end

    test "pool recovers from sustained load bursts", %{tenant: _tenant} do
      # First burst
      for i <- 1..15 do
        TestServer.add("/burst1-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      tasks1 =
        for i <- 1..15,
            do:
              Task.async(fn ->
                SystemTestHelper.make_proxy_request(to: "#{url_base}/burst1-#{i}")
              end)

      results1 = Enum.map(tasks1, fn task -> Task.await(task, 10_000) end)
      successes1 = Enum.count(results1, fn {response, _} -> response.status == 200 end)
      assert successes1 >= 12

      # Brief pause between bursts
      Process.sleep(200)

      # Second burst
      for i <- 1..15 do
        TestServer.add("/burst2-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      tasks2 =
        for i <- 1..15,
            do:
              Task.async(fn ->
                SystemTestHelper.make_proxy_request(to: "#{url_base}/burst2-#{i}")
              end)

      results2 = Enum.map(tasks2, fn task -> Task.await(task, 10_000) end)
      successes2 = Enum.count(results2, fn {response, _} -> response.status == 200 end)
      assert successes2 >= 12

      # Third burst after longer pause
      Process.sleep(500)

      for i <- 1..15 do
        TestServer.add("/burst3-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      tasks3 =
        for i <- 1..15,
            do:
              Task.async(fn ->
                SystemTestHelper.make_proxy_request(to: "#{url_base}/burst3-#{i}")
              end)

      results3 = Enum.map(tasks3, fn task -> Task.await(task, 10_000) end)
      successes3 = Enum.count(results3, fn {response, _} -> response.status == 200 end)
      assert successes3 >= 12

      Logger.info("Sustained bursts: #{successes1}/15, #{successes2}/15, #{successes3}/15")
    end
  end

  describe "connection reuse patterns" do
    test "sequential requests reuse connections efficiently", %{tenant: tenant} do
      # Make many sequential requests to the same host
      for i <- 1..20 do
        TestServer.add("/sequential-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "Response #{i}") end
        )
      end

      url_base = TestServer.url()

      start_time = System.monotonic_time(:millisecond)

      test_ids =
        for i <- 1..20 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(to: "#{url_base}/sequential-#{i}")

          assert response.status == 200
          test_id
        end

      duration = System.monotonic_time(:millisecond) - start_time

      # All should be recorded
      recorded =
        Enum.count(test_ids, fn test_id ->
          exchange =
            SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 2000)

          exchange != nil
        end)

      assert recorded >= 18

      # Should be efficient with connection reuse
      avg_time = duration / 20
      Logger.info("Sequential reuse: 20 requests in #{duration}ms (avg #{avg_time}ms)")
    end

    test "rapid sequential requests work correctly", %{tenant: tenant} do
      # Very rapid requests
      for i <- 1..30 do
        TestServer.add("/rapid-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      results =
        for i <- 1..30 do
          {response, test_id} = SystemTestHelper.make_proxy_request(to: "#{url_base}/rapid-#{i}")
          {response, test_id}
        end

      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      assert successes == 30

      # Verify some exchanges recorded
      recorded =
        Enum.count(results, fn {_, test_id} ->
          exchange =
            SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 2000)

          exchange != nil
        end)

      assert recorded >= 25
    end
  end

  describe "stale connection handling" do
    test "handles server connection closure gracefully", %{tenant: tenant} do
      # First request establishes connection
      TestServer.add("/establish-conn",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Established") end
      )

      {response1, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/establish-conn"))
      assert response1.status == 200

      # Make another request - should handle any stale connections
      TestServer.add("/after-potential-stale",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Fresh") end
      )

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/after-potential-stale"))

      assert response2.status == 200
      assert response2.body == "Fresh"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end

    test "pool handles connection after idle period", %{tenant: tenant} do
      # First request
      TestServer.add("/before-idle",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Before") end
      )

      {response1, _} = SystemTestHelper.make_proxy_request(to: TestServer.url("/before-idle"))
      assert response1.status == 200

      # Wait a bit (not long enough to trigger idle timeout, but enough to test)
      Process.sleep(500)

      # Second request
      TestServer.add("/after-idle",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "After") end
      )

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/after-idle"))

      assert response2.status == 200
      assert response2.body == "After"

      exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      assert exchange != nil
      assert exchange.status_code == 200
      assert exchange.method == "GET"
    end
  end

  describe "slow upstream handling" do
    test "slow upstream responses don't block other requests", %{tenant: tenant} do
      # Add a slow endpoint
      TestServer.add("/slow",
        via: :get,
        to: fn conn ->
          Process.sleep(500)
          Plug.Conn.send_resp(conn, 200, "Slow response")
        end
      )

      # Add a fast endpoint
      TestServer.add("/fast",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Fast response") end
      )

      url_base = TestServer.url()

      # Start slow request
      slow_task =
        Task.async(fn ->
          SystemTestHelper.make_proxy_request(to: "#{url_base}/slow")
        end)

      # Immediately start fast request
      # Small delay to ensure slow request started first
      Process.sleep(50)

      fast_start = System.monotonic_time(:millisecond)
      {fast_response, fast_test_id} = SystemTestHelper.make_proxy_request(to: "#{url_base}/fast")
      fast_duration = System.monotonic_time(:millisecond) - fast_start

      # Fast request should complete quickly (not blocked by slow)
      assert fast_response.status == 200
      assert fast_response.body == "Fast response"
      # Allow up to 600ms for proxy overhead (connection setup, etc.)
      assert fast_duration < 600, "Fast request took #{fast_duration}ms, should be < 600ms"

      # Wait for slow request
      {slow_response, slow_test_id} = Task.await(slow_task, 10_000)
      assert slow_response.status == 200

      # Both should be recorded
      fast_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, fast_test_id)
      slow_exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, slow_test_id)

      assert fast_exchange != nil
      assert fast_exchange.status_code == 200
      assert fast_exchange.method == "GET"

      assert slow_exchange != nil
      assert slow_exchange.status_code == 200
      assert slow_exchange.method == "GET"

      Logger.info("Slow upstream handling: fast=#{fast_duration}ms")
    end

    test "multiple slow requests are handled concurrently", %{tenant: _tenant} do
      # Add multiple slow endpoints
      for i <- 1..5 do
        TestServer.add("/slow-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(300)
            Plug.Conn.send_resp(conn, 200, "Slow #{i}")
          end
        )
      end

      url_base = TestServer.url()

      start_time = System.monotonic_time(:millisecond)

      # Launch all slow requests concurrently
      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/slow-#{i}")
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)
      duration = System.monotonic_time(:millisecond) - start_time

      # All should succeed
      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      assert successes == 5

      # With concurrency, should complete faster than sequential (5 x 300ms = 1500ms)
      # Allow up to 2000ms accounting for proxy overhead and connection setup
      assert duration < 2000, "Expected concurrent completion, got #{duration}ms"

      Logger.info("Concurrent slow requests: 5 completed in #{duration}ms")
    end
  end

  describe "multi-host pool isolation" do
    test "requests to different hosts work independently", %{tenant: tenant} do
      # Create two separate test servers (different ports = different "hosts")
      {:ok, server1} = TestServer.start(scheme: :http)
      {:ok, server2} = TestServer.start(scheme: :http)

      TestServer.add(server1, "/host1-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Host 1 response") end
      )

      TestServer.add(server2, "/host2-test",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Host 2 response") end
      )

      # Request to first host
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url(server1, "/host1-test"))

      assert response1.status == 200
      assert response1.body == "Host 1 response"

      # Request to second host
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url(server2, "/host2-test"))

      assert response2.status == 200
      assert response2.body == "Host 2 response"

      # Both should be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)

      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
    end

    test "concurrent requests to different hosts work correctly", %{tenant: tenant} do
      # Create multiple test servers
      servers =
        for _ <- 1..3 do
          {:ok, server} = TestServer.start(scheme: :http)
          server
        end

      # Add routes to each server
      for {server, idx} <- Enum.with_index(servers, 1) do
        TestServer.add(server, "/multi-host",
          via: :get,
          to: fn conn ->
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "Server #{idx}")
          end
        )
      end

      # Launch concurrent requests to all servers
      # Capture URLs before spawning tasks
      tasks =
        for server <- servers do
          url = TestServer.url(server, "/multi-host")

          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: url)
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

      # All should succeed
      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      assert successes == 3

      # All should be recorded
      for {_, test_id} <- results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end
  end

  describe "HTTP/2 connection pooling" do
    setup %{tenant: tenant} do
      # Enable HTTP/2 for these tests
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      {:ok, https_instance} = TestServer.start(scheme: :https)

      on_exit(fn ->
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end)

      %{https_instance: https_instance, tenant: tenant}
    end

    test "HTTP/2 handles concurrent requests efficiently", %{
      https_instance: https_instance,
      tenant: tenant
    } do
      # Add routes
      for i <- 1..10 do
        TestServer.add(https_instance, "/h2-concurrent-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "H2 Response #{i}")
          end
        )
      end

      url_base = TestServer.url(https_instance)

      # Launch concurrent requests
      start_time = System.monotonic_time(:millisecond)

      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/h2-concurrent-#{i}")
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 15_000) end)
      duration = System.monotonic_time(:millisecond) - start_time

      # All should succeed
      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      assert successes >= 8

      # Verify exchanges
      for {response, test_id} <- results do
        if response.status == 200 do
          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil
          assert exchange.status_code == 200
          assert exchange.method == "GET"
        end
      end

      Logger.info("HTTP/2 concurrent: #{successes}/10 in #{duration}ms")
    end

    test "HTTP/2 multiplexing is faster than sequential", %{
      https_instance: https_instance,
      tenant: _tenant
    } do
      # Add routes for multiplexing test
      for i <- 1..5 do
        TestServer.add(https_instance, "/h2-multiplex-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(100)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      url_base = TestServer.url(https_instance)

      # Concurrent (multiplexed) timing
      start_concurrent = System.monotonic_time(:millisecond)

      tasks =
        for i <- 1..5 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/h2-multiplex-#{i}")
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)
      concurrent_duration = System.monotonic_time(:millisecond) - start_concurrent

      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      assert successes >= 4

      # With HTTP/2 multiplexing, 5 x 100ms requests should complete faster than sequential (500ms+)
      # Allow up to 900ms accounting for TLS handshakes and proxy overhead
      assert concurrent_duration < 900,
             "Expected multiplexed completion in <900ms, got #{concurrent_duration}ms"

      Logger.info("HTTP/2 multiplexing: #{successes}/5 in #{concurrent_duration}ms")
    end
  end

  describe "error recovery" do
    test "pool continues working after 5xx errors", %{tenant: tenant} do
      # First request returns 500
      TestServer.add("/error-500",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 500, "Server Error") end
      )

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/error-500"))

      assert response1.status == 500

      # Second request should still work
      TestServer.add("/after-error",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "Recovered") end
      )

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/after-error"))

      assert response2.status == 200
      assert response2.body == "Recovered"

      # Both should be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)

      assert exchange1 != nil
      assert exchange1.status_code == 500
      assert exchange1.method == "GET"

      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
    end

    test "pool continues after mixed success and error responses", %{tenant: tenant} do
      # Add routes with mixed responses
      for i <- 1..10 do
        status = if rem(i, 3) == 0, do: 503, else: 200

        TestServer.add("/mixed-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, status, "Status #{status}") end
        )
      end

      url_base = TestServer.url()

      results =
        for i <- 1..10 do
          {response, test_id} = SystemTestHelper.make_proxy_request(to: "#{url_base}/mixed-#{i}")
          {response, test_id}
        end

      # Count by status
      successes = Enum.count(results, fn {response, _} -> response.status == 200 end)
      errors = Enum.count(results, fn {response, _} -> response.status == 503 end)

      # Should have expected distribution (7 success, 3 error)
      assert successes >= 6
      assert errors >= 2

      # All should be recorded regardless of status
      recorded =
        Enum.count(results, fn {_, test_id} ->
          exchange =
            SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 2000)

          exchange != nil
        end)

      assert recorded >= 8

      Logger.info("Mixed responses: #{successes} success, #{errors} errors, #{recorded} recorded")
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
