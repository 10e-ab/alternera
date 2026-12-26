defmodule Alternera.Proxy.HeldBytesBudgetTest do
  @moduledoc """
  `Proxy.HeldBytesBudget`: the bytes of request and response bodies held
  in memory for pipelines' body steps, summed over the instance. A hold
  that would take the sum past the limit is refused; a claimant that dies
  gives its bytes back. Each test runs its own instance.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.HeldBytesBudget

  @exhausted [:alternera, :held_bytes_budget, :exhausted]

  defp start_budget(limit) do
    name = :"held_bytes_budget_#{System.unique_integer([:positive])}"
    start_supervised!({HeldBytesBudget, name: name, limit_bytes: limit})
    name
  end

  test "claims count against the limit and release gives them back" do
    budget = start_budget(100)

    assert {:ok, first} = HeldBytesBudget.claim(60, budget)
    assert %{limit_bytes: 100, held_bytes: 60, claims: 1} = HeldBytesBudget.stats(budget)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(50, budget)
    assert %{held_bytes: 60, claims: 1} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.release(first)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
    assert {:ok, _} = HeldBytesBudget.claim(100, budget)
  end

  describe "claim_waiting/3" do
    # Claims from a process of its own, which keeps what it got until told.
    defp claimant(budget, bytes, wait_ms, opts \\ []) do
      test = self()

      spawn_link(fn ->
        result = HeldBytesBudget.claim_waiting(bytes, wait_ms, [budget: budget] ++ opts)
        send(test, {:claimed, self(), bytes, result})

        receive do
          :release ->
            with {:ok, claim} <- result, do: HeldBytesBudget.release(claim)
            send(test, {:released, self()})
        end
      end)
    end

    defp waiting(budget, count) do
      Enum.find_value(1..200, fn _try ->
        :sys.get_state(budget).line |> :queue.len() == count or (Process.sleep(5) && false)
      end)
    end

    test "a claim that fits is taken at once" do
      budget = start_budget(100)
      assert {:ok, claim} = HeldBytesBudget.claim_waiting(60, 1_000, budget: budget)
      assert %{held_bytes: 60} = HeldBytesBudget.stats(budget)
      HeldBytesBudget.release(claim)
    end

    test "a waiting claim gets its room when a claim is released" do
      budget = start_budget(100)
      first = claimant(budget, 80, 0)
      assert_receive {:claimed, ^first, 80, {:ok, _}}

      second = claimant(budget, 50, 2_000)
      assert waiting(budget, 1)
      refute_received {:claimed, ^second, _, _}

      send(first, :release)
      assert_receive {:claimed, ^second, 50, {:ok, _}}, 1_000
      assert %{held_bytes: 50} = HeldBytesBudget.stats(budget)
    end

    test "a claim that fits passes a head that has waited under a second" do
      budget = start_budget(100)
      holder = claimant(budget, 90, 0)
      assert_receive {:claimed, ^holder, 90, {:ok, _}}

      # 80 waits at the head; 5 behind it fits beside the 90 held and is
      # granted at once, 20 does not fit and keeps its place.
      big = claimant(budget, 80, 3_000)
      assert waiting(budget, 1)
      bigger = claimant(budget, 20, 3_000)
      assert waiting(budget, 2)
      small = claimant(budget, 5, 3_000)
      assert_receive {:claimed, ^small, 5, {:ok, _}}, 1_000
      assert waiting(budget, 2)
      refute_received {:claimed, ^bigger, _, _}

      send(small, :release)
      send(holder, :release)
      assert_receive {:claimed, ^big, 80, {:ok, _}}, 1_000
      assert_receive {:claimed, ^bigger, 20, {:ok, _}}, 1_000
    end

    test "after its first second nobody passes the head, and the line is served in order" do
      budget = start_budget(100)
      holder = claimant(budget, 90, 0)
      assert_receive {:claimed, ^holder, 90, {:ok, _}}

      big = claimant(budget, 80, 5_000)
      assert waiting(budget, 1)
      Process.sleep(1_050)

      # 5 would fit beside the 90 held, but the head has waited too long.
      small = claimant(budget, 5, 5_000)
      assert waiting(budget, 2)
      Process.sleep(60)
      refute_received {:claimed, ^small, _, _}

      send(holder, :release)
      assert_receive {:claimed, ^big, 80, {:ok, _}}, 1_000
      assert_receive {:claimed, ^small, 5, {:ok, _}}, 1_000
    end

    test "a claim still waiting at its deadline is refused, and reported once" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      ref = :telemetry_test.attach_event_handlers(self(), [@exhausted])
      started = System.monotonic_time(:millisecond)
      assert {:error, :budget_exhausted} = HeldBytesBudget.claim_waiting(10, 150, budget: budget)
      assert System.monotonic_time(:millisecond) - started >= 150

      assert_received {@exhausted, ^ref, %{requested_bytes: 10}, _meta}
      refute_received {@exhausted, ^ref, _, _}
      assert waiting(budget, 0)
    end

    test "a full line refuses a new claim at once" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      _waiter = claimant(budget, 10, 5_000, max_waiting: 1)
      assert waiting(budget, 1)

      assert {:error, :queue_full} =
               HeldBytesBudget.claim_waiting(10, 5_000, budget: budget, max_waiting: 1)
    end

    test "the stats count the waits and the refusals by reason, with telemetry" do
      budget = start_budget(100)
      events = [@exhausted, [:alternera, :held_bytes_budget, :waited]]
      ref = :telemetry_test.attach_event_handlers(self(), events)

      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      # Refused at once, then a wait that runs out, then a full line.
      assert {:error, :budget_exhausted} = HeldBytesBudget.claim(10, budget)
      assert {:error, :budget_exhausted} = HeldBytesBudget.claim_waiting(10, 60, budget: budget)
      waiter = claimant(budget, 30, 5_000, max_waiting: 1)
      assert waiting(budget, 1)

      assert {:error, :queue_full} =
               HeldBytesBudget.claim_waiting(10, 5_000, budget: budget, max_waiting: 1)

      assert %{waiting: 1, refused: 1, timed_out: 1, line_full: 1, waited: 0} =
               HeldBytesBudget.stats(budget)

      Process.sleep(40)
      send(holder, :release)
      assert_receive {:claimed, ^waiter, 30, {:ok, _}}, 1_000

      assert %{waiting: 0, waited: 1, wait_ms_total: total, wait_ms_max: longest} =
               HeldBytesBudget.stats(budget)

      assert total >= 40 and longest >= total

      assert_received {@exhausted, ^ref, _, %{reason: :refused}}
      assert_received {@exhausted, ^ref, _, %{reason: :timed_out}}
      assert_received {@exhausted, ^ref, _, %{reason: :line_full}}

      assert_received {[:alternera, :held_bytes_budget, :waited], ^ref,
                       %{wait_ms: _, requested_bytes: 10}, %{outcome: :timed_out}}

      assert_received {[:alternera, :held_bytes_budget, :waited], ^ref,
                       %{wait_ms: ^total, requested_bytes: 30}, %{outcome: :granted}}
    end

    test "take_interval/1 gives the counts since it was last called, and zeroes them" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      assert {:error, :budget_exhausted} = HeldBytesBudget.claim(10, budget)
      assert {:error, :budget_exhausted} = HeldBytesBudget.claim_waiting(10, 40, budget: budget)

      assert %{refused: 1, timed_out: 1, line_full: 0, waited: 0, wait_ms_max: longest} =
               HeldBytesBudget.take_interval(budget)

      assert longest >= 40

      assert %{refused: 0, timed_out: 0, wait_ms_max: 0} = HeldBytesBudget.take_interval(budget)
      # The since-start counts in the stats stay.
      assert %{refused: 1, timed_out: 1} = HeldBytesBudget.stats(budget)
    end

    test "a claim over the whole limit is refused at once as too large, and reported" do
      budget = start_budget(100)
      ref = :telemetry_test.attach_event_handlers(self(), [@exhausted])
      assert {:error, :too_large} = HeldBytesBudget.claim_waiting(101, 5_000, budget: budget)
      assert_received {@exhausted, ^ref, %{requested_bytes: 101}, %{reason: :too_large}}
      assert %{refused: 1} = HeldBytesBudget.stats(budget)
    end

    test "a claim with no wait behind a waiting line is refused at once, and reported" do
      budget = start_budget(100)
      holder = claimant(budget, 90, 0)
      assert_receive {:claimed, ^holder, 90, {:ok, _}}
      _waiter = claimant(budget, 50, 5_000)
      assert waiting(budget, 1)

      ref = :telemetry_test.attach_event_handlers(self(), [@exhausted])
      assert {:error, :budget_exhausted} = HeldBytesBudget.claim_waiting(5, 0, budget: budget)
      assert_received {@exhausted, ^ref, %{requested_bytes: 5}, %{reason: :refused}}
      assert %{refused: 1} = HeldBytesBudget.stats(budget)
    end

    test "a cancelled claim leaves the line, or gives its bytes back if granted meanwhile" do
      budget = start_budget(100)
      holder = claimant(budget, 90, 0)
      assert_receive {:claimed, ^holder, 90, {:ok, _}}

      # Still in line: cancelled, it leaves it.
      Process.flag(:trap_exit, true)
      stuck = claimant(budget, 50, 5_000)
      assert waiting(budget, 1)
      [%{ref: stuck_ref}] = :queue.to_list(:sys.get_state(budget).line)
      GenServer.cast(budget, {:cancel, stuck_ref})
      assert waiting(budget, 0)
      Process.exit(stuck, :kill)

      # Granted before the cancel came: its bytes go back.
      late = claimant(budget, 20, 5_000)
      assert waiting(budget, 1)
      send(holder, :release)
      assert_receive {:claimed, ^late, 20, {:ok, {_name, late_ref}}}, 1_000
      assert %{held_bytes: 20} = HeldBytesBudget.stats(budget)
      GenServer.cast(budget, {:cancel, late_ref})
      # The cast handled before the stats are read.
      _ = :sys.get_state(budget)
      assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
    end

    test "a head larger than the limit memory pressure leaves may be passed past its first second" do
      budget = start_budget(100)
      :ok = HeldBytesBudget.scale_limit(50, budget)
      holder = claimant(budget, 40, 0)
      assert_receive {:claimed, ^holder, 40, {:ok, _}}

      # 60 fits the limit as set (100), never the 50 in force.
      big = claimant(budget, 60, 5_000)
      assert waiting(budget, 1)
      Process.sleep(1_050)

      small = claimant(budget, 5, 5_000)
      assert_receive {:claimed, ^small, 5, {:ok, _}}, 1_000
      refute_received {:claimed, ^big, _, _}
    end

    test "a claimant whose gone? turns true leaves the line well before its deadline" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      gone = :atomics.new(1, [])
      waiter = claimant(budget, 50, 10_000, gone?: fn -> :atomics.get(gone, 1) == 1 end)
      assert waiting(budget, 1)
      refute_received {:claimed, ^waiter, _, _}

      :atomics.put(gone, 1, 1)
      assert_receive {:claimed, ^waiter, 50, {:error, :claimant_gone}}, 1_000
      assert waiting(budget, 0)

      # The holder's bytes stay its own, and the next claim is served.
      assert %{held_bytes: 100, claims: 1, waiting: 0} = HeldBytesBudget.stats(budget)
      next = claimant(budget, 30, 2_000)
      send(holder, :release)
      assert_receive {:claimed, ^next, 30, {:ok, _}}, 1_000
    end

    test "a claimant gone just as it is granted gives the bytes back" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      # The check releases the holder and waits past the line's next try
      # (every 25 ms), so the grant is in the waiter's mailbox when the check
      # answers that the client is gone.
      waiter =
        claimant(budget, 50, 10_000,
          gone?: fn ->
            send(holder, :release)
            Process.sleep(150)
            true
          end
        )

      assert_receive {:released, ^holder}, 1_000
      assert_receive {:claimed, ^waiter, 50, {:error, :claimant_gone}}, 1_000
      _ = :sys.get_state(budget)
      assert %{held_bytes: 0, claims: 0, waiting: 0} = HeldBytesBudget.stats(budget)
    end

    test "a claimant that dies while waiting leaves the line" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      Process.flag(:trap_exit, true)
      waiter = claimant(budget, 50, 5_000)
      assert waiting(budget, 1)
      Process.exit(waiter, :kill)
      assert waiting(budget, 0)

      send(holder, :release)
      assert_receive {:released, ^holder}
      assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
    end

    test "a raised limit lets the head in without a release" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      waiter = claimant(budget, 50, 2_000)
      assert waiting(budget, 1)
      HeldBytesBudget.set_limit(200, budget)
      assert_receive {:claimed, ^waiter, 50, {:ok, _}}, 1_000
    end

    test "a granted claim is the waiter's: it goes back when the waiter dies" do
      budget = start_budget(100)
      holder = claimant(budget, 100, 0)
      assert_receive {:claimed, ^holder, 100, {:ok, _}}

      Process.flag(:trap_exit, true)
      waiter = claimant(budget, 40, 2_000)
      assert waiting(budget, 1)
      send(holder, :release)
      assert_receive {:claimed, ^waiter, 40, {:ok, _}}, 1_000

      Process.exit(waiter, :kill)

      assert Enum.find_value(1..200, fn _try ->
               HeldBytesBudget.stats(budget).held_bytes == 0 or (Process.sleep(5) && false)
             end)
    end
  end

  test "grow/2 adds to a claim, refuses past the limit and release gives all back" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(30, budget)

    assert :ok = HeldBytesBudget.grow(claim, 40)
    assert %{held_bytes: 70, claims: 1} = HeldBytesBudget.stats(budget)

    # A step past the limit is refused and the claim keeps what it had.
    assert {:error, :budget_exhausted} = HeldBytesBudget.grow(claim, 31)
    assert %{held_bytes: 70} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.release(claim)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "grow/2 on a released or uncounted claim counts nothing" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(30, budget)
    :ok = HeldBytesBudget.release(claim)

    assert :ok = HeldBytesBudget.grow(claim, 50)
    assert :ok = HeldBytesBudget.grow(nil, 500)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "claimants/1 names each process holding a claim once" do
    budget = start_budget(100)
    {:ok, _} = HeldBytesBudget.claim(10, budget)
    {:ok, _} = HeldBytesBudget.claim(10, budget)

    assert HeldBytesBudget.claimants(budget) == [self()]
    assert HeldBytesBudget.claimants(:no_such_budget) == []
  end

  test "a release is counted once" do
    budget = start_budget(100)
    {:ok, claim} = HeldBytesBudget.claim(40, budget)

    assert :ok = HeldBytesBudget.release(claim)
    assert :ok = HeldBytesBudget.release(claim)
    assert %{held_bytes: 0} = HeldBytesBudget.stats(budget)
  end

  test "exhaustion emits telemetry" do
    budget = start_budget(10)
    test_pid = self()
    handler = {:held_bytes_budget_test, System.unique_integer()}

    :telemetry.attach(
      handler,
      @exhausted,
      fn _event, measurements, _metadata, _ -> send(test_pid, {:exhausted, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(11, budget)
    assert_receive {:exhausted, %{requested_bytes: 11, held_bytes: 0, limit_bytes: 10}}
  end

  test "a claimant that dies gives its bytes back" do
    budget = start_budget(100)
    test_pid = self()

    claimant =
      spawn(fn ->
        {:ok, _} = HeldBytesBudget.claim(70, budget)
        send(test_pid, :claimed)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :claimed
    assert %{held_bytes: 70} = HeldBytesBudget.stats(budget)

    ref = Process.monitor(claimant)
    send(claimant, :stop)
    assert_receive {:DOWN, ^ref, :process, _, _}

    wait_until(fn -> HeldBytesBudget.stats(budget).held_bytes == 0 end)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats(budget)
  end

  test "set_limit/2 replaces the limit and returns the one before" do
    budget = start_budget(100)
    {:ok, _} = HeldBytesBudget.claim(60, budget)

    assert HeldBytesBudget.set_limit(50, budget) == 100
    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(1, budget)
    assert %{limit_bytes: 50, held_bytes: 60} = HeldBytesBudget.stats(budget)
  end

  test "scale_limit/2 puts a share of the limit in force, and set_limit/2 keeps the share" do
    budget = start_budget(1_000)

    assert :ok = HeldBytesBudget.scale_limit(25, budget)

    assert %{limit_bytes: 250, base_limit_bytes: 1_000, scale_percent: 25} =
             HeldBytesBudget.stats(budget)

    assert {:error, :budget_exhausted} = HeldBytesBudget.claim(300, budget)

    assert HeldBytesBudget.set_limit(2_000, budget) == 1_000
    assert %{limit_bytes: 500, base_limit_bytes: 2_000} = HeldBytesBudget.stats(budget)

    assert :ok = HeldBytesBudget.scale_limit(100, budget)
    assert %{limit_bytes: 2_000} = HeldBytesBudget.stats(budget)
    assert {:ok, _claim} = HeldBytesBudget.claim(300, budget)
  end

  test "a scaled budget never turns off" do
    small = start_budget(5)
    assert :ok = HeldBytesBudget.scale_limit(10, small)
    assert %{limit_bytes: 1} = HeldBytesBudget.stats(small)
  end

  test "a budget that is off stays off when scaled" do
    off = start_budget(0)
    assert :ok = HeldBytesBudget.scale_limit(10, off)
    assert %{limit_bytes: 0} = HeldBytesBudget.stats(off)
    assert {:error, :not_running} = HeldBytesBudget.scale_limit(10, :no_such_budget)
  end

  test "a limit of 0 turns the budget off" do
    budget = start_budget(0)
    assert {:ok, claim} = HeldBytesBudget.claim(1_000_000_000, budget)
    assert :ok = HeldBytesBudget.release(claim)
    assert %{limit_bytes: 0, held_bytes: 0} = HeldBytesBudget.stats(budget)
  end

  test "the default limit is a quarter of the system's memory, or the configured value" do
    assert HeldBytesBudget.default_limit_bytes(total_memory: 16_000, configured: nil) == 4_000
    assert HeldBytesBudget.default_limit_bytes(total_memory: 16_000, configured: 123) == 123
    assert HeldBytesBudget.default_limit_bytes(total_memory: 0, configured: nil) == 1_073_741_824
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts > 0 ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)

      true ->
        flunk("condition never held")
    end
  end

  test "set_limit/2 and scale_limit/2 from many processes at once keep the limit in step" do
    budget = start_budget(1_000_000)

    # Each change is made whole by the budget's process, so the limit in
    # force is always the share of the base as set, whatever the order. Only 40:
    # each replaces a persistent term, which scans every process of the node,
    # and on a busy CI machine 200 of them in line outlasted the call timeout.
    1..40
    |> Enum.map(fn n ->
      Task.async(fn ->
        if rem(n, 2) == 0,
          do: HeldBytesBudget.set_limit(1_000_000 + n, budget),
          else: HeldBytesBudget.scale_limit(Enum.at([10, 25, 50, 100], rem(n, 4)), budget)
      end)
    end)
    |> Task.await_many()

    %{limit_bytes: limit, base_limit_bytes: base, scale_percent: scale} =
      HeldBytesBudget.stats(budget)

    assert limit == div(base * scale, 100)
  end

  test "set_limit/2 raises and scale_limit/2 answers when the budget is not running" do
    assert_raise ArgumentError, fn -> HeldBytesBudget.set_limit(1, :no_such_budget) end
    assert {:error, :not_running} = HeldBytesBudget.scale_limit(10, :no_such_budget)
  end
end
