defmodule AlterneraProxy.Proxy.CallerLimits.FlusherTest do
  @moduledoc """
  The flusher adds each node's pending counts to `caller_quota_usage` and
  sets every row's shared total to the sum: two nodes' tables add up. A
  failed write keeps the counts. Old windows are swept.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.CallerLimits.Flusher
  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.ReverseProxyTestHelpers, as: RP
  alias Ecto.Adapters.SQL.Sandbox

  @now ~U[2026-11-04 12:00:00Z]
  @limit %{requests: 10, period: :day}

  setup do
    tenant = RP.create_reverse_tenant!()
    {:ok, tenant: tenant}
  end

  defp node!(name) do
    table = :ets.new(name, [:public, :set])

    pid =
      start_supervised!(
        {Flusher, name: name, table: table, own_table: false, tick: false, clock: fn -> @now end},
        id: name
      )

    Sandbox.allow(AlterneraProxy.Repo, self(), pid)
    {table, name}
  end

  test "two nodes' counts add up in the database and in both tables", %{tenant: tenant} do
    {a, fa} = node!(:flusher_a)
    {b, fb} = node!(:flusher_b)
    key = {tenant.id, "site:s", "user:u"}

    for _ <- 1..3, do: {:ok, _} = Quota.count(a, key, @limit, @now)
    for _ <- 1..4, do: {:ok, _} = Quota.count(b, key, @limit, @now)

    :ok = Flusher.flush(fa)
    :ok = Flusher.flush(fb)
    # a had nothing pending, so it reads b's counts back.
    :ok = Flusher.flush(fa)

    assert [{_, 0, 7}] = :ets.tab2list(a)
    assert [{_, 0, 7}] = :ets.tab2list(b)
    assert {:ok, %{remaining: 3}} = Quota.peek(a, key, @limit, @now)

    assert %{rows: [[7]]} =
             Repo.query!("SELECT used FROM caller_quota_usage WHERE tenant_id = $1", [
               Ecto.UUID.dump!(tenant.id)
             ])
  end

  @tag :capture_log
  test "a failed write keeps the counts for the next flush", %{tenant: _tenant} do
    {a, fa} = node!(:flusher_fail)
    # A tenant that does not exist breaks the foreign key.
    key = {Ecto.UUID.generate(), "forward", "user:u"}
    for _ <- 1..2, do: {:ok, _} = Quota.count(a, key, @limit, @now)

    :ok = Flusher.flush(fa)
    assert [{_, 2, 0}] = :ets.tab2list(a)
  end

  test "an ended window is dropped once flushed; old rows are swept", %{tenant: tenant} do
    {a, fa} = node!(:flusher_ended)
    key = {tenant.id, "forward", "user:u"}
    {:ok, _} = Quota.count(a, key, @limit, ~U[2026-11-03 23:00:00Z])
    :ok = Flusher.flush(fa)
    assert :ets.tab2list(a) == []

    assert Flusher.sweep(~U[2027-02-02 00:00:00Z], 90) == 0
    assert Flusher.sweep(~U[2027-02-03 00:00:01Z], 90) == 1
  end
end
