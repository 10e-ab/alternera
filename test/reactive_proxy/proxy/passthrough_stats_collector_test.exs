defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "public API" do
    setup do
      # Use the already running collector instance
      tenant_id = Ecto.UUID.generate()
      {:ok, tenant_id: tenant_id}
    end

    test "record_passthrough_request/2 accepts tenant_id and metrics", %{tenant_id: _tenant_id} do
      tenant_id = Ecto.UUID.generate()

      metrics = %{
        type: :https_passthrough,
        host: "example.com",
        bytes_sent: 1024,
        bytes_received: 2048
      }

      assert :ok = PassthroughStatsCollector.record_passthrough_request(tenant_id, metrics)
    end

    test "get_current_stats/1 returns stats for specific tenant" do
      tenant_id = Ecto.UUID.generate()

      # First record some data
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "test.com",
        bytes_sent: 100,
        bytes_received: 200
      })

      # GenServer.call guarantees the preceding cast has been processed first (mailbox ordering)
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      assert is_map(stats)
      assert Map.has_key?(stats, :intentional)
      assert Map.has_key?(stats, :fallback)
      assert Map.has_key?(stats, :http)
    end

    test "get_historical_stats/2 returns historical data for tenant" do
      tenant_id = Ecto.UUID.generate()

      historical = PassthroughStatsCollector.get_historical_stats(tenant_id, 1)

      assert is_list(historical)
    end

    # A paused monitor freezes the host list at the pause anchor; the summary
    # cards above it read from here and have to be cut off at the same instant,
    # or the tab shows totals that include traffic the table below excludes.
    test "get_stats_for_time_range/3 ends the window at :until" do
      tenant_id = Ecto.UUID.generate()

      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: "example.com",
        bytes_sent: 1024,
        bytes_received: 2048
      })

      # Anchored an hour ago: traffic recorded just now falls outside the window
      frozen =
        PassthroughStatsCollector.get_stats_for_time_range(tenant_id, 60,
          until: DateTime.add(DateTime.utc_now(), -1, :hour)
        )

      live = PassthroughStatsCollector.get_stats_for_time_range(tenant_id, 60)

      assert live.intentional.connections > 0
      assert frozen.intentional.connections == 0
    end
  end
end
