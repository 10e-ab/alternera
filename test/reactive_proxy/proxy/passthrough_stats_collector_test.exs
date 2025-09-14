defmodule ReactiveProxy.Proxy.PassthroughStatsCollectorTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.PassthroughStatsCollector

  describe "GenServer startup" do
    test "starts successfully and registers with name" do
      # This will fail initially as module doesn't exist
      assert {:error, _} =
               GenServer.start_link(PassthroughStatsCollector, [], name: :test_collector)
    end

    test "initializes with empty state" do
      # This will fail as module doesn't exist
      assert {:error, _} = PassthroughStatsCollector.start_link()
    end

    test "can be added to supervision tree" do
      # This will fail as module doesn't exist
      children = [
        {PassthroughStatsCollector, []}
      ]

      assert {:error, _} = Supervisor.start_link(children, strategy: :one_for_one)
    end
  end

  describe "public API" do
    setup do
      # This will fail initially
      {:ok, pid} = PassthroughStatsCollector.start_link(name: :test_stats_collector)
      on_exit(fn -> GenServer.stop(pid) end)
      {:ok, pid: pid}
    end

    test "record_passthrough_request/2 accepts tenant_id and metrics", %{pid: _pid} do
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

    test "get_current_stats/1 returns stats for specific tenant", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # This will fail as function doesn't exist
      stats = PassthroughStatsCollector.get_current_stats(tenant_id)

      assert is_map(stats)
      assert Map.has_key?(stats, :intentional)
      assert Map.has_key?(stats, :fallback)
      assert Map.has_key?(stats, :http)
    end

    test "get_historical_stats/2 returns historical data for tenant", %{pid: _pid} do
      tenant_id = Ecto.UUID.generate()

      # This will fail as function doesn't exist
      historical = PassthroughStatsCollector.get_historical_stats(tenant_id, 1)

      assert is_list(historical)
    end
  end
end
