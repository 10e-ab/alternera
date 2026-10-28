defmodule AlterneraProxy.Proxy.Streaming.H1ConnectionPoolKeyCapTest do
  @moduledoc """
  A tenant's H1 pools are bounded in number (H1-8 in
  `docs/PROXY_SECURITY_REVIEW.md`). A pool is spawned per host and port
  before anything is dialed, so a client that walks hosts or ports would
  otherwise leave one process, and up to a pool's worth of idle sockets,
  behind per target until the sweeper's next pass.

  Every test uses a tenant id of its own, so the pools of other tests are
  never counted or evicted. Pools are lazy: nothing is dialed here.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.{H1ConnectionPool, H1PoolSweeper}

  defp tenant_id, do: "key-cap-#{System.unique_integer([:positive])}"

  defp acquire!(tenant_id, port, opts) do
    {:ok, pool} =
      H1ConnectionPool.acquire(tenant_id, "127.0.0.1", port, :http, [size: 1] ++ opts)

    on_exit(fn -> H1ConnectionPool.terminate_pool(pool) end)
    # Activity is stamped in milliseconds: keep two pools from sharing one.
    Process.sleep(2)
    pool
  end

  # Live pools only: an evicted pool is dead when `acquire` returns, but the
  # Registry drops its entry only once its monitor fires, so on a loaded
  # runner `list_pools/0` can still list it.
  defp pool_pids(tenant_id) do
    H1ConnectionPool.list_pools()
    |> Enum.filter(&(&1.tenant_id == tenant_id))
    |> Enum.map(& &1.pid)
    |> Enum.filter(&Process.alive?/1)
  end

  test "the default cap is 1,000 pools per tenant" do
    assert H1ConnectionPool.max_pools_per_tenant() == 1_000
  end

  test "at the cap the least recently used idle pool makes room" do
    tenant = tenant_id()

    first = acquire!(tenant, 1001, max_pools: 3)
    second = acquire!(tenant, 1002, max_pools: 3)
    third = acquire!(tenant, 1003, max_pools: 3)

    # `first` is used again, so `second` is now the one unused longest.
    H1PoolSweeper.mark_activity(first)

    fourth = acquire!(tenant, 1004, max_pools: 3)

    assert Enum.sort(pool_pids(tenant)) == Enum.sort([first, third, fourth])
    refute Process.alive?(second)
  end

  test "a pool with a caller in flight is never evicted" do
    tenant = tenant_id()

    pools = for port <- 2001..2003, do: acquire!(tenant, port, max_pools: 3)
    Enum.each(pools, &H1PoolSweeper.mark_busy/1)
    on_exit(fn -> Enum.each(pools, &H1PoolSweeper.mark_idle/1) end)

    fourth = acquire!(tenant, 2004, max_pools: 3)

    assert Enum.all?(pools, &Process.alive?/1)
    assert Enum.sort(pool_pids(tenant)) == Enum.sort([fourth | pools])
  end

  test "an existing key is handed back at the cap without an eviction" do
    tenant = tenant_id()

    pools = for port <- 3001..3003, do: acquire!(tenant, port, max_pools: 3)

    assert acquire!(tenant, 3001, max_pools: 3) == hd(pools)
    assert Enum.all?(pools, &Process.alive?/1)
  end

  test "another tenant's pools are neither counted nor evicted" do
    tenant = tenant_id()
    other = tenant_id()

    others = for port <- 4001..4003, do: acquire!(other, port, max_pools: 3)
    mine = for port <- 4001..4003, do: acquire!(tenant, port, max_pools: 3)

    assert Enum.all?(others ++ mine, &Process.alive?/1)

    acquire!(tenant, 4004, max_pools: 3)

    assert Enum.all?(others, &Process.alive?/1)
    assert length(pool_pids(tenant)) == 3
  end
end
