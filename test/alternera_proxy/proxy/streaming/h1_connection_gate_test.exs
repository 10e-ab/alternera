defmodule AlterneraProxy.Proxy.Streaming.H1ConnectionGateTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Proxy.Streaming.H1Connection

  # The gate reads its config per call, so per-test app-env overrides work.
  defp put_gate_env(max, wait_ms) do
    old_max = Application.get_env(:alternera_proxy, :tls_connect_gate_max_concurrent)
    old_wait = Application.get_env(:alternera_proxy, :tls_connect_gate_wait_ms)
    Application.put_env(:alternera_proxy, :tls_connect_gate_max_concurrent, max)
    Application.put_env(:alternera_proxy, :tls_connect_gate_wait_ms, wait_ms)

    on_exit(fn ->
      restore = fn
        key, nil -> Application.delete_env(:alternera_proxy, key)
        key, val -> Application.put_env(:alternera_proxy, key, val)
      end

      restore.(:tls_connect_gate_max_concurrent, old_max)
      restore.(:tls_connect_gate_wait_ms, old_wait)
    end)
  end

  test "bounds concurrent executions to the configured cap and completes all callers" do
    put_gate_env(8, 5_000)

    # observed[1] = current in-gate count, observed[2] = high-water mark
    observed = :atomics.new(2, signed: true)

    results =
      1..200
      |> Task.async_stream(
        fn _ ->
          H1Connection.with_tls_connect_gate(fn ->
            now = :atomics.add_get(observed, 1, 1)

            # ratchet the high-water mark
            prev = :atomics.get(observed, 2)
            if now > prev, do: :atomics.compare_exchange(observed, 2, prev, now)

            Process.sleep(10)
            :atomics.sub(observed, 1, 1)
            {:ok, :connected}
          end)
        end,
        max_concurrency: 100,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, res} -> res end)

    assert Enum.all?(results, &(&1 == {:ok, :connected}))
    high_water = :atomics.get(observed, 2)
    assert high_water <= 8, "gate admitted #{high_water} concurrent callers (cap 8)"
    # No lower-bound assertion on high_water: on a CPU-starved box the
    # tasks can serialize (high_water == 1), which is legal gate behavior —
    # asserting "some concurrency" was an intermittent full-suite flake.
  end

  test "sheds with :connect_gate_timeout when the cap stays saturated past the deadline" do
    put_gate_env(1, 100)

    holder =
      Task.async(fn ->
        H1Connection.with_tls_connect_gate(fn ->
          # Only has to outlast the shed call, which starts at t=50ms and
          # returns at t=150ms (the 100ms gate deadline above). 250ms keeps a
          # wide margin without the test paying for the rest of the hold.
          Process.sleep(250)
          {:ok, :held}
        end)
      end)

    # let the holder occupy the single slot
    Process.sleep(50)

    assert {:error, :connect_gate_timeout} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :never_runs} end)

    assert {:ok, :held} = Task.await(holder)
  end

  # A Request step's call dials under its deadline (`put_dial_deadline/2`):
  # the wait for a slot ends there, well before the gate's own wait.
  test "a dial deadline ends the wait for a slot before the gate's own wait" do
    put_gate_env(1, 5_000)
    test = self()

    holder =
      Task.async(fn ->
        H1Connection.with_tls_connect_gate(fn ->
          send(test, :holding)

          receive do
            :release -> {:ok, :held}
          end
        end)
      end)

    assert_receive :holding
    handler = "gate-dial-deadline-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera_proxy, :streaming, :tls_connect_gate, :shed],
      fn _event, _measurements, _meta, pid -> send(pid, :gate_shed) end,
      test
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    started = System.monotonic_time(:millisecond)

    log =
      capture_log(fn ->
        assert {:error, :connect_gate_timeout} =
                 H1Connection.with_tls_connect_gate(
                   fn -> {:ok, :never_runs} end,
                   nil,
                   started + 100
                 )
      end)

    assert System.monotonic_time(:millisecond) - started < 1_000
    # The dial's deadline ended the wait, not the gate: no shed counted.
    refute_received :gate_shed
    refute log =~ "shedding connect"

    send(holder.pid, :release)
    assert {:ok, :held} = Task.await(holder)
  end

  test "a dial deadline is the dial's own: a connected worker takes none" do
    conn = H1Connection.new(host: "example.test", port: 443, scheme: :https)
    deadline = System.monotonic_time(:millisecond) + 1_000

    assert %H1Connection{dial_deadline: ^deadline} =
             H1Connection.put_dial_deadline(conn, deadline)

    assert %H1Connection{dial_deadline: nil} = H1Connection.put_dial_deadline(conn, nil)

    connected = %{conn | socket: :a_socket}
    assert %H1Connection{dial_deadline: nil} = H1Connection.put_dial_deadline(connected, deadline)
  end

  test "the dial clears its deadline, whatever its outcome" do
    {:ok, closed} = :gen_tcp.listen(0, [:binary])
    {:ok, port} = :inet.port(closed)
    :gen_tcp.close(closed)

    conn =
      [host: "127.0.0.1", port: port, scheme: :http]
      |> H1Connection.new()
      |> H1Connection.put_dial_deadline(System.monotonic_time(:millisecond) + 1_000)

    capture_log(fn ->
      assert {:error, _reason, %H1Connection{dial_deadline: nil}} =
               H1Connection.send_request_head(conn, "GET / HTTP/1.1\r\n", "Host: x\r\n\r\n")
    end)
  end

  test "releases the slot when the connect fun raises" do
    put_gate_env(1, 200)

    assert_raise RuntimeError, fn ->
      H1Connection.with_tls_connect_gate(fn -> raise "boom" end)
    end

    # slot must be free again — this would shed if the raise leaked the claim
    assert {:ok, :after_crash} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :after_crash} end)
  end

  test "reclaims the slot of a holder killed brutally mid-dial" do
    put_gate_env(1, 1_000)

    # A holder blocked "in :ssl.connect" that gets Process.exit(:kill)
    # (exactly what H2HolderCodec does to bridge translators on inbound
    # RST_STREAM) — no unwinding, no `after`, the slot row stays behind.
    holder =
      spawn(fn ->
        H1Connection.with_tls_connect_gate(fn -> Process.sleep(60_000) end)
      end)

    Process.sleep(50)
    Process.exit(holder, :kill)
    Process.sleep(20)

    # A waiter finding the gate saturated must sweep the dead holder's row
    # and get the slot within its deadline — with the old :atomics counter
    # this leaked forever and every subsequent dial shed.
    assert {:ok, :reclaimed} =
             H1Connection.with_tls_connect_gate(fn -> {:ok, :reclaimed} end)
  end

  # The cap is node-wide, because what it protects is: every outbound
  # handshake goes through one OTP supervisor. How the slots are divided is
  # per tenant, and only while tenants compete: a tenant alone takes them
  # all, and while another tenant is waiting a tenant gets no new slot above
  # its share (the cap divided by the tenants that hold or want slots).
  describe "the tenant share" do
    # Takes a slot as `tenant`, reports it, and holds it until released.
    defp gate_holder(tenant, tag) do
      parent = self()

      spawn(fn ->
        H1Connection.with_tls_connect_gate(
          fn ->
            send(parent, {:acquired, tag, self()})

            receive do
              :release -> :ok
            end
          end,
          tenant
        )
      end)
    end

    test "a tenant alone takes every slot" do
      put_gate_env(4, 2_000)

      holders = for n <- 1..4, do: gate_holder("tenant-a", {:a, n})
      for n <- 1..4, do: assert_receive({:acquired, {:a, ^n}, _pid}, 1_000)

      Enum.each(holders, &send(&1, :release))
    end

    test "while another tenant waits, freed slots go to the tenant under its share" do
      put_gate_env(4, 10_000)

      a_holders =
        for n <- 1..4 do
          gate_holder("tenant-a", {:a, n})
          assert_receive {:acquired, {:a, ^n}, pid}, 1_000
          pid
        end

      # Tenant A keeps asking for more than it holds, and tenant B arrives.
      a_waiters = for n <- 1..20, do: gate_holder("tenant-a", {:a_waiting, n})
      b_first = gate_holder("tenant-b", {:b, 1})
      b_second = gate_holder("tenant-b", {:b, 2})
      Process.sleep(60)

      # Two slots come free, one after the other. With two tenants the share
      # is two each, and A holds more than that: both go to B.
      [a1, a2, a3, a4] = a_holders

      send(a1, :release)
      assert_receive {:acquired, {:b, _}, _pid}, 2_000

      send(a2, :release)
      assert_receive {:acquired, {:b, _}, _pid}, 2_000

      refute_received {:acquired, {:a_waiting, _}, _pid}

      # A is now down at its share, so the next freed slot is A's to take.
      send(a3, :release)
      assert_receive {:acquired, {:a_waiting, _}, a_new}, 2_000

      # Leave the gate as it was found: a killed process releases nothing, so
      # the rows of the ones killed here are swept before the next test.
      Enum.each([a4, a_new, b_first, b_second | a_waiters], &Process.exit(&1, :kill))
      Process.sleep(20)
      capture_log(fn -> H1Connection.reclaim_dead_gate_slots() end)
    end
  end

  describe "reclaim_dead_gate_slots/1" do
    @gate_table :tls_connect_gate_slots

    setup do
      # Module-scoped: the primary level is global, so raising it here would
      # unmute every other test and background worker for the duration.
      Logger.put_module_level(H1Connection, :warning)
      on_exit(fn -> Logger.delete_module_level(H1Connection) end)
      :ok
    end

    defp dead_pid do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}
      pid
    end

    test "reclaims a leaked row and says so once, however many rows leaked" do
      leaked = [dead_pid(), dead_pid(), dead_pid()]
      rows = Enum.map(leaked, &{&1, System.monotonic_time(:millisecond)})
      :ets.insert(@gate_table, rows)

      log =
        capture_log(fn ->
          assert H1Connection.reclaim_dead_gate_slots(rows) == 3
        end)

      assert log =~ "reclaimed 3 TLS gate slot(s)"
      assert length(String.split(log, "reclaimed")) == 2
      assert Enum.all?(leaked, &(:ets.lookup(@gate_table, &1) == []))
    end

    test "a holder that released and exited normally after the snapshot is not a dead holder" do
      # The stale-snapshot case: the row was in the table when the sweep read
      # it, and by the time the sweep reaches it the process has released its
      # slot and exited normally. Dead pid, no row: nothing leaked, so nothing
      # may be reclaimed or logged. Reading this as a kill produced thousands
      # of warnings per load-test run with no kill anywhere.
      stale_snapshot = [{dead_pid(), System.monotonic_time(:millisecond)}]

      log =
        capture_log(fn ->
          assert H1Connection.reclaim_dead_gate_slots(stale_snapshot) == 0
        end)

      refute log =~ "TLS gate slot"
    end

    test "leaves a live holder's row alone" do
      parent = self()

      holder =
        spawn(fn ->
          H1Connection.with_tls_connect_gate(fn ->
            send(parent, :holding)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :holding

      log = capture_log(fn -> assert H1Connection.reclaim_dead_gate_slots() == 0 end)

      refute log =~ "TLS gate slot"
      assert [{^holder, _claimed_at, _tenant}] = :ets.lookup(@gate_table, holder)
      send(holder, :release)
    end
  end
end
