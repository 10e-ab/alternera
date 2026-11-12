defmodule AlterneraProxy.Proxy.CallerLimits.RefusalsTest do
  @moduledoc """
  Refusal counts for the usage view: today per caller, the most refused at
  a site over the last hour, the sweep and a reset. Each test has a tenant
  of its own in the node's table.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.CallerLimits.Refusals

  @refused {:refuse, :rate_limited, 1000, []}
  @now ~U[2026-11-12 10:30:00Z]

  setup do
    %{tenant: Ecto.UUID.generate(), now_s: DateTime.to_unix(@now)}
  end

  test "only refusals are counted, per caller, every bucket of today added up",
       %{tenant: t, now_s: now_s} do
    :ok = Refusals.record({:ok, []}, {t, "site:a", "user:1"}, now_s)
    :ok = Refusals.record(:unlimited, {t, "site:a", "user:1"}, now_s)

    for _ <- 1..3, do: Refusals.record(@refused, {t, "site:a", "user:1"}, now_s)
    Refusals.record(@refused, {t, "forward", "user:1"}, now_s - 3600)
    Refusals.record(@refused, {t, "site:a", "user:2"}, now_s)
    # Yesterday's do not count today.
    Refusals.record(@refused, {t, "site:a", "user:1"}, now_s - 11 * 3600)

    assert Refusals.today(t, ["user:1"], @now) == %{"user:1" => 4}

    assert Refusals.today(t, ["user:1", "user:2", "user:3"], @now) == %{
             "user:1" => 4,
             "user:2" => 1
           }

    assert Refusals.today(t, {:prefix, "user:"}, @now) == %{"user:1" => 4, "user:2" => 1}
    assert Refusals.today(Ecto.UUID.generate(), ["user:1"], @now) == %{}
  end

  test "the most refused at a site over the last hour, most first", %{tenant: t, now_s: now_s} do
    for _ <- 1..3, do: Refusals.record(@refused, {t, "site:a", "address:10.0.0.1"}, now_s)
    for _ <- 1..2, do: Refusals.record(@refused, {t, "site:a", "user:2"}, now_s - 600)
    Refusals.record(@refused, {t, "site:a", "user:3"}, now_s)
    # Another site, and more than an hour ago.
    for _ <- 1..9, do: Refusals.record(@refused, {t, "site:b", "user:9"}, now_s)
    for _ <- 1..9, do: Refusals.record(@refused, {t, "site:a", "user:8"}, now_s - 7200)

    assert Refusals.most_refused(t, "site:a", 10, now_s) ==
             [{"address:10.0.0.1", 3}, {"user:2", 2}, {"user:3", 1}]

    assert Refusals.most_refused(t, "site:a", 2, now_s) == [
             {"address:10.0.0.1", 3},
             {"user:2", 2}
           ]
  end

  test "the sweep drops minute rows past the hour and hour rows past two days",
       %{tenant: t, now_s: now_s} do
    old = now_s - 3 * 86_400
    Refusals.record(@refused, {t, "site:a", "user:1"}, old)
    assert [_ | _] = rows(t)

    Refusals.sweep(now_s)
    assert rows(t) == []
  end

  test "forget drops one caller's counts", %{tenant: t, now_s: now_s} do
    Refusals.record(@refused, {t, "site:a", "user:1"}, now_s)
    Refusals.record(@refused, {t, "site:a", "user:2"}, now_s)

    assert Refusals.forget(t, "user:1") == 2
    assert Refusals.today(t, {:prefix, "user:"}, @now) == %{"user:2" => 1}
  end

  defp rows(tenant),
    do: :ets.match_object(Refusals.table(), {{:_, tenant, :_, :_, :_}, :_})
end
