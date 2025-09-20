defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorAggregationTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "aggregation logic with tenant boundaries" do
    @describetag :skip
    setup do
      # Start the collector (will fail initially)
      {:ok, pid} = PassthroughStatsCollector.start_link(name: :test_aggregation_collector)

      on_exit(fn ->
        GenServer.stop(pid)
      end)

      {:ok, pid: pid}
    end

    test "aggregates stats per tenant independently", %{pid: _pid} do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Record multiple requests for tenant 1
      for i <- 1..10 do
        PassthroughStatsCollector.record_passthrough_request(tenant1_id, %{
          type: :http,
          host: "api.tenant1.com",
          request_count: 1,
          response_time_ms: i * 10,
          status_code: 200
        })
      end

      # Record multiple requests for tenant 2
      for i <- 1..5 do
        PassthroughStatsCollector.record_passthrough_request(tenant2_id, %{
          type: :http,
          host: "api.tenant2.com",
          request_count: 1,
          response_time_ms: i * 20,
          status_code: 201
        })
      end

      # Get aggregated stats (will fail initially)
      stats1 = PassthroughStatsCollector.get_current_stats(tenant1_id)
      stats2 = PassthroughStatsCollector.get_current_stats(tenant2_id)

      # Verify tenant 1 aggregation
      assert stats1.http.requests == 10
      assert stats1.http.status_codes[200] == 10
      assert stats1.http.hosts["api.tenant1.com"] == 10

      # Verify tenant 2 aggregation
      assert stats2.http.requests == 5
      assert stats2.http.status_codes[201] == 5
      assert stats2.http.hosts["api.tenant2.com"] == 5

      # Verify no cross-contamination
      assert stats1.http.requests != stats2.http.requests
      refute stats1.http.hosts["api.tenant2.com"]
      refute stats2.http.hosts["api.tenant1.com"]
    end

    test "aggregates different passthrough types separately", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record intentional passthrough
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :intentional,
        host: "ignored.com",
        connection_count: 1,
        bytes_sent: 1024,
        bytes_received: 2048
      })

      # Record fallback passthrough
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "failed.com",
        reason: :certificate_generation_failed,
        connection_count: 1
      })

      # Record HTTP passthrough
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :http,
        host: "api.com",
        request_count: 1,
        response_time_ms: 123,
        status_code: 200
      })

      # Get stats (will fail initially)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      # Verify separation by type
      assert stats.intentional.connections == 1
      assert stats.intentional.bytes_sent == 1024
      assert stats.intentional.hosts["ignored.com"] == 1

      assert stats.fallback.count == 1
      assert stats.fallback.reasons[:certificate_generation_failed] == 1
      assert stats.fallback.hosts["failed.com"] == 1

      assert stats.http.requests == 1
      assert stats.http.status_codes[200] == 1
      assert stats.http.hosts["api.com"] == 1
    end

    test "calculates response time statistics correctly", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      response_times = [10, 20, 30, 40, 50]

      for time <- response_times do
        PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
          type: :http,
          host: "api.com",
          request_count: 1,
          response_time_ms: time
        })
      end

      # Get stats (will fail initially)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      # Verify response time calculations
      assert stats.http.min_response_time == 10
      assert stats.http.max_response_time == 50
      assert stats.http.total_response_time == 150
      assert stats.http.requests == 5
      # Average should be 30 (150/5)
    end

    test "tracks fallback reasons with counts", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record various fallback reasons
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "fail1.com",
        reason: :ssl_handshake_failed
      })

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "fail2.com",
        reason: :ssl_handshake_failed
      })

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :fallback,
        host: "fail3.com",
        reason: :certificate_generation_failed
      })

      # Get stats (will fail initially)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      # Verify reason aggregation
      assert stats.fallback.reasons[:ssl_handshake_failed] == 2
      assert stats.fallback.reasons[:certificate_generation_failed] == 1
      assert stats.fallback.count == 3
    end

    test "maintains top hosts by request count", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Generate traffic to different hosts
      hosts = [
        {"popular.com", 50},
        {"moderate.com", 30},
        {"rare.com", 10}
      ]

      for {host, count} <- hosts do
        for _ <- 1..count do
          PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
            type: :http,
            host: host,
            request_count: 1
          })
        end
      end

      # Get stats (will fail initially)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      # Verify host counts
      assert stats.http.hosts["popular.com"] == 50
      assert stats.http.hosts["moderate.com"] == 30
      assert stats.http.hosts["rare.com"] == 10
    end

    test "bandwidth aggregation for tunnels", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # Record multiple tunnel connections
      for i <- 1..10 do
        PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
          type: :intentional,
          host: "tunnel.com",
          connection_count: 1,
          bytes_sent: i * 1024,
          bytes_received: i * 2048
        })
      end

      # Get stats (will fail initially)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      # Verify bandwidth aggregation
      # Sum of 1..10 * 1024 = 55 * 1024
      assert stats.intentional.bytes_sent == 55 * 1024
      # Sum of 1..10 * 2048 = 55 * 2048
      assert stats.intentional.bytes_received == 55 * 2048
      assert stats.intentional.connections == 10
    end
  end
end
