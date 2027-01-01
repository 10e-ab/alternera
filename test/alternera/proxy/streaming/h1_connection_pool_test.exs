defmodule Alternera.Proxy.Streaming.H1ConnectionPoolTest do
  # async: false — the pools live in the node-wide `H1PoolRegistry`, and
  # async tests retire every pool on the node (`PoolManager.retire_all_pools/1`,
  # on an upstream CA change), which would swap a pool under a test that
  # holds it or asks for it twice.
  use ExUnit.Case, async: false

  import Alternera.TestHelpers, only: [assert_eventually: 1, assert_eventually: 2]

  alias Alternera.Proxy.PoolManager
  alias Alternera.Proxy.Streaming.{H1Connection, H1ConnectionPool, H1PoolRegistry, H1PoolSweeper}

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

  # The shard's count of callers in flight.
  defp in_flight(shard) do
    [key] = Registry.keys(H1PoolRegistry, shard)
    [{^shard, {in_flight, _size, _shards}}] = Registry.lookup(H1PoolRegistry, key)
    :atomics.get(in_flight, 1)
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

      # The registry drops the entry when it takes in the pool's exit.
      key = {nil, "127.0.0.1", port, :http, false, nil, PoolManager.generation(nil), 0}
      assert_eventually(fn -> assert [] = Registry.lookup(H1PoolRegistry, key) end)

      {:ok, pid2} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert pid2 != pid1
      assert Process.alive?(pid2)
    end
  end

  describe "a reverse site's pool" do
    test "each site gets its own pool for the same origin, apart from the forward one" do
      {port, _, _} = accept_only_upstream()
      site = [reverse_trusted?: true, size: 2]

      {:ok, forward} = H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http, size: 2)

      {:ok, site_a} =
        H1ConnectionPool.acquire(
          "tenant-a",
          "127.0.0.1",
          port,
          :http,
          [reverse_site_id: "site-a"] ++ site
        )

      {:ok, site_b} =
        H1ConnectionPool.acquire(
          "tenant-a",
          "127.0.0.1",
          port,
          :http,
          [reverse_site_id: "site-b"] ++ site
        )

      {:ok, site_a_again} =
        H1ConnectionPool.acquire(
          "tenant-a",
          "127.0.0.1",
          port,
          :http,
          [reverse_site_id: "site-a"] ++ site
        )

      assert length(Enum.uniq([forward, site_a, site_b])) == 3
      assert site_a_again == site_a
    end

    test "a new size moves the site to a new pool" do
      {port, _, _} = accept_only_upstream()
      opts = [reverse_trusted?: true, reverse_site_id: "site-a"]

      {:ok, small} =
        H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http, [size: 2] ++ opts)

      {:ok, large} =
        H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http, [size: 3] ++ opts)

      assert small != large
    end

    test "a site id on an untrusted dial is ignored: it is a forward request's pool" do
      {port, _, _} = accept_only_upstream()

      {:ok, forward} = H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http, size: 2)

      {:ok, moved} =
        H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http,
          size: 2,
          reverse_site_id: "site-a"
        )

      assert moved == forward
    end

    test "the site's pool holds as many connections as its size" do
      {port, _, _} = accept_only_upstream()

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-a", "127.0.0.1", port, :http,
          size: 2,
          reverse_trusted?: true,
          reverse_site_id: "site-a"
        )

      holders = for _ <- 1..2, do: hold_worker(pool)

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 20)

      Enum.each(holders, &release_worker/1)
    end
  end

  describe "checkout telemetry" do
    setup do
      handler = "pool-checkout-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach_many(
        handler,
        [
          [:alternera, :pool, :checkout],
          [:alternera, :streaming, :h1_pool, :checkout_full]
        ],
        fn
          [_, _, :checkout], measurements, meta, _ ->
            send(parent, {:checkout, measurements, meta})

          [_, _, _, :checkout_full], _measurements, meta, _ ->
            send(parent, {:checkout_full, meta})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "reports the time a checkout waited in the pool's queue" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      meta = %{tenant_id: "tenant-a"}

      holder = hold_worker(pool, checkout_meta: meta)
      assert_receive {:checkout, %{duration: _}, ^meta}

      waiter =
        Task.async(fn ->
          H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ran, conn} end, 5_000,
            checkout_meta: meta
          )
        end)

      # In the pool's queue from here on, so it waits at least the sleep.
      await_queued(pool, 1)
      Process.sleep(50)
      release_worker(holder)

      assert {:ok, :ran} = Task.await(waiter, 5_000)
      assert_receive {:checkout, %{duration: waited}, ^meta}
      assert waited >= 50_000
    end

    test "a checkout that times out counts as checkout_full, not as a wait" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      meta = %{tenant_id: "tenant-a"}

      holder = hold_worker(pool)

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 20,
                 checkout_meta: meta
               )

      # Both events are emitted in the calling process, before
      # `transaction/4` returns: one that came would be here already.
      assert_received {:checkout_full, ^meta}
      refute_received {:checkout, _, _}
      release_worker(holder)
    end

    test "a {:retry, _} transaction is one wait sample" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      meta = %{tenant_id: "tenant-a"}
      runs = :counters.new(1, [])

      assert {:ok, :second} =
               H1ConnectionPool.transaction(
                 pool,
                 fn conn ->
                   :counters.add(runs, 1, 1)

                   if :counters.get(runs, 1) == 1,
                     do: {:retry, :stale},
                     else: {:ok, :second, conn}
                 end,
                 5_000,
                 checkout_meta: meta
               )

      # Emitted in this process, before `transaction/4` returns.
      assert_received {:checkout, _, ^meta}
      refute_received {:checkout, _, _}
    end

    test "a checkout a deadline shortened ends there and is no checkout_full" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      meta = %{tenant_id: "tenant-a"}

      holder = hold_worker(pool)
      started = System.monotonic_time(:millisecond)

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 5_000,
                 checkout_meta: meta,
                 deadline: started + 20
               )

      assert System.monotonic_time(:millisecond) - started < 1_000
      # Emitted in this process, before `transaction/4` returns.
      refute_received {:checkout_full, _}
      release_worker(holder)
    end

    test "the checkout after a {:retry, _} gets only what is left of the deadline" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 2)
      holder = hold_worker(pool)
      parent = self()
      started = System.monotonic_time(:millisecond)

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(
                 pool,
                 fn _conn ->
                   # Queue a holder for the worker this run gives back, so the
                   # retry's checkout finds the pool full.
                   queued =
                     spawn(fn ->
                       H1ConnectionPool.transaction(
                         pool,
                         fn conn ->
                           send(parent, :queued_holds)

                           receive do
                             :release -> {:ok, :ok, conn}
                           after
                             5_000 -> {:ok, :ok, conn}
                           end
                         end,
                         5_000
                       )
                     end)

                   send(parent, {:queued, queued})
                   # The queued holder is in the pool's queue before this
                   # run gives its worker back.
                   await_queued(pool, 1)
                   Process.sleep(max(started + 400 - System.monotonic_time(:millisecond), 0))
                   {:retry, :stale}
                 end,
                 5_000,
                 deadline: started + 500
               )

      # A retry that waited the first checkout's 0.5 s again would end after
      # 0.9 s; what is left of the deadline is ~100 ms.
      assert System.monotonic_time(:millisecond) - started < 800
      assert_received :queued_holds
      assert_received {:queued, queued}
      send(queued, :release)
      release_worker(holder)
    end

    test "emits nothing without checkout_meta" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      assert {:ok, :ran} = H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ran, conn} end)
      # Emitted in this process, before `transaction/4` returns.
      refute_received {:checkout, _, _}

      holder = hold_worker(pool)

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 20)

      refute_received {:checkout_full, _}
      release_worker(holder)
    end
  end

  # A task holding one of `pool`'s workers until `release_worker/1`.
  defp hold_worker(pool, opts \\ []) do
    parent = self()

    task =
      Task.async(fn ->
        H1ConnectionPool.transaction(
          pool,
          fn conn ->
            send(parent, {:held, self()})

            receive do
              :release -> :ok
            after
              5_000 -> :ok
            end

            {:ok, :ok, conn}
          end,
          5_000,
          opts
        )
      end)

    assert_receive {:held, _}, 1_000
    task
  end

  # Waits until `n` checkouts wait in `pool`'s (NimblePool's) queue.
  defp await_queued(pool, n) do
    assert_eventually(fn -> assert :queue.len(:sys.get_state(pool).queue) == n end)
  end

  defp release_worker(task) do
    send(task.pid, :release)
    Task.await(task, 5_000)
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
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ok, conn} end, 20)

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

    test "returns {:error, :noproc} without running the fun when the pool was stopped" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      # `stop_tenant/1` on a settings save is the real-world path (a
      # `DynamicSupervisor.terminate_child`, i.e. a `:shutdown` exit). Other
      # tests leave nil-tenant pools behind, so only the lower bound is ours.
      assert H1ConnectionPool.stop_tenant(nil) >= 1
      refute Process.alive?(pool)

      test_pid = self()

      assert {:error, :noproc} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 send(test_pid, :fun_ran)
                 {:ok, :ran, conn}
               end)

      # The contract callers rely on for their re-acquire: nothing ran, so
      # nothing was sent upstream and a retry cannot duplicate a request.
      refute_received :fun_ran

      # Re-acquiring finds a fresh pool and the retry goes through.
      {:ok, fresh} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      assert fresh != pool
      assert {:ok, :ran} = H1ConnectionPool.transaction(fresh, fn conn -> {:ok, :ran, conn} end)
    end

    test "returns {:error, :noproc} when the pool dies while the checkout is queued" do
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

      waiter =
        Task.async(fn ->
          H1ConnectionPool.transaction(pool, fn conn -> {:ok, :queued_ran, conn} end, 5_000)
        end)

      # Once the waiter is in the pool's queue, tear the pool down under it.
      await_queued(pool, 1)
      Process.exit(pool, :kill)

      assert {:error, :noproc} = Task.await(waiter, 5_000)

      send(holder.pid, :release)
      Task.await(holder, 5_000)
    end

    test ":reacquire runs the fun exactly once on the pool it returns after a :noproc" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      Process.exit(pool, :kill)
      refute Process.alive?(pool)

      test_pid = self()

      reacquire = fn ->
        send(test_pid, :reacquired)
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)
      end

      assert {:ok, :ran} =
               H1ConnectionPool.transaction(
                 pool,
                 fn conn ->
                   send(test_pid, :fun_ran)
                   {:ok, :ran, conn}
                 end,
                 5_000,
                 reacquire: reacquire
               )

      assert_received :reacquired
      assert_received :fun_ran
      refute_received :fun_ran
    end

    test "a pool lost on the checkout after {:retry, _} is NOT reported as :noproc" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      # The fun ran once (the request may have reached the upstream) and asked
      # for a retry; the pool dies before the retry checkout. `:noproc` promises
      # nothing was sent, so this must surface as retry exhaustion instead —
      # and a `:reacquire` must NOT fire (that would re-send).
      result =
        H1ConnectionPool.transaction(
          pool,
          fn _conn ->
            Process.exit(pool, :kill)
            {:retry, :stale}
          end,
          5_000,
          reacquire: fn -> flunk("reacquire must not run after the fun already ran") end
        )

      assert {:error, {:retry_exhausted, {:pool_gone, :stale}}} = result
    end

    test "an exit raised inside the fun surfaces as {:error, reason}, never as :pool_full/:noproc" do
      {port, _, _} = accept_only_upstream()
      {:ok, pool} = H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1)

      # A dead GenServer called from inside the exchange fun exits with the
      # same `:noproc` atom the pool uses; a call timeout exits with `:timeout`.
      # Neither may be reported as a pool condition.
      assert {:error, {:noproc, {GenServer, :call, _}}} =
               H1ConnectionPool.transaction(pool, fn _conn ->
                 GenServer.call(:no_such_process_for_pool_test, :ping)
               end)

      assert {:error, {:timeout, {GenServer, :call, _}}} =
               H1ConnectionPool.transaction(pool, fn _conn ->
                 GenServer.call(spawn(fn -> Process.sleep(:infinity) end), :ping, 10)
               end)

      # The pool itself is intact after both.
      assert {:ok, :ran} = H1ConnectionPool.transaction(pool, fn conn -> {:ok, :ran, conn} end)
    end
  end

  describe "worker telemetry" do
    setup do
      handler_id = {:h1_worker_test, self()}
      parent = self()

      :telemetry.attach_many(
        handler_id,
        [
          [:alternera, :streaming, :h1_pool, :worker, :init],
          [:alternera, :streaming, :h1_pool, :worker, :init_failed],
          [:alternera, :streaming, :h1_pool, :worker, :terminate]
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
      assert_receive {:tel, [:alternera, :streaming, :h1_pool, :worker, :init], _,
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
      assert_receive {:tel, [:alternera, :streaming, :h1_pool, :worker, :terminate], _,
                      %{tenant_id: "tenant-tel-term"} = meta},
                     500

      assert meta.reason == :caller_closed
    end

    test "{:close, result, conn} closes the conn the caller dialed, once" do
      # Accepted in the transaction, before the close: a connection closed
      # while still in the backlog makes macOS's `accept` answer `:einval`
      # (it did, both with `accept_only_upstream/0`'s loop and after the
      # transaction).
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-tel-closed", "127.0.0.1", port, :http, size: 1)

      # The worker is checked out unconnected and dialed here, in the caller:
      # the pool's copy of it never learns the socket, so only the caller's
      # conn can close it (and its `outbound_connections` row).
      assert {:ok, upstream_sock} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, conn} = H1Connection.connect(conn)
                 {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                 {:close, upstream_sock, conn}
               end)

      # This test process is the caller and is still alive: the socket is
      # closed because the pool closed the caller's conn, not by an owner exit.
      assert {:error, :closed} = :gen_tcp.recv(upstream_sock, 0, 1_000)

      assert_receive {:tel, [:alternera, :streaming, :h1_pool, :worker, :terminate], _,
                      %{tenant_id: "tenant-tel-closed"} = meta},
                     500

      assert meta.reason == :caller_closed_conn
    end

    test "{:error, reason, conn} closes the conn the caller dialed, once, and surfaces the error" do
      # Accepted in the transaction: see the `{:close, result, conn}` test.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-tel-error", "127.0.0.1", port, :http, size: 1)

      test_pid = self()

      # A dial that succeeded, then a failure later in the exchange: the
      # conn that failed is the only copy that knows the socket.
      assert {:error, :upstream_went_away} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, conn} = H1Connection.connect(conn)
                 {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                 send(test_pid, {:upstream_sock, upstream_sock})
                 {:error, :upstream_went_away, conn}
               end)

      assert_received {:upstream_sock, upstream_sock}
      assert {:error, :closed} = :gen_tcp.recv(upstream_sock, 0, 1_000)

      assert_receive {:tel, [:alternera, :streaming, :h1_pool, :worker, :terminate], _,
                      %{tenant_id: "tenant-tel-error"} = meta},
                     500

      assert meta.reason == :caller_closed_conn
    end

    test "{:retry, reason, conn} closes the conn the caller dialed, once, and runs the fun again" do
      # Accepted in the transaction: see the `{:close, result, conn}` test.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-tel-retry", "127.0.0.1", port, :http, size: 1)

      test_pid = self()
      attempts = :counters.new(1, [])

      assert {:ok, :second_attempt} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 :counters.add(attempts, 1, 1)

                 case :counters.get(attempts, 1) do
                   1 ->
                     {:ok, conn} = H1Connection.connect(conn)
                     {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                     send(test_pid, {:upstream_sock, upstream_sock})
                     {:retry, :closed, conn}

                   2 ->
                     {:ok, :second_attempt, conn}
                 end
               end)

      # Closed before the retry ran, by the pool closing the caller's conn.
      assert_received {:upstream_sock, upstream_sock}
      assert {:error, :closed} = :gen_tcp.recv(upstream_sock, 0, 1_000)

      assert_receive {:tel, [:alternera, :streaming, :h1_pool, :worker, :terminate], _,
                      %{tenant_id: "tenant-tel-retry"} = meta},
                     500

      assert meta.reason == :caller_closed_conn
    end
  end

  describe "shards" do
    test "the split keeps the size and gives a shard at least four connections" do
      assert H1ConnectionPool.shard_sizes(1) == {1}
      assert H1ConnectionPool.shard_sizes(7) == {7}
      assert H1ConnectionPool.shard_sizes(8) == {4, 4}
      assert H1ConnectionPool.shard_sizes(16) == {4, 4, 4, 4}
      assert H1ConnectionPool.shard_sizes(18) == {5, 5, 4, 4}
      assert H1ConnectionPool.shard_sizes(32) == {4, 4, 4, 4, 4, 4, 4, 4}
      assert H1ConnectionPool.shard_sizes(1024) == Tuple.duplicate(128, 8)

      for size <- 1..300 do
        sizes = H1ConnectionPool.shard_sizes(size)
        assert Tuple.sum(sizes) == size
      end
    end

    test "callers past a shard's connections take the other shard's, up to the size" do
      {port, _, _} = accept_only_upstream()

      acquire = fn ->
        H1ConnectionPool.acquire("tenant-shards", "127.0.0.1", port, :http, size: 8)
      end

      # Eight callers, one after the other so each sees the ones before it
      # in flight: a pool of 8 is two shards of 4, and whichever shard a
      # caller's pid prefers, all eight get a connection.
      holders =
        for _ <- 1..8 do
          {:ok, shard} = acquire.()
          {shard, hold_worker(shard)}
        end

      shards = holders |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      assert length(shards) == 2
      assert holders |> Enum.frequencies_by(&elem(&1, 0)) |> Map.values() == [4, 4]

      # No ninth connection: with every shard full the caller waits on its own.
      {:ok, full} = acquire.()
      assert full in shards

      assert {:error, :pool_full} =
               H1ConnectionPool.transaction(full, fn conn -> {:ok, :ok, conn} end, 20)

      # The two shards are one pool to the inventory.
      assert [%{host: "127.0.0.1", port: ^port}] =
               Enum.filter(H1ConnectionPool.list_pools(), &(&1.tenant_id == "tenant-shards"))

      Enum.each(holders, fn {_shard, holder} -> release_worker(holder) end)

      # Released callers are no longer counted, so a shard is preferred again.
      assert_eventually(fn ->
        for shard <- shards do
          assert in_flight(shard) == 0
        end
      end)
    end

    test "callers that picked the same shard together still all get a connection" do
      {port, _, _} = accept_only_upstream()
      test = self()

      acquire = fn ->
        H1ConnectionPool.acquire("tenant-shard-race", "127.0.0.1", port, :http, size: 16)
      end

      # All sixteen acquire before any of them is counted in flight, so each
      # gets the shard its pid prefers, however many others did: the
      # transaction moves the ones past a shard's four connections.
      callers =
        for _ <- 1..16 do
          spawn_link(fn ->
            {:ok, shard} = acquire.()
            send(test, {:acquired, self()})

            receive do
              :go -> :ok
            end

            result =
              H1ConnectionPool.transaction(
                shard,
                fn conn ->
                  send(test, {:holding, self()})

                  receive do
                    :release -> {:ok, :done, conn}
                  end
                end,
                200,
                reacquire: acquire
              )

            send(test, {:result, self(), result})
          end)
        end

      for caller <- callers, do: assert_receive({:acquired, ^caller}, 1_000)
      Enum.each(callers, &send(&1, :go))
      for caller <- callers, do: assert_receive({:holding, ^caller}, 1_000)

      Enum.each(callers, &send(&1, :release))
      for caller <- callers, do: assert_receive({:result, ^caller, {:ok, :done}}, 1_000)
    end

    test "a caller killed in its transaction stops counting once the sweeper sees it" do
      {port, _, _} = accept_only_upstream()
      test = self()

      {:ok, shard} =
        H1ConnectionPool.acquire("tenant-shard-killed", "127.0.0.1", port, :http, size: 4)

      caller =
        spawn(fn ->
          H1ConnectionPool.transaction(shard, fn _conn ->
            send(test, :holding)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :holding, 1_000
      assert in_flight(shard) == 1

      ref = Process.monitor(caller)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, _}, 1_000

      # The `after` block never ran. The sweeper's busy test prunes the dead
      # caller's row and gives its place back, once however often it is asked.
      assert H1PoolSweeper.idle?(shard)
      assert H1PoolSweeper.idle?(shard)
      assert in_flight(shard) == 0
    end

    test "a pool's shards are one pool to the tenant's bound, evicted together" do
      tenant = "tenant-shard-bound"
      {port_a, _, _} = accept_only_upstream()
      {port_b, _, _} = accept_only_upstream()
      {port_c, _, _} = accept_only_upstream()
      acquire = &H1ConnectionPool.acquire(tenant, "127.0.0.1", &1, :http, size: 8, max_pools: 2)

      # Both shards of the first pool, then a second pool: three processes,
      # two pools, and the bound of two evicts nothing.
      holders =
        for _ <- 1..8 do
          {:ok, shard} = acquire.(port_a)
          {shard, hold_worker(shard)}
        end

      shards_a = holders |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      assert length(shards_a) == 2
      Enum.each(holders, fn {_shard, holder} -> release_worker(holder) end)
      assert_eventually(fn -> assert Enum.all?(shards_a, &H1PoolSweeper.idle?/1) end)

      # Last use is kept in whole milliseconds, and two pools used within the
      # same one are evicted in the order of their ports: let it pass.
      Process.sleep(2)

      {:ok, pool_b} = acquire.(port_b)
      assert Enum.all?(shards_a, &Process.alive?/1)

      # A third pool takes the place of the least recently used one, whole.
      refs = Enum.map(shards_a, &Process.monitor/1)
      H1PoolSweeper.mark_activity(pool_b)
      {:ok, _pool_c} = acquire.(port_c)

      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 1_000)
      assert Process.alive?(pool_b)
    end

    test "callers one after the other share one shard, whichever processes they are" do
      {port, _, _} = accept_only_upstream()

      # A shard is spawned only when no running one has a connection to
      # spare, so a pool that is never busier than one shard's connections
      # stays one process, and its callers reuse the same connections.
      pids =
        for _ <- 1..12 do
          Task.await(
            Task.async(fn ->
              {:ok, shard} =
                H1ConnectionPool.acquire("tenant-shard-quiet", "127.0.0.1", port, :http)

              {:ok, :ok} = H1ConnectionPool.transaction(shard, fn conn -> {:ok, :ok, conn} end)
              shard
            end)
          )
        end

      assert [_one] = Enum.uniq(pids)
    end

    test "a caller keeps to one shard while it has a connection to spare" do
      {port, _, _} = accept_only_upstream()

      pids =
        for _ <- 1..5 do
          {:ok, pid} = H1ConnectionPool.acquire("tenant-shard-own", "127.0.0.1", port, :http)
          pid
        end

      assert [_one] = Enum.uniq(pids)
    end
  end

  describe "returning a connection" do
    test "the caller hands the socket to the pool, which watches it once it has idled" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-return", "127.0.0.1", port, :http, size: 1)

      assert {:ok, {socket, upstream_sock}} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, conn} = H1Connection.connect(conn)
                 {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                 {:ok, {conn.socket, upstream_sock}, conn}
               end)

      assert {:connected, ^pool} = :erlang.port_info(socket, :connected)
      assert {:ok, [active: false]} = :inet.getopts(socket, [:active])

      # A connection that has not idled long is left alone.
      send(pool, :watch_idle)
      :sys.get_state(pool)
      assert {:ok, [active: false]} = :inet.getopts(socket, [:active])

      assert_eventually(
        fn -> assert {:ok, [active: :once]} = :inet.getopts(socket, [:active]) end,
        timeout: 5_000
      )

      # The upstream closes the idle connection: the pool hears of it and
      # drops the worker, before anybody asks for it.
      :ok = :gen_tcp.close(upstream_sock)
      assert_eventually(fn -> assert :erlang.port_info(socket) == :undefined end)

      assert {:ok, nil} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, conn.socket, conn} end)
    end

    test "a watched connection is passive again for its next caller" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-return-watched", "127.0.0.1", port, :http, size: 1)

      {:ok, socket} =
        H1ConnectionPool.transaction(pool, fn conn ->
          {:ok, conn} = H1Connection.connect(conn)
          {:ok, conn.socket, conn}
        end)

      assert_eventually(
        fn -> assert {:ok, [active: :once]} = :inet.getopts(socket, [:active]) end,
        timeout: 5_000
      )

      assert {:ok, {^socket, {:ok, [active: false]}}} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, {conn.socket, :inet.getopts(conn.socket, [:active])}, conn}
               end)
    end

    test "a connection the upstream closed just before or after the checkin is not reused" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-return-race", "127.0.0.1", port, :http, size: 1)

      # Nobody tells the pool of the close: it does not watch the connection
      # yet. The checkout after it finds the socket closed and dials.
      assert {:ok, :done} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, conn} = H1Connection.connect(conn)
                 {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                 :ok = :gen_tcp.close(upstream_sock)
                 Process.sleep(50)
                 {:ok, :done, conn}
               end)

      assert {:ok, nil} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, conn.socket, conn} end)
    end

    test "a connection the upstream closed before it was returned is not kept" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {:ok, pool} =
        H1ConnectionPool.acquire("tenant-return-closed", "127.0.0.1", port, :http, size: 1)

      assert {:ok, :done} =
               H1ConnectionPool.transaction(pool, fn conn ->
                 {:ok, conn} = H1Connection.connect(conn)
                 {:ok, upstream_sock} = :gen_tcp.accept(listener, 1_000)
                 :ok = :gen_tcp.close(upstream_sock)
                 :ok = :gen_tcp.close(conn.socket)
                 {:ok, :done, conn}
               end)

      # The socket could not be handed to the pool (`transfer_to/2` answers an
      # error for a closed one), so the caller closed the conn and checked it
      # in as closed: the exchange's result stands, the worker is gone, and
      # the next checkout gets one that was never dialed.
      assert {:ok, nil} =
               H1ConnectionPool.transaction(pool, fn conn -> {:ok, conn.socket, conn} end)
    end
  end

  describe "registry" do
    test "the pool's registry entry is auto-removed when the pool exits" do
      {port, _, _} = accept_only_upstream()

      # Key includes the feature-026 `reverse_trusted?` element (false = the
      # normal/forward path) and ends with the tenant's pool generation (0
      # until a settings save recreates the pools; for no tenant, until a
      # trust change retires every pool), then the shard: a pool of one
      # connection is one shard, 0.
      key = {nil, "127.0.0.1", port, :http, false, nil, PoolManager.generation(nil), 0}

      {:ok, pid} =
        H1ConnectionPool.acquire(nil, "127.0.0.1", port, :http, size: 1, max_overflow: 0)

      assert [{^pid, _}] = Registry.lookup(H1PoolRegistry, key)

      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

      # The registry drops the entry when it takes in the pool's exit.
      assert_eventually(fn -> assert [] = Registry.lookup(H1PoolRegistry, key) end)
    end
  end
end
