defmodule AlterneraProxy.Proxy.CallerLimits.RateTest do
  @moduledoc "GCRA per key: a burst at once, then one per interval; a refusal costs nothing."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.CallerLimits.Rate

  setup do
    {:ok, table: :ets.new(:rate_test, [:public, :set])}
  end

  @limit %{requests: 10, per_seconds: 1, burst: 20}

  test "a burst of 20 passes at once, the 21st waits 100 ms", %{table: t} do
    now = 1_000_000_000

    for i <- 1..20 do
      assert {:ok, %{remaining: remaining}} = Rate.check(t, :k, @limit, now), "request #{i}"
      assert remaining == 20 - i
    end

    assert {:refuse, 100, %{remaining: 0}} = Rate.check(t, :k, @limit, now)
    # The refusal moved nothing: 100 ms later one passes.
    assert {:ok, _} = Rate.check(t, :k, @limit, now + 100_000)
    assert {:refuse, _, _} = Rate.check(t, :k, @limit, now + 100_000)
  end

  test "keys count apart", %{table: t} do
    limit = %{requests: 1, per_seconds: 60, burst: 1}
    assert {:ok, _} = Rate.check(t, :a, limit, 0)
    assert {:refuse, 60_000, _} = Rate.check(t, :a, limit, 0)
    assert {:ok, _} = Rate.check(t, :b, limit, 0)
  end

  test "concurrent callers of one key pass no more than the burst", %{table: t} do
    limit = %{requests: 1, per_seconds: 3600, burst: 50}

    passed =
      1..200
      |> Task.async_stream(fn _ -> Rate.check(t, :hot, limit, 5) end, max_concurrency: 50)
      |> Enum.count(&match?({:ok, {:ok, _}}, &1))

    assert passed == 50
  end

  test "sweep drops keys back at a full burst; forget drops by key", %{table: t} do
    limit = %{requests: 1, per_seconds: 1, burst: 1}
    {:ok, _} = Rate.check(t, {"t", "b", "c1"}, limit, 0)
    {:ok, _} = Rate.check(t, {"t", "b", "c2"}, limit, 5_000_000)
    assert Rate.sweep(t, 2_000_000) == 1
    assert Rate.forget(t, &match?({"t", _, "c2"}, &1)) == 1
    assert :ets.tab2list(t) == []
  end
end
