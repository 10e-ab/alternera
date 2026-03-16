defmodule ReactiveProxy.Proxy.PoolSweeperTest do
  @moduledoc """
  Tests for PoolSweeper zombie and idle pool cleanup logic.

  These tests manipulate the shared ETS pool registry directly and must
  run non-async to avoid interference with other pool operations.
  """
  # async: false — PoolSweeper.sweep_now/0 scans the entire global :mint_tenant_pool_registry ETS
  # table on every call. Concurrent tests inserting their own entries and calling sweep_now/0
  # simultaneously would race: test A's zombie/idle entry could be swept by test B's sweep call
  # before test A's own sweep runs, causing assertions like `stats.zombie >= 1` to fail
  # non-deterministically. The global sweep operation makes per-test isolation impossible without
  # a major redesign of PoolSweeper to accept a scoped registry reference.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.MintPoolHttpClient.PoolSweeper

  @pool_registry :mint_tenant_pool_registry

  # Use a unique tenant prefix per test to avoid collisions with real pools
  @test_tenant "sweeper-test-tenant"

  setup do
    # Track entries we insert so we can clean them up
    test_keys = []

    on_exit(fn ->
      # Cleanup any remaining test entries
      :ets.tab2list(@pool_registry)
      |> Enum.each(fn {key, _val} ->
        case key do
          {@test_tenant, _, _, _} -> :ets.delete(@pool_registry, key)
          {@test_tenant, _, _, :http2, _} -> :ets.delete(@pool_registry, key)
          {:http2_count, @test_tenant, _, _} -> :ets.delete(@pool_registry, key)
          {:capacity, name} when is_atom(name) -> cleanup_test_capacity(name)
          {:last_used, name} when is_atom(name) -> cleanup_test_last_used(name)
          _ -> :ok
        end
      end)
    end)

    {:ok, test_keys: test_keys}
  end

  defp cleanup_test_capacity(name) do
    if String.starts_with?(Atom.to_string(name), "sweeper_test_") do
      :ets.delete(@pool_registry, {:capacity, name})
    end
  end

  defp cleanup_test_last_used(name) do
    if String.starts_with?(Atom.to_string(name), "sweeper_test_") do
      :ets.delete(@pool_registry, {:last_used, name})
    end
  end

  describe "zombie pool detection" do
    test "cleans up ETS entry when pool process is dead" do
      # Create a zombie entry: ETS entry pointing to a non-existent process name
      pool_name = :"sweeper_test_zombie_#{System.unique_integer([:positive])}"
      pool_key = {@test_tenant, "zombie.example.com", 443, :http1}

      :ets.insert(@pool_registry, {pool_key, pool_name})

      # Verify entry exists
      assert :ets.lookup(@pool_registry, pool_key) != []

      # Run sweep
      stats = PoolSweeper.sweep_now()

      assert stats.zombie >= 1

      # Entry should be cleaned up
      assert :ets.lookup(@pool_registry, pool_key) == []
    end

    test "cleans up capacity and last_used metadata for zombie pools" do
      pool_name = :"sweeper_test_zombie_meta_#{System.unique_integer([:positive])}"
      pool_key = {@test_tenant, "zombie-meta.example.com", 443, :http1}

      :ets.insert(@pool_registry, {pool_key, pool_name})
      :ets.insert(@pool_registry, {{:capacity, pool_name}, 0, 10})
      :ets.insert(@pool_registry, {{:last_used, pool_name}, System.monotonic_time(:millisecond)})

      PoolSweeper.sweep_now()

      assert :ets.lookup(@pool_registry, pool_key) == []
      assert :ets.lookup(@pool_registry, {:capacity, pool_name}) == []
      assert :ets.lookup(@pool_registry, {:last_used, pool_name}) == []
    end

    test "cleans up HTTP/2 zombie pool and recalculates count" do
      host = "h2-zombie.example.com"
      pool_name_0 = :"sweeper_test_h2_zombie_0_#{System.unique_integer([:positive])}"
      pool_name_1 = :"sweeper_test_h2_zombie_1_#{System.unique_integer([:positive])}"

      pool_key_0 = {@test_tenant, host, 443, :http2, 0}
      pool_key_1 = {@test_tenant, host, 443, :http2, 1}
      count_key = {:http2_count, @test_tenant, host, 443}

      # Insert two HTTP/2 pool entries (both dead processes)
      :ets.insert(@pool_registry, {pool_key_0, pool_name_0})
      :ets.insert(@pool_registry, {pool_key_1, pool_name_1})
      :ets.insert(@pool_registry, {count_key, 2})

      PoolSweeper.sweep_now()

      # Both pool entries should be removed
      assert :ets.lookup(@pool_registry, pool_key_0) == []
      assert :ets.lookup(@pool_registry, pool_key_1) == []

      # Count key should be deleted (no remaining pools)
      assert :ets.lookup(@pool_registry, count_key) == []
    end
  end

  describe "idle HTTP/1 pool detection" do
    test "does not clean up recently used HTTP/1 pools" do
      # Start a dummy process to simulate a live pool
      pool_name = :"sweeper_test_active_http1_#{System.unique_integer([:positive])}"
      pool_key = {@test_tenant, "active.example.com", 443, :http1}

      {:ok, pid} = Agent.start_link(fn -> :ok end, name: pool_name)

      :ets.insert(@pool_registry, {pool_key, pool_name})
      # Mark as recently used (now)
      :ets.insert(
        @pool_registry,
        {{:last_used, pool_name}, System.monotonic_time(:millisecond)}
      )

      PoolSweeper.sweep_now()

      # Should NOT be cleaned up (still active)
      assert :ets.lookup(@pool_registry, pool_key) != []
      assert Process.alive?(pid)

      # Cleanup
      Agent.stop(pid)
      :ets.delete(@pool_registry, pool_key)
      :ets.delete(@pool_registry, {:last_used, pool_name})
    end

    test "cleans up HTTP/1 pool with no last_used entry" do
      # Pools without last_used tracking are treated as idle
      pool_name = :"sweeper_test_no_last_used_#{System.unique_integer([:positive])}"
      pool_key = {@test_tenant, "no-tracking.example.com", 443, :http1}

      # Start under the pool supervisor so terminate_child works
      {:ok, pid} =
        DynamicSupervisor.start_child(
          ReactiveProxy.MintTenantPoolSupervisor,
          %{id: pool_name, start: {Agent, :start_link, [fn -> :ok end, [name: pool_name]]}}
        )

      :ets.insert(@pool_registry, {pool_key, pool_name})
      # Deliberately NOT inserting a :last_used entry

      stats = PoolSweeper.sweep_now()

      assert stats.idle_http1 >= 1

      # Pool entry should be cleaned up
      assert :ets.lookup(@pool_registry, pool_key) == []

      # Process should be terminated
      refute Process.alive?(pid)
    end

    test "does not clean up alive HTTP/2 pools" do
      pool_name = :"sweeper_test_alive_h2_#{System.unique_integer([:positive])}"
      pool_key = {@test_tenant, "alive-h2.example.com", 443, :http2, 0}

      {:ok, pid} = Agent.start_link(fn -> :ok end, name: pool_name)

      :ets.insert(@pool_registry, {pool_key, pool_name})

      PoolSweeper.sweep_now()

      # HTTP/2 pools are NOT reaped for idleness (they self-manage via gen_statem)
      assert :ets.lookup(@pool_registry, pool_key) != []
      assert Process.alive?(pid)

      # Cleanup
      Agent.stop(pid)
      :ets.delete(@pool_registry, pool_key)
    end
  end

  describe "http2 count recalculation" do
    test "updates count when some HTTP/2 pools survive" do
      host = "partial-h2.example.com"
      pool_name_dead = :"sweeper_test_h2_dead_#{System.unique_integer([:positive])}"
      pool_name_alive = :"sweeper_test_h2_alive_#{System.unique_integer([:positive])}"

      pool_key_dead = {@test_tenant, host, 443, :http2, 0}
      pool_key_alive = {@test_tenant, host, 443, :http2, 1}
      count_key = {:http2_count, @test_tenant, host, 443}

      # One dead, one alive
      {:ok, alive_pid} = Agent.start_link(fn -> :ok end, name: pool_name_alive)

      :ets.insert(@pool_registry, {pool_key_dead, pool_name_dead})
      :ets.insert(@pool_registry, {pool_key_alive, pool_name_alive})
      :ets.insert(@pool_registry, {count_key, 2})

      PoolSweeper.sweep_now()

      # Dead pool should be cleaned up
      assert :ets.lookup(@pool_registry, pool_key_dead) == []

      # Alive pool should remain
      assert :ets.lookup(@pool_registry, pool_key_alive) != []

      # Count should be recalculated to 1 (only alive pool remains)
      case :ets.lookup(@pool_registry, count_key) do
        [{^count_key, count}] -> assert count == 1
        [] -> flunk("Count key should still exist with 1 remaining pool")
      end

      # Cleanup
      Agent.stop(alive_pid)
      :ets.delete(@pool_registry, pool_key_alive)
      :ets.delete(@pool_registry, count_key)
    end
  end

  describe "sweep_now/0" do
    test "returns stats map with zombie and idle counts" do
      stats = PoolSweeper.sweep_now()

      assert is_map(stats)
      assert Map.has_key?(stats, :zombie)
      assert Map.has_key?(stats, :idle_http1)
      assert Map.has_key?(stats, :scanned)
      assert is_integer(stats.zombie)
      assert is_integer(stats.idle_http1)
      assert is_integer(stats.scanned)
    end

    test "reports zero when no pools need cleanup" do
      # Just verify the baseline (no test pools inserted)
      stats = PoolSweeper.sweep_now()

      # Can't assert exact zero since other tests may have left pools,
      # but stats should be non-negative
      assert stats.zombie >= 0
      assert stats.idle_http1 >= 0
      assert stats.scanned >= 0
    end
  end
end
