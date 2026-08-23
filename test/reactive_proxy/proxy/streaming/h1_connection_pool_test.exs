defmodule ReactiveProxy.Proxy.Streaming.H1ConnectionPoolTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool, H1PoolRegistry}

  # ── helpers ────────────────────────────────────────────────────────────

  # A minimal TCP "upstream": accepts inbound connections and parks them
  # (no responses needed — pool tests only exercise checkout/checkin, not
  # full HTTP exchanges; H1Connection has its own test suite for that).
  # Returns {port, listener_pid}; listener_pid links to the test process
  # so it dies on test exit.
  defp accept_only_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()

    pid =
      spawn_link(fn ->
        loop_accept(listener, parent)
      end)

    {port, pid, listener}
  end

  defp loop_accept(listener, parent) do
    case :gen_tcp.accept(listener, 5_000) do
      {:ok, sock} ->
        send(parent, {:accepted, sock})
        # Hand the socket to the parent so it doesn't auto-close when
        # this process exits. Then loop for the next connect.
        :ok = :gen_tcp.controlling_process(sock, parent)
        loop_accept(listener, parent)

      {:error, :timeout} ->
        loop_accept(listener, parent)

      {:error, :closed} ->
        :ok
    end
  end

  # ── tests ──────────────────────────────────────────────────────────────

  describe "acquire/5" do
    test "returns a pool pid for a new key" do
      {port, _listener_pid, _listener} = accept_only_upstream()

      assert {:ok, pool_pid} =
               H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert is_pid(pool_pid)
      assert Process.alive?(pool_pid)
    end

    test "is idempotent — same key returns same pool pid" do
      {port, _, _} = accept_only_upstream()

      {:ok, pid1} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      {:ok, pid2} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert pid1 == pid2
    end

    test "distinct keys spawn distinct pools" do
      {port_a, _, _} = accept_only_upstream()
      {port_b, _, _} = accept_only_upstream()

      {:ok, pid_a} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port_a, :http, size: 1, max_overflow: 0)

      {:ok, pid_b} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port_b, :http, size: 1, max_overflow: 0)

      assert pid_a != pid_b
    end

    test "tenant_id is part of the key — same host/port/scheme but different tenants get distinct pools" do
      {port, _, _} = accept_only_upstream()

      {:ok, pid_a} =
        H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      {:ok, pid_b} =
        H1ConnectionPool.acquire("tenant-b", "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert pid_a != pid_b
    end

    test "concurrent acquire for a brand-new key spawns ONE pool (race)" do
      {port, _, _} = accept_only_upstream()

      tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http,
              size: 1,
              max_overflow: 0
            )
          end)
        end

      results = Task.await_many(tasks, 5_000)

      pids =
        Enum.map(results, fn
          {:ok, pid} -> pid
          other -> flunk("acquire returned #{inspect(other)}")
        end)

      assert length(Enum.uniq(pids)) == 1
    end

    test "after a pool crashes, the registry entry is cleaned up and a fresh pool is spawned" do
      {port, _, _} = accept_only_upstream()

      {:ok, pid1} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      ref = Process.monitor(pid1)
      Process.exit(pid1, :kill)

      assert_receive {:DOWN, ^ref, :process, ^pid1, _}, 1_000

      # Give the registry a moment to flush the entry.
      :timer.sleep(50)

      {:ok, pid2} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert pid2 != pid1
      assert Process.alive?(pid2)
    end
  end

  describe "transaction/3" do
    test "checks out an H1Connection struct, runs the fun, returns {:ok, result}" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      assert {:ok, :ran} =
               H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
                 assert conn.host == "127.0.0.1"
                 {:ok, :ran, conn}
               end)
    end

    test "returns {:error, :pool_full} when pool exhausted within checkout timeout" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      barrier = self()

      holder =
        Task.async(fn ->
          H1ConnectionPool.transaction(pool, fn conn ->
            send(barrier, :held)

            receive do
              :release -> :ok
            after
              5_000 -> :ok
            end

            {:ok, :ok, conn}
          end)
        end)

      assert_receive :held, 1_000

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 100)

      send(holder.pid, :release)
      Task.await(holder, 5_000)
    end

    test "{:close, _} return drops the worker from the pool" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      assert {:ok, :went_bad} =
               H1ConnectionPool.transaction(pool, fn _conn -> {:close, :went_bad} end)
    end

    test "{:error, _} return drops the worker AND surfaces the error" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      assert {:error, :something} =
               H1ConnectionPool.transaction(pool, fn _conn -> {:error, :something} end)
    end
  end

  describe "worker telemetry" do
    setup do
      handler_id = {:h1_worker_test, self()}
      parent = self()

      :telemetry.attach_many(
        handler_id,
        [
          [:reactive_proxy, :streaming, :h1_pool, :worker, :init],
          [:reactive_proxy, :streaming, :h1_pool, :worker, :init_failed],
          [:reactive_proxy, :streaming, :h1_pool, :worker, :terminate]
        ],
        fn name, measurements, meta, _ ->
          send(parent, {:tel, name, measurements, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
      :ok
    end

    test "emits :worker, :init when a worker is created (lazy mode, no connect required)" do
      {port, _, _} = accept_only_upstream()

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-tel", "127.0.0.1", port, :http, size: 1)

      # NimblePool with lazy: true defers init_worker until first checkout —
      # so a transaction is needed to trigger it.
      _ =
        H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
          {:ok, :ok, conn}
        end)

      # Match this pool's tenant IN THE PATTERN: the handler is attached
      # globally, so a pool from another test in this module can emit its
      # own worker event first (a killed pool's workers terminate whenever
      # their upstream listener dies). Asserting on the first event to
      # arrive made this test order-dependent.
      assert_receive {:tel, [:reactive_proxy, :streaming, :h1_pool, :worker, :init], _,
                      %{tenant_id: "tenant-tel"} = meta},
                     500

      assert meta.host == "127.0.0.1"
      assert meta.port == port
      assert meta.scheme == :http
      assert is_pid(meta.pool_pid)
    end

    test "emits :worker, :terminate with :reason when a worker is dropped via transaction :close" do
      {port, _, _} = accept_only_upstream()

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-tel-term", "127.0.0.1", port, :http, size: 1)

      # Returning :close from transaction tells NimblePool to drop the
      # worker — that calls terminate_worker(:close, payload, _) on the
      # pool process, which emits our telemetry. This is a deterministic
      # terminate path; killing the pool with Process.exit/2 doesn't
      # always run the worker callback before the GenServer is gone.
      _ = H1ConnectionPool.transaction(pool, fn _conn -> {:close, :ok} end)

      # This pool's tenant is part of the pattern — see the :init test.
      assert_receive {:tel, [:reactive_proxy, :streaming, :h1_pool, :worker, :terminate], _,
                      %{tenant_id: "tenant-tel-term"} = meta},
                     500

      assert meta.reason == :caller_closed
    end
  end

  describe "registry" do
    test "the pool's registry entry is auto-removed when the pool exits" do
      {port, _, _} = accept_only_upstream()

      # Key includes the feature-026 `reverse_trusted?` element (false = the
      # normal/forward path).
      key = {nil, "127.0.0.1", port, :http, false, nil}

      {:ok, pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert [{^pid, _}] = Registry.lookup(H1PoolRegistry, key)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      :timer.sleep(50)
      assert [] = Registry.lookup(H1PoolRegistry, key)
    end
  end
end
