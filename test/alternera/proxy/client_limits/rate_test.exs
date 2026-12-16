defmodule Alternera.Proxy.ClientLimits.RateTest do
  @moduledoc "GCRA per key: a burst at once, then one per interval; a refusal costs nothing."
  use ExUnit.Case, async: true

  alias Alternera.Proxy.ClientLimits.Rate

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

  test "a hot key under its rate refuses nothing, however many clients race", %{table: t} do
    limit = %{requests: 1_000_000, per_seconds: 1, burst: 1_000_000}
    clients = System.schedulers_online() * 2

    refused =
      1..clients
      |> Task.async_stream(
        fn _ ->
          Enum.count(1..2_000, fn _ -> match?({:refuse, _, _}, Rate.check(t, :hot, limit, 5)) end)
        end,
        max_concurrency: clients
      )
      |> Enum.reduce(0, fn {:ok, n}, acc -> acc + n end)

    assert refused == 0
  end

  # A refused request adds its interval before it gives it back, so for
  # that moment a request due its slot can see the key one interval on.
  # Flooded far over its rate, the key must still pass its rate.
  test "a hot key flooded over its rate still passes its rate", %{table: t} do
    # 10,000 a second: one per 100 µs, a burst of 10.
    limit = %{requests: 10_000, per_seconds: 1, burst: 10}
    clock = :atomics.new(1, signed: true)
    clients = System.schedulers_online() * 2
    calls = 4_000

    passed =
      1..clients
      |> Task.async_stream(
        fn _ ->
          Enum.count(1..calls, fn _ ->
            # Every call is 1 µs after the one before, across all clients.
            now = :atomics.add_get(clock, 1, 1)
            match?({:ok, _}, Rate.check(t, :hot, limit, now))
          end)
        end,
        max_concurrency: clients
      )
      |> Enum.reduce(0, fn {:ok, n}, acc -> acc + n end)

    elapsed_us = :atomics.get(clock, 1)
    allowed = 10 + div(elapsed_us, 100)

    assert passed <= allowed + 1
    assert passed >= allowed * 0.98, "passed #{passed} of the #{allowed} the rate allows"
  end

  # G7: a step's key is the client's choice, each a row for up to an hour.
  test "a bucket's new keys past the bound pass uncounted", %{table: t} do
    counts = :ets.new(:rate_counts_test, [:public, :set])
    limit = %{requests: 1, per_seconds: 3600, burst: 1}

    keys =
      for i <- 1..8 do
        case Rate.bounded_key(t, counts, {"t", "step:p/1", "k#{i}"}, 5) do
          :uncounted ->
            :uncounted

          key ->
            Rate.check(t, key, limit, 0)
            key
        end
      end

    assert Enum.take(keys, 5) == for(i <- 1..5, do: {"t", "step:p/1", "k#{i}"})
    # No row for them, and none shared: one client's keys cannot shut
    # another's out.
    assert Enum.drop(keys, 5) == List.duplicate(:uncounted, 3)
    assert length(:ets.tab2list(t)) == 5

    # A key with a row goes on as it was; another bucket has its own bound.
    assert Rate.bounded_key(t, counts, {"t", "step:p/1", "k1"}, 5) == {"t", "step:p/1", "k1"}
    assert Rate.bounded_key(t, counts, {"t", "step:p/2", "k9"}, 5) == {"t", "step:p/2", "k9"}

    # The sweep frees rows, and the count is taken again from the table.
    assert Rate.sweep(t, 3_600_000_001) == 5
    Rate.recount(t, counts)
    assert Rate.bounded_key(t, counts, {"t", "step:p/1", "k20"}, 5) == {"t", "step:p/1", "k20"}
  end

  test "sweep drops keys back at a full burst; forget drops by key", %{table: t} do
    limit = %{requests: 1, per_seconds: 1, burst: 1}
    {:ok, _} = Rate.check(t, {"t", "b", "c1"}, limit, 0)
    {:ok, _} = Rate.check(t, {"t", "b", "c2"}, limit, 5_000_000)
    assert Rate.sweep(t, 2_000_000) == 1
    assert Rate.forget(t, {"t", :_, "c2"}) == 1
    assert :ets.tab2list(t) == []
  end
end
