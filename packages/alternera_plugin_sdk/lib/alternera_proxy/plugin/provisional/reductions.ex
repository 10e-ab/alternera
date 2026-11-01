defmodule AlterneraProxy.Plugin.Provisional.Reductions do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  A pipeline step's reductions: the BEAM's work counter, the figure builds
  are compared on (no clock in it, so it does not move with the machine's
  load). `Pipelines.Runner` takes `now/0` before and after each step in the
  process that runs it and records the difference on the step's outcome
  (`reductions`, beside `time_us`).

  Some of a step's work runs in a process of its own: a Script call runs in
  a sandbox process (`Plugins.Script.Sandbox`), which reports its own count
  with its result. The process that waited for it adds that count here
  (`add_elsewhere/1`), and `now/0` is this process's own count plus what it
  has been told of, so the step's difference covers both without every
  plugin result carrying a number back. A step on a body held on disk runs
  in a task of the runner's, which reports its count the same way. The running sum lives in the
  process dictionary under one key, read and written only by this module:
  it is measurement context of the kind `Logger` metadata is, and a
  process that never ran a sandbox call never has it. It only grows: a
  step's count is a difference of two readings, never the sum itself.

  A helper process that is killed (a Script call stopped at its deadline
  or its memory limit, or one that crashed) sends no count, so that step
  records only what the waiting process spent: an undercount, on a step
  that failed anyway.

  `:erlang.process_info/2` for `:reductions` is a BIF that reads a counter
  in the process's own structure; a step costs two of them.
  """

  @key {__MODULE__, :elsewhere}

  @doc """
  This process's reductions, plus those of the helper processes whose work
  it waited for (`add_elsewhere/1`).
  """
  @spec now() :: non_neg_integer()
  def now do
    {:reductions, own} = :erlang.process_info(self(), :reductions)

    case :erlang.get(@key) do
      :undefined -> own
      elsewhere -> own + elsewhere
    end
  end

  @doc """
  Counts `reductions` that a helper process spent on this process's behalf
  (a Script call's sandbox process) toward `now/0`.
  """
  @spec add_elsewhere(non_neg_integer()) :: :ok
  def add_elsewhere(reductions) when is_integer(reductions) and reductions > 0 do
    case :erlang.get(@key) do
      :undefined -> :erlang.put(@key, reductions)
      elsewhere -> :erlang.put(@key, elsewhere + reductions)
    end

    :ok
  end

  def add_elsewhere(_reductions), do: :ok

  @doc "The calling process's own reductions so far (a helper process reports these)."
  @spec own() :: non_neg_integer()
  def own do
    {:reductions, own} = :erlang.process_info(self(), :reductions)
    own
  end

  @doc """
  Runs `fun` and returns `{reductions, result}`, its reductions as `now/0`
  counts them (the shape of `:timer.tc/1`).
  """
  @spec measure((-> result)) :: {non_neg_integer(), result} when result: term()
  def measure(fun) do
    before = now()
    result = fun.()
    {now() - before, result}
  end
end
