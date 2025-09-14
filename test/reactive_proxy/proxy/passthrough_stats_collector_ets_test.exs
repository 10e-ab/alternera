defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorEtsTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "ETS table management with tenant isolation" do
    setup do
      # Start the collector (will fail initially)
      {:ok, pid} = PassthroughStatsCollector.start_link(name: :test_ets_collector)

      on_exit(fn ->
        GenServer.stop(pid)
        # Clean up ETS table if it exists
        if :ets.whereis(:passthrough_stats) != :undefined do
          :ets.delete(:passthrough_stats)
        end
      end)

      {:ok, pid: pid}
    end

    test "creates ETS table on init", %{pid: _pid} do
      # This will fail initially as implementation doesn't exist
      assert :ets.whereis(:passthrough_stats) != :undefined
    end

    test "ETS keys include tenant_id as first element", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record some data
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :intentional,
        host: "test.com"
      })

      # Check ETS table structure (will fail initially)
      all_keys = :ets.tab2list(:passthrough_stats)

      for {key, _value} <- all_keys do
        {key_tenant_id, _period} = key
        assert key_tenant_id == tenant_id
      end
    end

    test "different tenants have separate ETS entries", %{pid: _pid} do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Record for tenant 1
      PassthroughStatsCollector.record_passthrough_request(tenant1_id, %{
        type: :http,
        host: "tenant1.com",
        request_count: 1
      })

      # Record for tenant 2
      PassthroughStatsCollector.record_passthrough_request(tenant2_id, %{
        type: :http,
        host: "tenant2.com",
        request_count: 1
      })

      # Get stats for each tenant (will fail initially)
      stats1 = PassthroughStatsCollector.get_current_stats(tenant1_id)
      stats2 = PassthroughStatsCollector.get_current_stats(tenant2_id)

      # Verify isolation
      assert stats1 != stats2
      refute stats1.http.hosts["tenant2.com"]
      refute stats2.http.hosts["tenant1.com"]
    end

    test "ETS entries use {tenant_id, period_minute} as key", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "failed.com",
        reason: :ssl_handshake_failed
      })

      # Check key structure (will fail initially)
      case :ets.match(:passthrough_stats, {{tenant_id, :"$1"}, :"$2"}) do
        [] ->
          flunk("No entries found for tenant")

        matches ->
          for [period, _data] <- matches do
            assert is_map(period) or is_tuple(period) or is_integer(period),
                   "Period should be a time representation"
          end
      end
    end

    test "ETS operations are atomic", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Simulate concurrent updates (will fail initially)
      tasks =
        for i <- 1..100 do
          Task.async(fn ->
            PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
              type: :http,
              host: "concurrent.com",
              request_count: 1,
              response_time_ms: i
            })
          end)
        end

      Task.await_many(tasks)

      # Verify data integrity
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)
      assert stats.http.requests == 100
    end

    test "old entries are cleaned up automatically", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # This test would need time manipulation or a cleanup function
      # Will fail initially as implementation doesn't exist

      # Add old entry (somehow mark it as old)
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "old.com",
        # 2 hours ago
        _timestamp: DateTime.add(DateTime.utc_now(), -7200, :second)
      })

      # Trigger cleanup (will fail initially)
      PassthroughStatsCollector.cleanup_old_entries()

      # Verify old entry is gone
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)
      refute stats.http.hosts["old.com"]
    end
  end
end
