defmodule AlterneraProxy.Proxy.CallerLimits.QuotaTest do
  @moduledoc "Quota per calendar window in UTC: shared plus pending, refused counts nothing."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Accounts.UsagePlan
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias Ash.Resource.Info

  setup do
    {:ok, table: :ets.new(:quota_test, [:public, :set])}
  end

  @key {"tenant", "site:s", "user:u"}
  @limit %{requests: 5, period: :day}

  test "five a day, the sixth waits until midnight UTC", %{table: t} do
    now = ~U[2026-11-04 23:59:00Z]

    for left <- 4..0//-1,
        do: assert({:ok, %{remaining: ^left}} = Quota.count(t, @key, @limit, now))

    assert {:refuse, 60_000, %{remaining: 0, reset_ms: 60_000}} =
             Quota.count(t, @key, @limit, now)

    assert {:refuse, 60_000, _} = Quota.peek(t, @key, @limit, now)
    assert [{{_, _, _, "day", ~U[2026-11-04 00:00:00Z]}, 5, 0}] = Quota.rows(t)

    assert {:ok, %{remaining: 4}} = Quota.count(t, @key, @limit, ~U[2026-11-05 00:00:01Z])
  end

  test "the shared total counts with the pending one; peek counts nothing", %{table: t} do
    now = ~U[2026-11-04 12:00:00Z]
    {:ok, _} = Quota.count(t, @key, @limit, now)
    [{row_key, 1, 0}] = Quota.rows(t)
    Quota.set_shared(t, row_key, 3)

    assert {:ok, %{remaining: 1}} = Quota.peek(t, @key, @limit, now)
    assert {:ok, %{remaining: 0}} = Quota.count(t, @key, @limit, now)
    assert {:refuse, _, _} = Quota.peek(t, @key, @limit, now)
  end

  test "concurrent callers of one key pass exactly the quota", %{table: t} do
    now = ~U[2026-11-04 12:00:00Z]
    limit = %{requests: 1_000, period: :day}
    callers = System.schedulers_online() * 2
    # Twice the quota in all, whatever the core count: with a fixed 200
    # each, a 2-core runner offered only 800.
    each = div(2 * limit.requests, callers) + 1

    passed =
      1..callers
      |> Task.async_stream(
        fn _ ->
          Enum.count(1..each, fn _ -> match?({:ok, _}, Quota.count(t, @key, limit, now)) end)
        end,
        max_concurrency: callers
      )
      |> Enum.reduce(0, fn {:ok, n}, acc -> acc + n end)

    assert passed == 1_000
    assert [{_, 1_000, 0}] = Quota.rows(t)
  end

  test "drop_flushed drops only ended, flushed windows; forget drops by pattern", %{table: t} do
    day = %{requests: 9, period: :day}
    month = %{requests: 9, period: :month}
    yesterday = ~U[2026-11-03 12:00:00Z]
    now = ~U[2026-11-04 12:00:00Z]
    tomorrow = ~U[2026-11-05 00:00:01Z]

    for at <- [yesterday, now, tomorrow], do: {:ok, _} = Quota.count(t, @key, day, at)
    {:ok, _} = Quota.count(t, {"tenant", "site:s", "other"}, day, yesterday)
    {:ok, _} = Quota.count(t, @key, month, ~U[2026-10-31 12:00:00Z])
    {:ok, _} = Quota.count(t, @key, month, now)

    # Flush user:u's rows and leave other's pending: only ended windows
    # with nothing pending go.
    for {{_, _, "user:u", _, _} = key, 1, 0} <- Quota.rows(t), do: :ok = Quota.take(t, key, 1)

    assert Quota.drop_flushed(t, now) == 2

    starts =
      for {{_, _, caller, period, start}, _, _} <- Quota.rows(t), do: {caller, period, start}

    assert Enum.sort(starts) == [
             {"other", "day", ~U[2026-11-03 00:00:00Z]},
             {"user:u", "day", ~U[2026-11-04 00:00:00Z]},
             {"user:u", "day", ~U[2026-11-05 00:00:00Z]},
             {"user:u", "month", ~U[2026-11-01 00:00:00Z]}
           ]

    assert Quota.forget(t, {"tenant", :_, "user:u", :_, :_}) == 3
    assert [{{_, _, "other", _, _}, 1, 0}] = Quota.rows(t)
  end

  test "drops rows of every period a usage plan allows" do
    attribute = Info.attribute(UsagePlan, :quota_period)
    assert Enum.sort(attribute.constraints[:one_of]) == Enum.sort(Quota.periods())
  end

  test "a month window ends at the first of the next month", %{table: t} do
    assert {:ok, %{reset_ms: ms}} =
             Quota.count(t, @key, %{requests: 1, period: :month}, ~U[2026-11-30 23:00:00Z])

    assert ms == 3_600_000
  end
end
