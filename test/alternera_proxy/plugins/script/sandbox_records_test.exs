defmodule AlterneraProxy.Plugins.Script.SandboxRecordsTest do
  @moduledoc """
  The record worker (046 3c): one sandboxed process per streamed body. It
  runs a record script's setup once, maps batches of records with `each`,
  goes back to the state just after setup every 1 000 records, and is
  stopped by a limit, by its caller going away, or by staying idle.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Provisional.Reductions
  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.Plugins.Script.Sandbox
  alias AlterneraProxy.Plugins.Script.Settings

  @env %{
    req: %{headers: %{}, body: nil, content_type: nil},
    res: %{headers: %{}, body: nil, content_type: "application/json"},
    own: :res,
    vars: %{"tag" => "t"},
    mode: :value,
    error: nil,
    tenant_vars: nil,
    allow_secret?: true
  }

  defp start(source, limits \\ []) do
    Sandbox.start_records(source, Settings.hash(source), @env, limits)
  end

  @counting """
  local tag = vars.tag
  calls = 0
  function each(record)
    calls = calls + 1
    if record.drop then return nil end
    return obj("id", record.id, "tag", tag, "calls", calls)
  end
  """

  test "runs the setup once and maps batches in order, nil dropping" do
    {:ok, worker} = start(@counting)

    assert {:ok, [first, :dropped]} = Sandbox.records(worker, [%{"id" => 1}, %{"drop" => true}])
    assert Jason.decode!(first) == %{"id" => 1, "tag" => "t", "calls" => 1}

    assert {:ok, [third]} = Sandbox.records(worker, [%{"id" => 3}])
    assert Jason.decode!(third)["calls"] == 3

    assert :ok = Sandbox.stop_records(worker)
  end

  # Each answer carries the worker's reductions since its last one, counted
  # toward the process that asked (`Plugin.Provisional.Reductions.now/0`).
  test "each batch's work counts toward the process that asked" do
    source = """
    function each(record)
      local n = 0
      for i = 1, 10000 do n = n + i end
      return obj("id", record.id, "n", n)
    end
    """

    {:ok, worker} = start(source)
    own = Reductions.own()
    counted = Reductions.now()

    assert {:ok, [_one, _two]} = Sandbox.records(worker, [%{"id" => 1}, %{"id" => 2}])

    elsewhere = Reductions.now() - counted - (Reductions.own() - own)
    assert elsewhere >= 20_000

    assert :ok = Sandbox.stop_records(worker)
  end

  test "goes back to the state after setup every Lua.records_per_reset() records" do
    {:ok, worker} = start(@counting)
    half = div(Lua.records_per_reset(), 2)
    batch = for i <- 1..half, do: %{"id" => i}

    assert {:ok, outputs} = Sandbox.records(worker, batch)
    assert outputs |> List.last() |> Jason.decode!() |> Map.fetch!("calls") == half
    assert {:ok, outputs} = Sandbox.records(worker, batch)
    assert outputs |> List.last() |> Jason.decode!() |> Map.fetch!("calls") == 2 * half

    # The reset happened after that batch: the counter starts over.
    assert {:ok, [next]} = Sandbox.records(worker, [%{"id" => 1}])
    assert Jason.decode!(next)["calls"] == 1
    Sandbox.stop_records(worker)
  end

  # The batch's text size (`records/3`'s `size`, what `Script.Filter`
  # sends) counts toward the reset as well: a few large records reset the
  # state long before `Lua.records_per_reset/0` of them.
  test "goes back to the state after setup once Lua.reset_bytes() of record text is mapped" do
    {:ok, worker} = start(@counting)
    half = div(Lua.reset_bytes(), 2)

    assert {:ok, [one]} = Sandbox.records(worker, [%{"id" => 1}], half - 1)
    assert Jason.decode!(one)["calls"] == 1
    assert {:ok, [two]} = Sandbox.records(worker, [%{"id" => 2}], half)
    assert Jason.decode!(two)["calls"] == 2

    # One byte under the limit after two batches: no reset yet. This
    # batch reaches it.
    assert {:ok, [three]} = Sandbox.records(worker, [%{"id" => 3}], 1)
    assert Jason.decode!(three)["calls"] == 3

    # The reset happened after that batch, which reached the limit.
    assert {:ok, [next]} = Sandbox.records(worker, [%{"id" => 4}])
    assert Jason.decode!(next)["calls"] == 1
    Sandbox.stop_records(worker)
  end

  test "an error in setup or in a record is the script's, with its line" do
    assert {:error, {:lua, message}} = start("error('no')\nfunction each(r) return r end")
    assert message =~ "line 1"

    {:ok, worker} = start("function each(r)\n  return r.a.b\nend")
    assert {:error, {:lua, message}} = Sandbox.records(worker, [%{}])
    assert message =~ "line 2"
  end

  # The one limit covers the setup too, and 100 ms was not always enough
  # for the setup on a loaded CI runner; the batch never ends, so any limit
  # proves the stop.
  test "a batch past its time is stopped" do
    {:ok, worker} = start("function each(r) while true do end end", timeout_ms: 1_000)
    assert :timeout = Sandbox.records(worker, [%{}])
    refute Process.alive?(worker.worker)
  end

  # The watchdog alone knows the worker: a setup past its time must not
  # leave the worker running the script's top level. The processes
  # `start_records/4` spawns are traced to find it.
  test "a setup past its time is stopped, its worker with it" do
    :erlang.trace(self(), true, [:procs, :set_on_spawn])

    assert :timeout =
             start("while true do end\nfunction each(r) return r end", timeout_ms: 100)

    :erlang.trace(self(), false, [:procs, :set_on_spawn])
    delivered = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^delivered}, 1_000
    spawned = Enum.uniq(spawned_pids([]))
    assert length(spawned) == 2

    for pid <- spawned do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
    end
  end

  defp spawned_pids(acc) do
    receive do
      {:trace, _parent, :spawn, pid, _mfa} -> spawned_pids([pid | acc])
      {:trace, pid, :spawned, _parent, _mfa} -> spawned_pids([pid | acc])
      {:trace, _pid, _event, _info} -> spawned_pids(acc)
      {:trace, _pid, _event, _info, _extra} -> spawned_pids(acc)
    after
      0 -> acc
    end
  end

  test "a record past the memory limit is stopped" do
    source = """
    function each(r)
      local t = {}
      for i = 1, 10000000 do t[i] = i end
      return #t
    end
    """

    {:ok, worker} = start(source, max_heap_words: 2_000_000)
    assert :memory_limit = Sandbox.records(worker, [%{}])
  end

  test "the worker goes when its caller does" do
    test = self()

    caller =
      spawn(fn ->
        {:ok, worker} = start(@counting)
        send(test, {:worker, worker.worker})
        receive do: (:never -> :ok)
      end)

    assert_receive {:worker, pid}
    ref = Process.monitor(pid)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000
  end

  test "an idle worker goes by itself, and a batch after that fails at once" do
    {:ok, worker} = start(@counting, idle_ms: 50)
    ref = Process.monitor(worker.worker)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000

    {elapsed_us, result} = :timer.tc(fn -> Sandbox.records(worker, [%{"id" => 1}]) end)
    assert result == :timeout
    assert elapsed_us < 1_000_000
  end
end
