defmodule AlterneraProxy.Proxy.PoolManagerTest do
  @moduledoc """
  Pool recreation: a settings save bumps the tenant's pool generation, so
  new acquisitions spawn pools under the new settings while the previous
  generation's pools are terminated once idle (or at the drain timeout).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.Proxy.Streaming.{H1ConnectionPool, H1PoolRegistry}

  @host "upstream.example"

  defp tenant_id, do: "pm-tenant-#{System.unique_integer([:positive])}"

  # A pool needs no upstream here: acquire/5 spawns the NimblePool without
  # dialling (workers connect lazily on first I/O), and the transaction funs
  # below never touch the socket.
  defp acquire!(tenant) do
    {:ok, pid} = H1ConnectionPool.acquire(tenant, @host, 80, :http, size: 1)
    pid
  end

  # Holds a worker checked out until told to finish, so the pool counts as busy.
  defp hold_pool(pool) do
    parent = self()

    caller =
      spawn(fn ->
        result =
          H1ConnectionPool.transaction(pool, fn conn ->
            send(parent, :in_transaction)

            receive do
              :finish -> {:ok, :done, conn}
            end
          end)

        send(parent, {:transaction, result})
      end)

    assert_receive :in_transaction, 1_000
    caller
  end

  describe "generation/1" do
    test "is 0 for a tenant that never had a recreation" do
      assert PoolManager.generation(tenant_id()) == 0
    end

    test "retire_all_pools/1 bumps the generation of the pools dialled without a tenant" do
      before = PoolManager.generation(nil)
      assert :ok = PoolManager.retire_all_pools(:trust_store_changed)
      assert PoolManager.generation(nil) > before
    end

    test "bumps on every recreation" do
      tenant = tenant_id()

      {:ok, :completed} = PoolManager.recreate_pools(tenant, %{})
      assert PoolManager.generation(tenant) == 1

      {:ok, :completed} = PoolManager.recreate_pools(tenant, %{})
      assert PoolManager.generation(tenant) == 2
    end
  end

  # TLS-7 in docs/PROXY_SECURITY_REVIEW.md: a pooled connection was dialled
  # under the verification rules of its time, so tightening them has to
  # retire the pools, and must not be refused because a drain is running.
  describe "retire_pools/2" do
    test "bumps the generation and terminates an idle pool" do
      tenant = tenant_id()
      old = acquire!(tenant)
      ref = Process.monitor(old)

      assert {:ok, :completed} = PoolManager.retire_pools(tenant, :upstream_verification_changed)
      assert PoolManager.generation(tenant) == 1
      assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000
    end

    test "during a drain it still retires the pools of the current generation" do
      tenant = tenant_id()
      old = acquire!(tenant)
      caller = hold_pool(old)

      assert {:ok, :in_progress} = PoolManager.recreate_pools(tenant, %{}, poll_interval_ms: 20)

      # Dialled after the first bump, under the rules about to be tightened.
      current = acquire!(tenant)
      ref = Process.monitor(current)

      assert {:ok, :in_progress} =
               PoolManager.retire_pools(tenant, :upstream_verification_changed)

      assert PoolManager.generation(tenant) == 2

      # The running drain takes it in: it is idle, so it goes on the next pass.
      assert_receive {:DOWN, ^ref, :process, ^current, _}, 2_000
      refute acquire!(tenant) == current

      send(caller, :finish)
      assert {:ok, :completed} = PoolManager.await_recreation(tenant, timeout: 2_000)
    end

    test "another node's announcement retires the pools here; this node's own is ignored" do
      tenant = tenant_id()
      manager = Process.whereis(PoolManager)

      send(manager, {:retire_pools, tenant, :upstream_ca_removed, node()})
      # `generation/1` reads ETS: a call makes sure the message was handled.
      _ = PoolManager.recreate_pools(tenant_id(), %{})
      assert PoolManager.generation(tenant) == 0

      send(manager, {:retire_pools, tenant, :upstream_ca_removed, :"other@127.0.0.1"})
      _ = PoolManager.recreate_pools(tenant_id(), %{})
      assert PoolManager.generation(tenant) == 1
    end

    test "retire_pools_everywhere/2 retires here and announces it with this node as origin" do
      tenant = tenant_id()
      :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, PoolManager.pubsub_topic())

      assert {:ok, :completed} = PoolManager.retire_pools_everywhere(tenant, :upstream_ca_removed)
      assert PoolManager.generation(tenant) == 1

      origin = node()
      assert_receive {:retire_pools, ^tenant, :upstream_ca_removed, ^origin}, 1_000
    end
  end

  describe "recreate_pools/3" do
    test "completes at once when the tenant has no pools" do
      tenant = tenant_id()

      assert {:ok, :completed} = PoolManager.recreate_pools(tenant, %{streaming_h1_pool_size: 4})
      assert %{status: :completed, generation: 1} = PoolManager.get_recreation_state(tenant)
      refute PoolManager.recreation_in_progress?(tenant)
    end

    test "terminates an idle pool; the next acquire spawns one under the new generation" do
      tenant = tenant_id()
      old = acquire!(tenant)
      ref = Process.monitor(old)

      assert [{^old, _}] =
               Registry.lookup(H1PoolRegistry, {tenant, @host, 80, :http, false, nil, 0})

      assert {:ok, :completed} = PoolManager.recreate_pools(tenant, %{streaming_h1_pool_size: 4})
      assert_receive {:DOWN, ^ref, :process, ^old, _}, 2_000

      new = acquire!(tenant)
      refute new == old

      assert [{^new, _}] =
               Registry.lookup(H1PoolRegistry, {tenant, @host, 80, :http, false, nil, 1})
    end

    test "keeps a busy pool until its transaction returns, while new requests get a new pool" do
      tenant = tenant_id()
      old = acquire!(tenant)
      caller = hold_pool(old)

      assert {:ok, :in_progress} =
               PoolManager.recreate_pools(tenant, %{}, poll_interval_ms: 20)

      assert PoolManager.recreation_in_progress?(tenant)

      assert %{status: :draining, pools_draining: [^old]} =
               PoolManager.get_recreation_state(tenant)

      # A request arriving mid-drain lands on a fresh pool at once.
      new = acquire!(tenant)
      refute new == old

      Process.sleep(60)
      assert Process.alive?(old)

      send(caller, :finish)
      assert_receive {:transaction, {:ok, :done}}, 1_000

      assert {:ok, :completed} = PoolManager.await_recreation(tenant, timeout: 2_000)
      refute Process.alive?(old)
      assert Process.alive?(new)
    end

    test "terminates a pool still busy at the drain timeout" do
      tenant = tenant_id()
      old = acquire!(tenant)
      caller = hold_pool(old)

      assert {:ok, :in_progress} =
               PoolManager.recreate_pools(tenant, %{},
                 drain_timeout_ms: 100,
                 poll_interval_ms: 20
               )

      assert {:ok, :timeout} = PoolManager.await_recreation(tenant, timeout: 2_000)
      refute Process.alive?(old)

      send(caller, :finish)
    end

    test "refuses a second recreation while one is draining" do
      tenant = tenant_id()
      caller = hold_pool(acquire!(tenant))

      assert {:ok, :in_progress} = PoolManager.recreate_pools(tenant, %{})
      assert {:error, :already_recreating} = PoolManager.recreate_pools(tenant, %{})

      send(caller, :finish)
      assert {:ok, :completed} = PoolManager.await_recreation(tenant, timeout: 2_000)
    end
  end

  describe "cancel_recreation/1" do
    test "returns error when no recreation is in progress" do
      assert PoolManager.cancel_recreation(tenant_id()) == {:error, :not_recreating}
    end

    test "drops the drain but keeps the bumped generation" do
      tenant = tenant_id()
      old = acquire!(tenant)
      caller = hold_pool(old)

      {:ok, :in_progress} = PoolManager.recreate_pools(tenant, %{})
      assert :ok = PoolManager.cancel_recreation(tenant)
      assert PoolManager.get_recreation_state(tenant) == nil
      assert PoolManager.generation(tenant) == 1

      send(caller, :finish)
      assert_receive {:transaction, {:ok, :done}}, 1_000
      # Left to the idle sweeper, not to the (cancelled) drain.
      Process.sleep(50)
      assert Process.alive?(old)
    end
  end

  describe "await_recreation/2" do
    test "returns error when no recreation is in progress" do
      assert PoolManager.await_recreation(tenant_id()) == {:error, :not_recreating}
    end

    test "gives up after its own timeout while a drain is still running" do
      tenant = tenant_id()
      caller = hold_pool(acquire!(tenant))

      {:ok, :in_progress} = PoolManager.recreate_pools(tenant, %{})
      assert {:error, :wait_timeout} = PoolManager.await_recreation(tenant, timeout: 150)

      send(caller, :finish)
      assert {:ok, :completed} = PoolManager.await_recreation(tenant, timeout: 2_000)
    end
  end
end
