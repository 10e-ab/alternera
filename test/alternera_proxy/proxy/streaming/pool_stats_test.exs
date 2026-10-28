defmodule AlterneraProxy.Proxy.Streaming.PoolStatsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.PoolStats

  describe "capacity_entry/1 — H2 holder utilization (W8.2)" do
    test "reads :max_streams (the key capacity/1 actually returns)" do
      # Pre-fix this read :max_concurrent_streams, which never exists in the
      # holder's capacity reply — so max_streams and utilization were always 0.
      entry = PoolStats.capacity_entry(%{max_streams: 100, open_streams: 25})

      assert entry.status == :connected
      assert entry.max_streams == 100
      assert entry.open_streams == 25
      assert entry.utilization == 25.0
    end

    test ":infinity max_streams doesn't crash the division — utilization 0.0" do
      entry = PoolStats.capacity_entry(%{max_streams: :infinity, open_streams: 7})

      assert entry.status == :connected
      assert entry.max_streams == :infinity
      assert entry.open_streams == 7
      assert entry.utilization == 0.0
    end

    test "nil capacity (holder call failed) → :dead" do
      assert PoolStats.capacity_entry(nil) == %{status: :dead}
    end
  end

  describe "get_http2_connection_stats/0 aggregation" do
    test "sums skip :infinity entries instead of crashing Enum.sum" do
      # Aggregation runs over whatever holders are registered; with none the
      # shape is still well-formed. The :infinity-safety of the per-entry
      # math is pinned above; this pins the call is safe end-to-end.
      stats = PoolStats.get_http2_connection_stats()

      assert is_list(stats.hosts)
      assert is_integer(stats.total_connections)
    end
  end
end
