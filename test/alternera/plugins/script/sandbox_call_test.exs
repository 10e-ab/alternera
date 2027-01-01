defmodule Alternera.Plugins.Script.SandboxCallTest do
  @moduledoc """
  A single Script call (`Script.Sandbox.run/4`) without a watchdog process:
  the process that asked enforces the deadline and the memory limit itself,
  leaves nothing in its mailbox when it stops a call, and `Script.Reaper`
  kills the call process when the process that asked goes away first.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Provisional.Reductions
  alias Alternera.Plugins.Script.Reaper
  alias Alternera.Plugins.Script.ReaperTable
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.Settings

  @env %{
    req: %{headers: %{}, body: nil, content_type: nil},
    res: %{headers: %{}, body: "{}", content_type: "application/json"},
    own: :res,
    vars: %{},
    mode: :string,
    error: nil,
    tenant_vars: nil,
    allow_secret?: true
  }

  defp run(source, limits) do
    Sandbox.run(source, Settings.hash(source), @env, limits)
  end

  # The processes `pid` monitors: a caller monitors its call process.
  defp monitored(pid) do
    {:monitors, monitors} = Process.info(pid, :monitors)
    for {:process, monitored} <- monitors, do: monitored
  end

  # The call process of a caller inside `Sandbox.run/4`, once it stands in
  # the reaper's table. A fixed sleep is not enough: a caller that is still
  # loading a module monitors the code server and has no call process yet.
  defp await_call(caller, table, tries \\ 500) do
    case for(pid <- monitored(caller), is_pid(pid), :ets.member(table, pid), do: pid) do
      [worker] ->
        worker

      [] when tries > 0 ->
        Process.sleep(10)
        await_call(caller, table, tries - 1)

      [] ->
        flunk("no call process registered: the caller monitors #{inspect(monitored(caller))}")
    end
  end

  # A crash of the call process outside the Lua run is the proxy's bug; its
  # message may quote what the process held (a value read from a secret
  # store), so the step's error names the exception only.
  test "a crash names its exception, never the values it carries" do
    import ExUnit.CaptureLog

    # A step's outputs that are no map: building the run's `steps` table in
    # the call process raises with them in the message.
    env = Map.put(@env, :steps, %{"s" => "s3cr3t-partner-token"})
    Alternera.LogLevelHelpers.raise_module_level(Sandbox, :error)
    source = ~s(return "x")

    {result, log} =
      with_log(fn -> Sandbox.run(source, Settings.hash(source), env, timeout_ms: 1_000) end)

    assert {:error, {:crash, message}} = result
    assert message =~ ~r/^the script process crashed \(.+\)$/
    refute message =~ "s3cr3t"
    refute log =~ "s3cr3t"
    assert log =~ "Script call process crashed"
  end

  test "a result comes back with nothing left behind" do
    assert {:ok, "done", _type} = run(~s(return "done"), timeout_ms: 1_000)
    assert Process.info(self(), :messages) == {:messages, []}
    assert monitored(self()) == []
  end

  # The call process's work is the step's: it comes back with the result
  # and counts toward this process's `Plugin.Provisional.Reductions.now/0`, though
  # this process only waited.
  test "the call process's reductions count toward the process that asked" do
    source = "local n = 0\nfor i = 1, 20000 do n = n + i end\nreturn tostring(n)"
    own = Reductions.own()
    counted = Reductions.now()

    assert {:ok, "200010000", _type} = run(source, timeout_ms: 5_000)

    elsewhere = Reductions.now() - counted - (Reductions.own() - own)
    assert elsewhere >= 20_000
  end

  test "the deadline stops a call: the process is gone and the mailbox clean" do
    started = System.monotonic_time(:millisecond)
    assert :timeout = run("while true do end", timeout_ms: 100)
    assert System.monotonic_time(:millisecond) - started < 1_000

    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "a call that grows past its memory is stopped" do
    source = ~s(local s = "x"\nwhile true do s = s .. s end)
    assert :memory_limit = run(source, timeout_ms: 5_000, max_heap_words: 200_000)
    assert Process.info(self(), :messages) == {:messages, []}
  end

  # The worker is gone, and only a kill ends it. Its `:DOWN` mostly says
  # `:killed`, but the kill comes from another process than the monitor, and
  # Erlang orders signals per sender only: a kill that overtakes the monitor
  # makes it `:noproc`.
  defp assert_killed(worker, ref) do
    assert_receive {:DOWN, ^ref, :process, ^worker, reason}, 1_000
    assert reason in [:killed, :noproc]
  end

  describe "the reaper" do
    setup do
      n = System.unique_integer([:positive])
      table = :"reaper_calls_#{n}"
      start_supervised!({ReaperTable, table: table}, id: :table)
      name = :"reaper_#{n}"
      reaper = start_supervised!({Reaper, name: name, table: table}, id: :reaper)
      %{reaper: reaper, table: table, name: name}
    end

    defp sleeper, do: spawn(fn -> Process.sleep(:infinity) end)

    defp later, do: System.monotonic_time(:millisecond) + 60_000

    defp settled?(reaper),
      do:
        match?(
          %{callers: callers, workers: workers} when callers == %{} and workers == %{},
          :sys.get_state(reaper)
        )

    test "kills the call process when its caller goes first", %{reaper: reaper, table: table} do
      caller = sleeper()
      worker = sleeper()
      worker_ref = Process.monitor(worker)

      :ok = Reaper.watch(caller, worker, later(), reaper, table)
      assert :ets.lookup(table, worker) != []
      Process.exit(caller, :kill)

      assert_killed(worker, worker_ref)
      assert settled?(reaper)
      assert :ets.lookup(table, worker) == []
    end

    test "leaves the caller alone, and forgets the pair, when the call ends first",
         %{reaper: reaper, table: table} do
      caller = sleeper()
      worker = sleeper()

      :ok = Reaper.watch(caller, worker, later(), reaper, table)
      Process.exit(worker, :kill)

      # A cast, then a :DOWN: the state settles within a few milliseconds.
      Enum.reduce_while(1..100, nil, fn _, _ ->
        if settled?(reaper), do: {:halt, :ok}, else: {:cont, Process.sleep(10)}
      end)

      assert settled?(reaper)
      assert :ets.lookup(table, worker) == []
      assert Process.alive?(caller)
      Process.exit(caller, :kill)
    end

    test "a caller already gone kills the call at once", %{reaper: reaper, table: table} do
      caller = sleeper()
      Process.exit(caller, :kill)
      worker = sleeper()
      worker_ref = Process.monitor(worker)

      :ok = Reaper.watch(caller, worker, later(), reaper, table)
      assert_killed(worker, worker_ref)
    end

    test "an unexpected message does not take it down", %{reaper: reaper} do
      ExUnit.CaptureLog.capture_log(fn ->
        send(reaper, :stray)
        _ = :sys.get_state(reaper)
      end)

      assert Process.alive?(reaper)
    end

    # The call process registers itself, so a call is watched from its
    # first instruction, whatever happens to the caller after the spawn.
    test "a running call is in the reaper's table under its own pid", %{
      reaper: reaper,
      table: table
    } do
      test_pid = self()

      caller =
        spawn(fn ->
          Sandbox.run("while true do end", Settings.hash("while true do end"), @env,
            timeout_ms: 60_000,
            reaper: reaper,
            reaper_table: table
          )

          send(test_pid, :returned)
        end)

      worker = await_call(caller, table)
      assert [{^worker, ^caller, _deadline}] = :ets.lookup(table, worker)

      worker_ref = Process.monitor(worker)
      Process.exit(caller, :kill)
      assert_killed(worker, worker_ref)
    end

    # A call the reaper does not monitor (lost in a crash before it took
    # the call back), whose caller is alive but not stopping it.
    test "the sweep kills a call 2 s past its deadline, monitored or not", %{
      reaper: reaper,
      table: table
    } do
      caller = sleeper()
      worker = sleeper()
      worker_ref = Process.monitor(worker)
      :ets.insert(table, {worker, caller, System.monotonic_time(:millisecond) - 2_001})

      ExUnit.CaptureLog.capture_log(fn ->
        send(reaper, :sweep)
        assert_killed(worker, worker_ref)
      end)

      assert :ets.lookup(table, worker) == []
      assert Process.alive?(caller)
      Process.exit(caller, :kill)
    end

    test "a restarted reaper takes back the calls in flight",
         %{reaper: reaper, table: table, name: name} do
      caller = sleeper()
      worker = sleeper()
      worker_ref = Process.monitor(worker)
      :ok = Reaper.watch(caller, worker, later(), reaper, table)
      _ = :sys.get_state(reaper)

      Process.exit(reaper, :kill)
      new_reaper = wait_for_restart(name, reaper)
      assert %{callers: callers} = :sys.get_state(new_reaper)
      assert map_size(callers) == 1

      Process.exit(caller, :kill)
      assert_killed(worker, worker_ref)
    end

    # End to end: a script that never ends, whose request process is killed.
    test "a Script call does not outlive its request", %{reaper: reaper, table: table} do
      test_pid = self()

      caller =
        spawn(fn ->
          send(test_pid, :started)

          Sandbox.run("while true do end", Settings.hash("while true do end"), @env,
            timeout_ms: 60_000,
            reaper: reaper,
            reaper_table: table
          )
        end)

      assert_receive :started
      worker = await_call(caller, table)
      worker_ref = Process.monitor(worker)

      Process.exit(caller, :kill)
      assert_killed(worker, worker_ref)
    end
  end

  # The reaper the test supervisor started again under `name`.
  defp wait_for_restart(name, old, attempts \\ 100) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ when attempts > 0 ->
        Process.sleep(10)
        wait_for_restart(name, old, attempts - 1)
    end
  end

  test "without a reaper running, a guard of its own kills the call" do
    caller = spawn(fn -> Process.sleep(:infinity) end)
    worker = spawn(fn -> Process.sleep(:infinity) end)
    worker_ref = Process.monitor(worker)

    ExUnit.CaptureLog.capture_log(fn ->
      :ok =
        Reaper.watch(
          caller,
          worker,
          System.monotonic_time(:millisecond) + 60_000,
          :no_such_reaper
        )
    end)

    Process.exit(caller, :kill)
    assert_killed(worker, worker_ref)
  end

  test "without a reaper, the guard kills a call past its deadline" do
    caller = spawn(fn -> Process.sleep(:infinity) end)
    worker = spawn(fn -> Process.sleep(:infinity) end)
    worker_ref = Process.monitor(worker)

    ExUnit.CaptureLog.capture_log(fn ->
      :ok =
        Reaper.watch(caller, worker, System.monotonic_time(:millisecond) - 1_950, :no_such_reaper)

      assert_killed(worker, worker_ref)
    end)

    Process.exit(caller, :kill)
  end
end
