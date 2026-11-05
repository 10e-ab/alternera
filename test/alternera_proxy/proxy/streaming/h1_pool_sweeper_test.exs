defmodule AlterneraProxy.Proxy.Streaming.H1PoolSweeperTest do
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.Proxy.Streaming.{H1ConnectionPool, H1PoolRegistry, H1PoolSweeper}

  defp accept_only_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()

    spawn_link(fn ->
      do_accept_loop(listener, parent)
    end)

    {port, listener}
  end

  defp do_accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 5_000) do
      {:ok, sock} ->
        :ok = :gen_tcp.controlling_process(sock, parent)
        do_accept_loop(listener, parent)

      _ ->
        do_accept_loop(listener, parent)
    end
  end

  describe "idle teardown" do
    test "pool is terminated after enough idle ticks have passed" do
      {port, _listener} = accept_only_upstream()

      # Sweep every 30ms; close after 90ms idle (3 ticks).
      {:ok, sweeper} =
        H1PoolSweeper.start_link(check_ms: 30, close_ms: 90, name: :sweeper_test_idle)

      {:ok, pool_pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      ref = Process.monitor(pool_pid)
      key = {nil, "127.0.0.1", port, :http, false, nil, PoolManager.generation(nil)}
      assert [{^pool_pid, _}] = Registry.lookup(H1PoolRegistry, key)

      # After ~150ms (5 idle ticks → past the 3-tick threshold) the pool
      # should be torn down.
      assert_receive {:DOWN, ^ref, :process, ^pool_pid, _}, 500

      # Registry entry follows the pool's exit.
      :timer.sleep(50)
      assert [] = Registry.lookup(H1PoolRegistry, key)

      GenServer.stop(sweeper)
    end

    test "busy pool (with a checked-out worker) is NOT torn down" do
      {port, _listener} = accept_only_upstream()

      {:ok, sweeper} =
        H1PoolSweeper.start_link(check_ms: 30, close_ms: 90, name: :sweeper_test_busy)

      {:ok, pool_pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      ref = Process.monitor(pool_pid)

      # Hold the worker for longer than the close threshold.
      barrier = self()

      holder =
        Task.async(fn ->
          H1ConnectionPool.transaction(pool_pid, fn conn ->
            send(barrier, :held)
            :timer.sleep(200)
            {:ok, :ok, conn}
          end)
        end)

      assert_receive :held, 1_000

      # Pool must still be alive after the close window — checkouts
      # reset the idle counter.
      refute_receive {:DOWN, ^ref, :process, ^pool_pid, _}, 200

      Task.await(holder, 1_000)
      GenServer.stop(sweeper)
    end

    test "a caller killed mid-transaction doesn't wedge the pool busy forever (W8.8)" do
      # `mark_idle` runs in `transaction/3`'s after block — a brutal kill of
      # the caller skips it, leaving the busy count stuck > 0. Pre-fix the
      # sweeper refused to reap that pool for the rest of the node's life.
      {port, _listener} = accept_only_upstream()

      {:ok, sweeper} =
        H1PoolSweeper.start_link(check_ms: 30, close_ms: 90, name: :sweeper_test_killed)

      {:ok, pool_pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      ref = Process.monitor(pool_pid)
      barrier = self()

      caller =
        spawn(fn ->
          H1ConnectionPool.transaction(pool_pid, fn conn ->
            send(barrier, :held)
            :timer.sleep(:infinity)
            {:ok, :ok, conn}
          end)
        end)

      assert_receive :held, 1_000
      Process.exit(caller, :kill)

      # With the dead-caller busy row pruned, the idle sweep reaps the pool.
      assert_receive {:DOWN, ^ref, :process, ^pool_pid, _}, 1_000

      GenServer.stop(sweeper)
    end

    test "activity/busy rows for dead pools are pruned (W8.8)" do
      {port, _listener} = accept_only_upstream()

      {:ok, sweeper} =
        H1PoolSweeper.start_link(check_ms: 30, close_ms: 90, name: :sweeper_test_prune)

      {:ok, pool_pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      # Populate an activity row for the pool, then remove the pool the way
      # `stop_tenant/1` does — bypassing the sweeper's own terminate path.
      {:ok, _} = H1ConnectionPool.transaction(pool_pid, fn conn -> {:ok, :ok, conn} end)
      assert [{^pool_pid, _}] = :ets.lookup(:h1_pool_activity, pool_pid)

      ref = Process.monitor(pool_pid)

      _ =
        DynamicSupervisor.terminate_child(
          AlterneraProxy.Proxy.Streaming.H1PoolSupervisor,
          pool_pid
        )

      assert_receive {:DOWN, ^ref, :process, ^pool_pid, _}, 1_000

      # Pre-fix these rows leaked forever: the sweep only visits pools still
      # in the registry, and a dead pool is not.
      wait_until = fn pred ->
        Enum.reduce_while(1..50, :timeout, fn _, _ ->
          if pred.(), do: {:halt, :ok}, else: Process.sleep(20) && {:cont, :timeout}
        end)
      end

      assert wait_until.(fn -> :ets.lookup(:h1_pool_activity, pool_pid) == [] end) == :ok
      assert wait_until.(fn -> :ets.lookup(:h1_pool_busy, pool_pid) == [] end) == :ok

      GenServer.stop(sweeper)
    end

    test "pool with checkout-then-checkin within one tick survives" do
      {port, _listener} = accept_only_upstream()

      {:ok, sweeper} =
        H1PoolSweeper.start_link(check_ms: 30, close_ms: 90, name: :sweeper_test_reset)

      {:ok, pool_pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      ref = Process.monitor(pool_pid)

      # Pump in two transactions before the close window elapses.
      Enum.each(1..2, fn _ ->
        :timer.sleep(40)
        {:ok, _} = H1ConnectionPool.transaction(pool_pid, fn conn -> {:ok, :ok, conn} end)
      end)

      # Pool must still be alive — bursts of activity reset idle.
      refute_receive {:DOWN, ^ref, :process, ^pool_pid, _}, 50

      GenServer.stop(sweeper)
    end
  end
end
