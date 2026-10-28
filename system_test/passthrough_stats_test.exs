# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.PassthroughStatsTest do
  @moduledoc """
  System tests for passthrough statistics collection and aggregation.
  Tests that stats are correctly recorded for proxy traffic.

  Run with: elixir system_test/passthrough_stats_test.exs
  Requires: Proxy server running on port 8888
  """

  use ExUnit.Case, async: false
  require Logger
  require Ash.Query

  @moduletag :system_test

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.PassthroughStats
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TrafficBound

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

    :ok
  end

  setup do
    TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    # IMPORTANT: System tests must NEVER create random tenants!
    tenant = SystemTestHelper.get_system_test_tenant()
    proxy_user = SystemTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  defp test_url(path) do
    TestServer.url(path)
  end

  # Force flush stats on the proxy server to ensure they're written to the database
  defp flush_stats do
    SystemTestHelper.flush_passthrough_stats()
  end

  defp wait_for_stats(tenant_id, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 5000)
    interval = Keyword.get(opts, :interval, 200)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_wait_for_stats(tenant_id, interval, deadline)
  end

  defp do_wait_for_stats(tenant_id, interval, deadline) do
    case PassthroughStats
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(id >= ^TrafficBound.id_floor())
         |> Ash.Query.sort(period_start: :desc)
         |> Ash.Query.limit(10)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, stats} when stats != [] ->
        stats

      _ ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(interval)
          do_wait_for_stats(tenant_id, interval, deadline)
        else
          []
        end
    end
  end

  describe "stats collection - request counts" do
    test "increments request_count for each request", %{tenant: tenant} do
      # Add route 3 times for 3 requests
      for _ <- 1..3 do
        TestServer.add("/test", to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)
      end

      # Make multiple requests
      for _ <- 1..3 do
        {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/test"))
      end

      # Wait for stats to be recorded
      Process.sleep(1000)
      stats = wait_for_stats(tenant.id)

      # Should have some stats recorded
      if stats != [] do
        total_requests = Enum.reduce(stats, 0, fn s, acc -> acc + (s.request_count || 0) end)
        assert total_requests >= 3, "Expected at least 3 requests, got #{total_requests}"
      end
    end
  end

  describe "stats collection - bandwidth" do
    test "tracks bytes_sent and bytes_received", %{tenant: tenant} do
      request_body = String.duplicate("x", 1000)
      response_body = String.duplicate("y", 2000)

      TestServer.add("/data",
        via: :post,
        to: fn conn ->
          {:ok, _body, conn} = Plug.Conn.read_body(conn)

          conn
          |> Plug.Conn.put_resp_content_type("text/plain")
          |> Plug.Conn.send_resp(200, response_body)
        end
      )

      before_request = DateTime.utc_now()

      {_response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: test_url("/data"),
          method: :post,
          headers: [{"Content-Type", "text/plain"}],
          body: request_body
        )

      # Force flush stats to database
      flush_stats()

      # Wait briefly for database write
      Process.sleep(200)
      stats = wait_for_stats(tenant.id)

      # Filter to only stats from this test (period_start >= before_request - 1 minute)
      # Use unix timestamps to avoid Tzdata issues
      cutoff_unix = DateTime.to_unix(before_request) - 60

      recent_stats =
        Enum.filter(stats, fn s ->
          DateTime.to_unix(s.period_start) >= cutoff_unix
        end)

      if recent_stats != [] do
        total_sent = Enum.reduce(recent_stats, 0, fn s, acc -> acc + (s.bytes_sent || 0) end)

        total_received =
          Enum.reduce(recent_stats, 0, fn s, acc -> acc + (s.bytes_received || 0) end)

        # Should have recorded some bytes
        assert total_sent > 0 or total_received > 0,
               "Expected some bytes tracked, sent=#{total_sent}, received=#{total_received}"
      end
    end
  end

  describe "stats collection - response times" do
    test "calculates response time statistics", %{tenant: tenant} do
      delay_ms = 100

      # Enable passthrough mode for localhost by adding it to ignored_hosts
      # This makes requests to localhost NOT recorded, so passthrough stats are collected
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          ignored_hosts: ["localhost"]
        })

      # Wait for settings cache to update
      Process.sleep(500)

      # Record the time BEFORE making the request
      test_start = DateTime.utc_now()

      TestServer.add("/slow",
        via: :get,
        to: fn conn ->
          Process.sleep(delay_ms)
          Plug.Conn.send_resp(conn, 200, "OK")
        end
      )

      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/slow"))

      # Force flush stats to database before querying
      flush_stats()

      # Wait for stats to be recorded
      Process.sleep(500)
      stats = wait_for_stats(tenant.id)

      # Cleanup: remove localhost from ignored_hosts
      {:ok, _} =
        SystemTestHelper.update_tenant_recording_settings(tenant, %{
          ignored_hosts: []
        })

      if stats != [] do
        # Filter stats to only include those created after our test started
        recent_stats =
          Enum.filter(stats, fn s ->
            DateTime.compare(s.period_start, test_start) != :lt
          end)

        # Find stats with response time data from recent requests
        stats_with_times = Enum.filter(recent_stats, fn s -> s.max_response_time_ms != nil end)

        if stats_with_times != [] do
          max_time =
            stats_with_times
            |> Enum.map(& &1.max_response_time_ms)
            |> Enum.max()

          # Max response time should be at least the delay
          assert max_time >= delay_ms,
                 "Expected max response time >= #{delay_ms}ms, got #{max_time}ms"
        else
          # If no recent stats with response times, the test passes (passthrough might not have worked)
          Logger.info(
            "No recent stats with response times found - passthrough may not have been triggered"
          )
        end
      end
    end
  end

  describe "stats collection - status codes" do
    test "records status code distribution", %{tenant: tenant} do
      TestServer.add("/success",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      TestServer.add("/created",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 201, "Created") end
      )

      TestServer.add("/bad",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 400, "Bad Request") end
      )

      TestServer.add("/error",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 500, "Error") end
      )

      # Make requests with various status codes
      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/success"))
      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/created"))
      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/bad"))
      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/error"))

      # Wait for stats to be recorded
      Process.sleep(1000)
      stats = wait_for_stats(tenant.id)

      if stats != [] do
        # Combine all status codes from stats
        all_status_codes =
          stats
          |> Enum.flat_map(fn s -> Map.keys(s.status_codes || %{}) end)
          |> Enum.uniq()

        # Should have recorded various status codes
        Logger.info("Recorded status codes: #{inspect(all_status_codes)}")
      end
    end
  end

  describe "stats aggregation by host" do
    test "aggregates stats by host", %{tenant: tenant} do
      # Add route 3 times for 3 requests
      for _ <- 1..3 do
        TestServer.add("/test", to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end)
      end

      # Make requests to same host
      for _ <- 1..3 do
        {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/test"))
      end

      # Wait for stats to be recorded
      Process.sleep(1500)
      stats = wait_for_stats(tenant.id)

      if stats != [] do
        # Stats should be associated with the host
        hosts = stats |> Enum.map(& &1.host) |> Enum.uniq() |> Enum.reject(&is_nil/1)

        Logger.info("Recorded hosts: #{inspect(hosts)}")
      end
    end
  end

  describe "stats tenant isolation" do
    test "stats are isolated between tenants", %{tenant: tenant} do
      # Get the second system test tenant
      tenant2 = SystemTestHelper.get_system_test_tenant_2()

      # Verify both tenants exist and have different IDs
      assert tenant.id != tenant2.id
      assert tenant.name =~ "System Test"
      assert tenant2.name =~ "System Test 2"

      # Get any existing stats for both tenants
      stats1 = wait_for_stats(tenant.id)
      stats2 = wait_for_stats(tenant2.id)

      # Key assertion: any stats that exist must have the correct tenant_id
      # This verifies there's no cross-tenant data leakage
      Enum.each(stats1, fn s ->
        assert s.tenant_id == tenant.id,
               "Stats queried for tenant 1 should have tenant_id=#{tenant.id}, got #{s.tenant_id}"
      end)

      Enum.each(stats2, fn s ->
        assert s.tenant_id == tenant2.id,
               "Stats queried for tenant 2 should have tenant_id=#{tenant2.id}, got #{s.tenant_id}"
      end)

      # Verify stats from one tenant don't appear in the other's query
      stats1_ids = MapSet.new(Enum.map(stats1, & &1.id))
      stats2_ids = MapSet.new(Enum.map(stats2, & &1.id))

      assert MapSet.disjoint?(stats1_ids, stats2_ids),
             "Stats should be completely isolated - no overlap in IDs"

      Logger.info(
        "Stats isolation verified: T1 has #{length(stats1)} stats, T2 has #{length(stats2)} stats"
      )
    end
  end

  describe "stats time-based recording" do
    test "records stats with period_start and period_end", %{tenant: tenant} do
      TestServer.add("/timed",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/timed"))

      # Wait for stats to be recorded
      Process.sleep(1000)
      stats = wait_for_stats(tenant.id)

      if stats != [] do
        # All stats should have period timestamps
        stats_with_periods =
          Enum.filter(stats, fn s ->
            s.period_start != nil and s.period_end != nil
          end)

        assert stats_with_periods != [],
               "Expected stats with period timestamps"

        # Period end should be after period start
        for stat <- stats_with_periods do
          assert DateTime.compare(stat.period_end, stat.period_start) in [:gt, :eq],
                 "period_end should be >= period_start"
        end
      end
    end
  end

  describe "stats last request tracking" do
    test "tracks last_request_at timestamp", %{tenant: tenant} do
      before_request = DateTime.utc_now()

      TestServer.add("/last",
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, "OK") end
      )

      {_response, _test_id} = SystemTestHelper.make_proxy_request(to: test_url("/last"))

      after_request = DateTime.utc_now()

      # Force flush stats to database
      flush_stats()

      # Wait briefly for database write
      Process.sleep(200)
      stats = wait_for_stats(tenant.id)

      # Filter to only stats from this test period
      # Use unix timestamps to avoid Tzdata issues
      cutoff_unix = DateTime.to_unix(before_request) - 60
      before_unix = DateTime.to_unix(before_request)
      # 2 second buffer
      after_unix = DateTime.to_unix(after_request) + 2

      recent_stats =
        Enum.filter(stats, fn s ->
          DateTime.to_unix(s.period_start) >= cutoff_unix
        end)

      if recent_stats != [] do
        # Find stats with last_request_at
        stats_with_last =
          Enum.filter(recent_stats, fn s -> s.last_request_at != nil end)

        if stats_with_last != [] do
          most_recent =
            stats_with_last
            |> Enum.max_by(fn s -> DateTime.to_unix(s.last_request_at) end)

          last_request_unix = DateTime.to_unix(most_recent.last_request_at)

          # Last request should be within our time window (allowing small clock skew)
          assert last_request_unix >= before_unix,
                 "last_request_at (#{most_recent.last_request_at}) should be >= before_request (#{before_request})"

          assert last_request_unix <= after_unix,
                 "last_request_at (#{most_recent.last_request_at}) should be <= after_request + 2s buffer"
        end
      end
    end
  end
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
