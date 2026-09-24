defmodule ReactiveProxy.Telemetry.MetricsAccumulatorWindowTest do
  @moduledoc """
  One reservoir must span the whole reporting window.

  `drain/0` used to remove the reservoir rows along with the counters, so
  Algorithm R restarted from empty on every read — and reads happen several
  times a minute (every `get_metrics`, every 5 s pool tick). Each read
  therefore produced an independent sample of its own few seconds, which
  `PerformanceMetrics` merged into a list it re-capped every time. A sample had
  to survive every subsequent merge to reach the report, so the window
  collapsed onto its most recent seconds: simulated with twelve equally-sized
  drains, the last contributed 28.6% of the window and the first 1.6%, and a
  p95 over a minute of drifting latency came out 25-35% wrong.
  """

  # async: false — clears and drains the global MetricsAccumulator table.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Telemetry.MetricsAccumulator

  setup do
    MetricsAccumulator.init()
    MetricsAccumulator.clear()

    # Deliberately does NOT touch the PerformanceMetrics singleton. Holding it
    # across these tests looked like the obvious way to stop its window
    # rotation clearing the reservoir mid-test, but `release_metrics/0`
    # silently no-ops while the singleton is disabled and `:enable` does not
    # clear the flag — so a hold taken here leaked into later files and made an
    # unrelated CPU-baseline assertion fail. These tests work on the
    # accumulator directly instead.
    on_exit(&MetricsAccumulator.clear/0)

    :ok
  end

  defp latencies(scope \\ "tenant-w") do
    case MetricsAccumulator.drain() do
      %{^scope => %{samples: %{latency: values}}} -> values
      _ -> []
    end
  end

  describe "reading does not empty the reservoir" do
    test "the same samples come back from read after read" do
      for v <- 1..25, do: MetricsAccumulator.sample("tenant-w", :latency, v)

      first = latencies()
      assert length(first) == 25

      # Three more reads with no traffic in between must describe the same
      # window, not an empty one. This is the whole fix in one assertion.
      assert Enum.sort(latencies()) == Enum.sort(first)
      assert Enum.sort(latencies()) == Enum.sort(first)
      assert Enum.sort(latencies()) == Enum.sort(first)
    end

    test "counters are still emptied by the same read — the asymmetry is deliberate" do
      MetricsAccumulator.count("tenant-w", :total_requests, 7)
      MetricsAccumulator.sample("tenant-w", :latency, 1)

      assert %{"tenant-w" => %{counts: %{total_requests: 7}}} = MetricsAccumulator.drain()

      # Counter gone (exactness depends on take), sample still there.
      drained = MetricsAccumulator.drain()
      refute match?(%{"tenant-w" => %{counts: %{total_requests: _}}}, drained)
      assert %{"tenant-w" => %{samples: %{latency: [1]}}} = drained
    end
  end

  describe "clear_samples/0" do
    test "drops the reservoir so the next window starts empty" do
      for v <- 1..25, do: MetricsAccumulator.sample("tenant-w", :latency, v)
      assert length(latencies()) == 25

      assert :ok = MetricsAccumulator.clear_samples()
      assert latencies() == []
    end

    test "a cleared reservoir refills at full rate, not at the old population's rate" do
      # The `:seen` counts have to go with the values. Left behind, `sample/4`
      # would still believe the reservoir held a full population and replace at
      # `cap/seen`, so the new window would fill at a trickle instead of taking
      # everything it is offered.
      cap = MetricsAccumulator.sample_cap()
      big = cap * 3

      for v <- 1..big, do: MetricsAccumulator.sample("tenant-w", :latency, v)
      MetricsAccumulator.clear_samples()

      for v <- 1..20, do: MetricsAccumulator.sample("tenant-w", :latency, v)

      # All 20 kept: well under the cap, so nothing should be sampled away.
      assert length(latencies()) == 20
    end
  end

  describe "the window it feeds" do
    test "early traffic keeps its share instead of being squeezed out by later reads" do
      # Each round writes an equal number of samples tagged with its own round
      # number and is then read, exactly as a 5 s tick reads the window. With
      # equal rounds every round's fair share is 1/rounds. The old
      # drain-and-remerge collapsed the early rounds to a small fraction of
      # that; one reservoir over the whole run does not.
      #
      # Every sample goes to ONE shard. `sample/3` picks the calling scheduler's
      # shard, and under load the test process migrates between schedulers: a
      # shard written only in the early rounds is never replaced into again,
      # so it hands back a full shard of round 0 and the window reads as ~45%
      # round 0. The reservoir behaviour under test is per shard.
      rounds = 40
      shard = MetricsAccumulator.shard()
      shard_cap = div(MetricsAccumulator.sample_cap(), :erlang.system_info(:schedulers))
      per_round = shard_cap

      for round <- 0..(rounds - 1) do
        for _ <- 1..per_round, do: MetricsAccumulator.sample("tenant-w", :latency, round, shard)
        latencies()
      end

      window = latencies()
      first_round_share = Enum.count(window, &(&1 == 0)) / length(window)
      fair = 1 / rounds

      # Generously bounded so scheduler drift cannot flake it: the fair share
      # is 2.5%, the old behaviour put round 0 far below 1%.
      assert first_round_share > fair / 3,
             "round 0 holds #{Float.round(first_round_share * 100, 2)}% of the window, " <>
               "fair share is #{Float.round(fair * 100, 2)}% — early traffic is being " <>
               "squeezed out, which is the bias this reservoir exists to avoid"

      # And it is not over-represented either.
      assert first_round_share < fair * 3
    end
  end
end
