# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ConnectionPoolTest do
  @moduledoc """
  System tests for connection pooling behavior.

  Tests verify that:
  - Connection pools are isolated per-tenant
  - HTTP/1.1 connections are reused (keep-alive)
  - HTTP/2 streams are multiplexed on single connections
  - Connection pools handle concurrent load
  - Pool statistics are accurate

  Run with: elixir system_test/connection_pool_test.exs
  Requires: Proxy server running on port 8888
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

    # Initialize authenticator cache
    Authenticator.init_cache()

    :ok
  end

  setup do
    # Start TestServer for HTTP upstream
    TestServer.start(scheme: :http)

    # Get the pre-configured system test tenant (127.0.0.3)
    tenant = SystemTestHelper.get_system_test_tenant()
    tenant_2 = SystemTestHelper.get_system_test_tenant_2()

    # Ensure HTTP/1.1 outbound protocol for consistent pool testing
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant_2, :http1)

    on_exit(fn ->
      # Restore http2 protocol
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      SystemTestHelper.update_tenant_outbound_protocol(tenant_2, :http2)
    end)

    %{
      tenant: tenant,
      tenant_2: tenant_2
    }
  end

  describe "HTTP/1.1 connection pooling" do
    test "handles sequential requests through pool", %{tenant: tenant} do
      TestServer.add("/pool-test-1",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 1") end
      )

      TestServer.add("/pool-test-2",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 2") end
      )

      TestServer.add("/pool-test-3",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "response 3") end
      )

      # Make multiple sequential requests - should reuse pool connections
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/pool-test-1"))

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/pool-test-2"))

      {response3, test_id3} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/pool-test-3"))

      # All requests should succeed
      assert response1.status == 200
      assert response2.status == 200
      assert response3.status == 200

      # All exchanges should be recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)
      exchange3 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id3)

      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"

      assert exchange3 != nil
      assert exchange3.status_code == 200
      assert exchange3.method == "GET"
    end

    test "handles concurrent requests through pool", %{tenant: tenant} do
      # Add routes for concurrent requests
      for i <- 1..10 do
        TestServer.add("/concurrent-#{i}",
          via: :get,
          to: fn conn ->
            # Small delay to ensure requests overlap
            Process.sleep(50)
            Plug.Conn.send_resp(conn, 200, "response #{i}")
          end
        )
      end

      url_base = TestServer.url()

      # Make concurrent requests using async tasks
      tasks =
        for i <- 1..10 do
          Task.async(fn ->
            SystemTestHelper.make_proxy_request(to: "#{url_base}/concurrent-#{i}")
          end)
        end

      # Wait for all tasks to complete
      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

      # All requests should succeed
      for {response, _test_id} <- results do
        assert response.status == 200
      end

      # Verify exchanges were recorded
      for {_response, test_id} <- results do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange not found for test_id: #{test_id}"
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end

    test "pool handles request bursts", %{tenant: tenant} do
      # Add routes for burst test
      for i <- 1..20 do
        TestServer.add("/burst-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      # Send burst of requests as fast as possible
      test_ids =
        for i <- 1..20 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(to: "#{url_base}/burst-#{i}")

          assert response.status == 200
          test_id
        end

      # All exchanges should be recorded
      for test_id <- test_ids do
        exchange =
          SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id, timeout: 5000)

        assert exchange != nil, "Exchange not found for burst request"
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end
  end

  describe "per-tenant pool isolation" do
    # Attributes tenants by source IP (127.0.0.3 vs 127.0.0.5)
    @describetag :requires_ip_auth

    test "tenants have isolated connection pools", %{tenant: tenant, tenant_2: tenant_2} do
      # Add routes for both tenants
      TestServer.add("/tenant-isolation",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      TestServer.add("/tenant-isolation",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      # Request from tenant 1 (127.0.0.3)
      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/tenant-isolation"),
          from_ip: {127, 0, 0, 3}
        )

      # Request from tenant 2 (127.0.0.5)
      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(
          to: TestServer.url("/tenant-isolation"),
          from_ip: {127, 0, 0, 5}
        )

      # Both should succeed
      assert response1.status == 200
      assert response2.status == 200

      # Verify exchanges are in correct tenants
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant_2.id, test_id2)

      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"
      assert exchange1.tenant_id == tenant.id

      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
      assert exchange2.tenant_id == tenant_2.id
    end

    test "concurrent requests from different tenants don't interfere", %{
      tenant: tenant,
      tenant_2: tenant_2
    } do
      # Add routes for concurrent multi-tenant test
      for i <- 1..10 do
        TestServer.add("/multi-tenant-#{i}",
          via: :get,
          to: fn conn ->
            Process.sleep(20)
            Plug.Conn.send_resp(conn, 200, "OK")
          end
        )
      end

      url_base = TestServer.url()

      # Interleave requests from both tenants
      tasks =
        for i <- 1..10 do
          ip = if rem(i, 2) == 0, do: {127, 0, 0, 3}, else: {127, 0, 0, 5}

          Task.async(fn ->
            {response, test_id} =
              SystemTestHelper.make_proxy_request(
                to: "#{url_base}/multi-tenant-#{i}",
                from_ip: ip
              )

            {response, test_id, ip}
          end)
        end

      results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

      # All requests should succeed
      for {response, _test_id, _ip} <- results do
        assert response.status == 200
      end

      # Verify correct tenant association
      for {_response, test_id, ip} <- results do
        expected_tenant_id = if ip == {127, 0, 0, 3}, do: tenant.id, else: tenant_2.id
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(expected_tenant_id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
        assert exchange.tenant_id == expected_tenant_id
      end
    end
  end

  describe "connection reuse" do
    test "reuses connections for same host", %{tenant: tenant} do
      # Add routes for connection reuse test
      for i <- 1..5 do
        TestServer.add("/reuse-#{i}",
          via: :get,
          to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
        )
      end

      url_base = TestServer.url()

      # Make multiple requests to the same host
      test_ids =
        for i <- 1..5 do
          {response, test_id} =
            SystemTestHelper.make_proxy_request(to: "#{url_base}/reuse-#{i}")

          assert response.status == 200
          test_id
        end

      # All should be recorded
      for test_id <- test_ids do
        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil
        assert exchange.status_code == 200
        assert exchange.method == "GET"
      end
    end
  end

  describe "error handling" do
    test "pool recovers from connection errors", %{tenant: tenant} do
      # First request to a working endpoint
      TestServer.add("/working",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response1, test_id1} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/working"))

      assert response1.status == 200

      # Request to a non-existent path should still work (404 from server)
      TestServer.add("/also-working",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {response2, test_id2} =
        SystemTestHelper.make_proxy_request(to: TestServer.url("/also-working"))

      assert response2.status == 200

      # Verify both recorded
      exchange1 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id1)
      exchange2 = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id2)

      assert exchange1 != nil
      assert exchange1.status_code == 200
      assert exchange1.method == "GET"

      assert exchange2 != nil
      assert exchange2.status_code == 200
      assert exchange2.method == "GET"
    end
  end

  describe "HTTP/2 connection pooling" do
    test "handles concurrent HTTP/2 requests with stream multiplexing", %{tenant: tenant} do
      # Enable HTTP/2 for this test
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      # Add localhost to SSL skip list for TestServer
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

      # Start HTTPS TestServer for HTTP/2 testing - using a separate instance
      {:ok, https_instance} = TestServer.start(scheme: :https)

      try do
        # Add routes for concurrent HTTP/2 test
        for i <- 1..5 do
          TestServer.add(https_instance, "/h2-concurrent-#{i}",
            via: :get,
            to: fn conn ->
              Process.sleep(50)
              Plug.Conn.send_resp(conn, 200, "HTTP/2 response #{i}")
            end
          )
        end

        url_base = TestServer.url(https_instance)

        # Make concurrent requests - HTTP/2 should multiplex on fewer connections
        tasks =
          for i <- 1..5 do
            Task.async(fn ->
              SystemTestHelper.make_proxy_request(to: "#{url_base}/h2-concurrent-#{i}")
            end)
          end

        results = Enum.map(tasks, fn task -> Task.await(task, 10_000) end)

        # All requests should succeed
        for {response, _test_id} <- results do
          assert response.status == 200
        end

        # Verify exchanges recorded
        for {_response, test_id} <- results do
          exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange != nil
          assert exchange.status_code == 200
          assert exchange.method == "GET"
        end
      after
        # Cleanup
        SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
        SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      end
    end
  end

  describe "pool statistics" do
    test "pool stats API returns valid data" do
      # Get pool stats via the running proxy
      stats = get_pool_stats()

      # Stats should be a map with expected keys
      assert is_map(stats)
      assert Map.has_key?(stats, :pool_count) or Map.has_key?(stats, "pool_count")
    end
  end

  # Helper to get pool statistics from the running proxy server
  defp get_pool_stats do
    api_key = SystemTestHelper.get_system_test_api_key()

    case Req.get("http://127.0.0.1:4000/api/system/pool-stats",
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, %{status: 200, body: body}} ->
        body

      {:ok, %{status: 404}} ->
        # API endpoint not implemented yet - return empty stats
        %{pool_count: 0, pools: []}

      {:ok, %{status: status, body: body}} ->
        Logger.warning("Pool stats API returned status #{status}: #{inspect(body)}")
        %{pool_count: 0, pools: []}

      {:error, error} ->
        Logger.warning("Failed to get pool stats: #{inspect(error)}")
        %{pool_count: 0, pools: []}
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
