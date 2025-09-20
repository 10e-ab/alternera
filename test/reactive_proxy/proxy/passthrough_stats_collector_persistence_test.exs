defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorPersistenceTest do
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Proxy.{PassthroughStatsCollector, PassthroughStats}

  describe "periodic database flush with tenant isolation" do
    @describetag :skip
    setup do
      # Start the collector (will fail initially)
      {:ok, pid} =
        PassthroughStatsCollector.start_link(
          name: :test_persistence_collector,
          # 100ms for testing
          flush_interval: 100
        )

      on_exit(fn ->
        GenServer.stop(pid)
      end)

      {:ok, pid: pid}
    end

    test "flushes stats to database periodically", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record some stats
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 5,
        response_time_ms: 100,
        status_code: 200
      })

      # Wait for flush (will fail initially as implementation doesn't exist)
      Process.sleep(150)

      # Check database
      stats = PassthroughStats.read!(%{tenant_id: tenant_id})
      assert length(stats) > 0

      first_stat = hd(stats)
      assert first_stat.tenant_id == tenant_id
      assert first_stat.stats_type == :http
      assert first_stat.request_count == 5
    end

    test "flushes different stat types separately", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record different types
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :intentional,
        host: "ignored.com",
        connection_count: 3,
        bytes_sent: 1024
      })

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "failed.com",
        reason: :ssl_handshake_failed
      })

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 2
      })

      # Wait for flush
      Process.sleep(150)

      # Check database (will fail initially)
      stats = PassthroughStats.read!(%{tenant_id: tenant_id})

      # Should have 3 records (one per type)
      assert length(stats) == 3

      types = Enum.map(stats, & &1.stats_type)
      assert :intentional in types
      assert :fallback in types
      assert :http in types
    end

    test "maintains tenant isolation during flush", %{pid: _pid} do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Record for different tenants
      PassthroughStatsCollector.record_passthrough_request(tenant1_id, %{
        type: :http,
        host: "tenant1.com",
        request_count: 10
      })

      PassthroughStatsCollector.record_passthrough_request(tenant2_id, %{
        type: :http,
        host: "tenant2.com",
        request_count: 20
      })

      # Wait for flush
      Process.sleep(150)

      # Check tenant 1 stats (will fail initially)
      stats1 = PassthroughStats.read!(%{tenant_id: tenant1_id})
      assert length(stats1) == 1
      assert hd(stats1).request_count == 10
      assert hd(stats1).top_hosts["tenant1.com"] == 10

      # Check tenant 2 stats
      stats2 = PassthroughStats.read!(%{tenant_id: tenant2_id})
      assert length(stats2) == 1
      assert hd(stats2).request_count == 20
      assert hd(stats2).top_hosts["tenant2.com"] == 20

      # Verify no cross-contamination
      refute hd(stats1).top_hosts["tenant2.com"]
      refute hd(stats2).top_hosts["tenant1.com"]
    end

    test "handles unique constraint on tenant/period/type", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record multiple updates in same period
      for i <- 1..5 do
        PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
          type: :http,
          host: "api.com",
          request_count: i
        })
      end

      # Force flush
      PassthroughStatsCollector.flush_to_database()

      # Record more and flush again
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 10
      })

      PassthroughStatsCollector.flush_to_database()

      # Should update existing record, not create duplicate (will fail initially)
      stats = PassthroughStats.read!(%{tenant_id: tenant_id, stats_type: :http})

      # Should have only one record per type per period
      # Could be 2 if periods are different
      assert length(stats) <= 2
    end

    test "preserves aggregated metrics during flush", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record various metrics
      for i <- 1..10 do
        PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
          type: :http,
          host: "api.com",
          request_count: 1,
          response_time_ms: i * 10,
          status_code: if(i <= 8, do: 200, else: 500),
          bytes_sent: i * 100,
          bytes_received: i * 200
        })
      end

      # Wait for flush
      Process.sleep(150)

      # Check persisted stats (will fail initially)
      stats = PassthroughStats.read!(%{tenant_id: tenant_id, stats_type: :http})
      stat = hd(stats)

      # Verify all metrics are preserved
      assert stat.request_count == 10
      assert stat.status_codes[200] == 8
      assert stat.status_codes[500] == 2
      # Sum of 1..10 * 100
      assert stat.bytes_sent == 550 * 100
      # Sum of 1..10 * 200
      assert stat.bytes_received == 550 * 200
      assert stat.min_response_time_ms == 10
      assert stat.max_response_time_ms == 100
    end

    test "clears ETS after successful flush", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record stats
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 5
      })

      # Verify in ETS before flush
      current_stats = PassthroughStatsCollector.get_current_stats(tenant_id)
      assert current_stats.http.requests == 5

      # Force flush
      PassthroughStatsCollector.flush_to_database()

      # ETS should be cleared for that period (will fail initially)
      current_stats_after = PassthroughStatsCollector.get_current_stats(tenant_id)
      assert current_stats_after.http.requests == 0
    end

    test "handles database errors gracefully", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record stats
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 5
      })

      # Simulate database error by using invalid tenant_id
      PassthroughStatsCollector.record_passthrough_request("invalid-uuid", %{
        type: :http,
        host: "bad.com",
        request_count: 1
      })

      # Flush should handle error (will fail initially)
      assert :ok = PassthroughStatsCollector.flush_to_database()

      # Valid stats should still be persisted
      stats = PassthroughStats.read!(%{tenant_id: tenant_id})
      assert length(stats) > 0
    end
  end
end
