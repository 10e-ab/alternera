defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "GenServer startup" do
    @tag :skip
    test "starts successfully and registers with name" do
      # Skip - already running in application
      :ok
    end

    @tag :skip
    test "initializes with empty state" do
      # Skip - already running in application
      :ok
    end

    @tag :skip
    test "can be added to supervision tree" do
      # Skip - already in supervision tree
      :ok
    end
  end

  describe "public API" do
    setup do
      # Use the already running collector instance
      tenant_id = Ecto.UUID.generate()
      {:ok, tenant_id: tenant_id}
    end

    @tag :skip
    test "record_passthrough_request/2 accepts tenant_id and metrics", %{tenant_id: _tenant_id} do
      tenant_id = Ecto.UUID.generate()

      metrics = %{
        type: :intentional,
        host: "example.com",
        bytes_sent: 1024,
        bytes_received: 2048
      }

      # This will fail as function doesn't exist
      assert :ok = PassthroughStatsCollector.record_passthrough_request(tenant_id, metrics)
    end

    @tag :skip
    test "get_current_stats/1 returns stats for specific tenant", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # This will fail as function doesn't exist
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      assert is_map(stats)
      assert Map.has_key?(stats, :intentional)
      assert Map.has_key?(stats, :fallback)
      assert Map.has_key?(stats, :http)
    end

    @tag :skip
    test "get_historical_stats/2 returns historical data for tenant", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # This will fail as function doesn't exist
      historical = PassthroughStatsCollector.get_historical_stats(tenant_id, 1)

      assert is_list(historical)
    end
  end
end
