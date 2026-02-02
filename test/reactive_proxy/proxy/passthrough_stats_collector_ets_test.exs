defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorEtsTest do
  # Uses unique tenant IDs per test, safe for parallel execution
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "ETS table management with tenant isolation" do
    setup do
      # Tests use unique tenant IDs so no cleanup needed
      # Each test is isolated by its unique tenant_id
      {:ok, []}
    end

    test "creates ETS table on init" do
      # This will fail initially as implementation doesn't exist
      assert :ets.whereis(:passthrough_stats) != :undefined
    end

    test "ETS keys include tenant_id as first element" do
      tenant_id = Ecto.UUID.generate()

      # Record some data
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "test.com"
      })

      # Give time for async processing
      Process.sleep(10)

      # Check ETS table structure - filter for this tenant's entries
      all_entries = :ets.tab2list(:passthrough_stats)

      tenant_entries =
        Enum.filter(all_entries, fn {{tid, _period}, _data} ->
          tid == tenant_id
        end)

      # Verify we have entries for this tenant
      assert length(tenant_entries) > 0, "Should have entries for this tenant"

      # Verify all this tenant's entries have the correct tenant_id as first key element
      for {{key_tenant_id, _period}, _value} <- tenant_entries do
        assert key_tenant_id == tenant_id
      end
    end

    test "different tenants have separate ETS entries" do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Record for tenant 1
      PassthroughStatsCollector.record_passthrough_request(tenant1_id, %{
        type: :http_passthrough,
        host: "tenant1.com",
        request_count: 1
      })

      # Record for tenant 2
      PassthroughStatsCollector.record_passthrough_request(tenant2_id, %{
        type: :http_passthrough,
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

    test "ETS entries use {tenant_id, period_minute} as key" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_fallback,
        host: "failed.com",
        reason: :ssl_handshake_failed
      })

      # Give time for async processing
      Process.sleep(10)

      # Check key structure - get all entries and filter by tenant
      all_entries = :ets.tab2list(:passthrough_stats)

      tenant_entries =
        Enum.filter(all_entries, fn {{tid, _period}, _data} ->
          tid == tenant_id
        end)

      if tenant_entries == [] do
        flunk("No entries found for tenant")
      else
        for {{_tid, period}, _data} <- tenant_entries do
          assert %DateTime{} = period,
                 "Period should be a DateTime"
        end
      end
    end

    test "ETS operations are atomic" do
      tenant_id = Ecto.UUID.generate()

      # Simulate concurrent updates (will fail initially)
      tasks =
        for i <- 1..100 do
          Task.async(fn ->
            PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
              type: :http_passthrough,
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

    @tag :skip
    test "old entries are cleaned up automatically" do
      tenant_id = Ecto.UUID.generate()

      # This test would need time manipulation or a cleanup function
      # Will fail initially as implementation doesn't exist

      # Add old entry (somehow mark it as old)
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http_passthrough,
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
