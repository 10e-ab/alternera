defmodule Alternera.StepWait do
  @moduledoc """
  Ends the waits of a step that runs in a connection's own process
  (`Pipelines.PhasePlace`) when the step's time is up.

  Such a step promises to return in time (`Plugin.inline?/2`), since nothing
  can stop it there. A step whose answer is most often in memory but may have
  to come from the database, another node or a busy process keeps that promise
  through this module: the code that waits, and only that, goes through
  `run/1` or `call/3`. What is answered from memory never comes here.

  `within/2`, which the runner puts around an inline step's call, sets the
  time. Outside it both functions just run what they are given, so the code
  that waits serves every other caller as before.

  A wait that passes the time raises `StepWait.TimeoutError`, which the runner
  turns into the step's `timeout`, as it does for a step it kills. What was
  waited for may be half done then: a database transaction is rolled back
  with the task it ran in, and a server that was called may still do what it
  was asked.
  """

  alias Alternera.Plugin.Provisional.Reductions
  alias Alternera.SettingsCache
  alias Alternera.StepWait.TimeoutError

  require Logger

  @key {__MODULE__, :until}

  @doc """
  Runs `fun` with every wait in it ended `time_left_ms` from now, or when the
  `within/2` around this one ends its own, if that is sooner.
  """
  @spec within(non_neg_integer(), (-> result)) :: result when result: term()
  def within(time_left_ms, fun) do
    before = Process.get(@key)
    until = {now() + time_left_ms, time_left_ms}
    Process.put(@key, if(before, do: min(before, until), else: until))

    try do
      fun.()
    after
      if before, do: Process.put(@key, before), else: Process.delete(@key)
    end
  end

  @doc """
  Runs `fun`, which may wait for something that takes no time limit of the
  caller's (a database read with its pool and its retries). In a step under
  `within/2` it runs in a task that is killed when the time is up, and what
  it raises, throws or exits with is raised here; elsewhere it runs in place.
  """
  @spec run((-> result)) :: result when result: term()
  def run(fun) do
    case Process.get(@key) do
      nil -> fun.()
      until -> in_task(fun, until)
    end
  end

  @doc "`GenServer.call/3`, which waits no longer than the step has left."
  @spec call(GenServer.server(), term(), timeout()) :: term()
  def call(server, message, timeout),
    do: capped(timeout, &GenServer.call(server, message, &1), &match?({:exit, {:timeout, _}}, &1))

  @doc "`:erpc.call/5`, which waits no longer than the step has left."
  @spec erpc(node(), module(), atom(), [term()], timeout()) :: term()
  def erpc(node, module, fun, args, timeout) do
    capped(
      timeout,
      &:erpc.call(node, module, fun, args, &1),
      &match?({:error, {:erpc, :timeout}}, &1)
    )
  end

  # The step's time is the limit only when it is the shorter one: past the
  # callee's own timeout the caller sees the timeout it always did.
  defp capped(timeout, call, timed_out?) do
    with {until, budget} <- Process.get(@key),
         left = max(until - now(), 0),
         true <- left < timeout do
      try do
        call.(left)
      catch
        kind, reason ->
          if timed_out?.({kind, reason}),
            do: time_up(budget),
            else: :erlang.raise(kind, reason, __STACKTRACE__)
      end
    else
      _no_shorter_limit -> call.(timeout)
    end
  end

  defp in_task(fun, {until, budget}) do
    pdict = SettingsCache.instance_pdict_entries()

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        {outcome(fun), Reductions.now()}
      end)

    case Task.yield(task, max(until - now(), 0)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {outcome, reductions}} ->
        Reductions.add_elsewhere(reductions)
        answer(outcome)

      {:exit, reason} ->
        exit(reason)

      nil ->
        time_up(budget)
    end
  end

  defp outcome(fun) do
    {:returned, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  defp answer({:returned, result}), do: result
  defp answer({:raised, kind, reason, stacktrace}), do: :erlang.raise(kind, reason, stacktrace)

  defp time_up(budget) do
    Logger.error("A pipeline step's wait was ended when its #{budget} ms were up")
    raise TimeoutError, time_left_ms: budget
  end

  defp now, do: System.monotonic_time(:millisecond)
end
