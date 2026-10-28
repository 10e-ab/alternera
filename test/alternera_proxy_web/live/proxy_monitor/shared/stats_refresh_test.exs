defmodule AlterneraProxyWeb.ProxyMonitor.Shared.StatsRefreshTest do
  @moduledoc """
  When a stats tick re-reads a tab's statistics panel: once the last read is
  30s old, and not before ten times that read's duration has passed.

  Times are monotonic milliseconds, so only their differences mean anything;
  a negative "now" is legal.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ProxyMonitor.Shared.StatsRefresh

  describe "due?/3" do
    test "statistics that were never read are due" do
      assert StatsRefresh.due?(0, nil, nil)
      assert StatsRefresh.due?(-5_000, nil, nil)
    end

    test "inside the interval the last read stands" do
      refute StatsRefresh.due?(5_000, 0, 20)
      refute StatsRefresh.due?(29_999, 0, 20)
    end

    test "once the interval has passed, a fast read is due" do
      assert StatsRefresh.due?(30_000, 0, 20)
      assert StatsRefresh.due?(30_000, 0, 0)
      assert StatsRefresh.due?(-5_000, -35_000, 20)
    end

    test "a slow read is not due until it is ten times its duration old" do
      # A 5s read: the interval alone would allow 30s, the backoff says 50s.
      refute StatsRefresh.due?(30_000, 0, 5_000)
      refute StatsRefresh.due?(49_999, 0, 5_000)
    end

    test "a slow read old enough is due" do
      assert StatsRefresh.due?(50_000, 0, 5_000)
      # A 3s read is exactly at both limits after 30s.
      assert StatsRefresh.due?(30_000, 0, 3_000)
    end
  end

  describe "timed/1" do
    test "returns the result with when it finished and how long it took" do
      before = System.monotonic_time(:millisecond)

      assert {:read, finished_at, duration_ms} =
               StatsRefresh.timed(fn ->
                 Process.sleep(20)
                 :read
               end)

      assert finished_at >= before + 20
      assert finished_at <= System.monotonic_time(:millisecond)
      assert duration_ms >= 20
      assert duration_ms <= finished_at - before
    end
  end
end
