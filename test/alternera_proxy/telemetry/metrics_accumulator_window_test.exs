defmodule AlterneraProxy.Telemetry.MetricsAccumulatorWindowTest do
  @moduledoc """
  A window is read many times a minute (every read, every 5 s pool tick),
  and every read takes what the accumulator holds. Each value must reach the
  window exactly once, whichever read takes it: a histogram row is removed as
  it is drained, and `PerformanceMetrics` adds it to the window.

  The duration series used to be reservoirs, copied rather than taken by a
  read so that one reservoir spanned the window; histograms need neither the
  copy nor a reset at rotation.
  """

  # async: false — clears and drains the global MetricsAccumulator table.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Telemetry.MetricsAccumulator

  setup do
    MetricsAccumulator.init()
    MetricsAccumulator.clear()

    # Deliberately does NOT touch the PerformanceMetrics singleton:
    # `release_metrics/0` silently no-ops while the singleton is disabled, so
    # a hold taken here leaked into later files. These tests work on the
    # accumulator directly instead.
    on_exit(&MetricsAccumulator.clear/0)

    :ok
  end

  defp latency(scope \\ "tenant-w") do
    case MetricsAccumulator.drain() do
      %{^scope => %{histograms: %{latency: histogram}}} -> histogram
      _ -> %{}
    end
  end

  defp total(histogram), do: Enum.sum(for {_b, {n, _s}} <- histogram, do: n)

  test "a read takes the histogram: the next one sees only what came after" do
    for v <- 1..25, do: MetricsAccumulator.histogram("tenant-w", :latency, v)
    assert total(latency()) == 25
    assert latency() == %{}

    for v <- 1..5, do: MetricsAccumulator.histogram("tenant-w", :latency, v)
    assert total(latency()) == 5
  end

  test "counters and histograms are taken by the same read" do
    MetricsAccumulator.count("tenant-w", :total_requests, 7)
    MetricsAccumulator.histogram("tenant-w", :latency, 1)

    assert %{"tenant-w" => %{counts: %{total_requests: 7}, histograms: %{latency: _}}} =
             MetricsAccumulator.drain()

    assert MetricsAccumulator.drain() == %{}
  end

  test "values from every round of reads add up, the early ones included" do
    rounds = 40

    added =
      for round <- 1..rounds, reduce: %{} do
        acc ->
          for _ <- 1..100, do: MetricsAccumulator.histogram("tenant-w", :latency, round)
          Map.merge(acc, latency(), fn _b, {n0, s0}, {n, s} -> {n0 + n, s0 + s} end)
      end

    assert total(added) == rounds * 100
    assert Enum.sum(for {_b, {_n, s}} <- added, do: s) == 100 * div(rounds * (rounds + 1), 2)
  end
end
