defmodule Alternera.Proxy.DatabaseHealth.Waiting do
  @moduledoc """
  Asks the database in a task, so that the wait can be left: a query that is
  queued for a connection when the server goes away waits for it up to 15
  seconds, whatever its timeout.

  Not inside a transaction, whose own writes another connection does not see:
  there the caller asks itself.
  """

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Repo

  @look_ms 100
  @patience_ms 2_000

  @type outcome :: {:answer, term()} | {:failed, String.t()}

  @doc """
  What `fun` answers, or why there is no answer, which can be what it raised.
  `leave?` is asked every #{@look_ms} ms, with the milliseconds waited, whether
  to give up.
  """
  @spec ask((-> term()), (non_neg_integer() -> boolean())) :: outcome()
  def ask(fun, leave?) do
    case run(fun, leave?) do
      {:raised, kind, reason, stacktrace} ->
        {:failed, Exception.format_banner(kind, reason, stacktrace)}

      outcome ->
        outcome
    end
  end

  @doc """
  What `fun` answers, or `{:failed, why}` when it was given up after
  `patience_ms`, which happens only when the health check has missed an answer
  too: #{@patience_ms} ms for something only the database can answer, 0 for a
  caller with a copy to go on with. A database that is merely slow is waited
  for as ever, and with the offline mode off the caller asks itself. What `fun`
  raises is raised here.
  """
  @spec ask_patiently((-> term()), non_neg_integer()) :: outcome()
  def ask_patiently(fun, patience_ms \\ @patience_ms) do
    if DatabaseHealth.active?() do
      case run(fun, &(&1 >= patience_ms and not DatabaseHealth.readable?())) do
        {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
        outcome -> outcome
      end
    else
      {:answer, fun.()}
    end
  end

  defp run(fun, leave?) do
    if Repo.in_transaction?(),
      do: outcome(fun),
      else: wait(Task.async(fn -> outcome(fun) end), leave?, now_ms())
  end

  defp outcome(fun) do
    {:answer, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  defp wait(task, leave?, since) do
    case Task.yield(task, @look_ms) do
      {:ok, outcome} ->
        outcome

      nil ->
        waited = now_ms() - since
        if leave?.(waited), do: leave(task, waited), else: wait(task, leave?, since)
    end
  end

  defp leave(task, waited) do
    case Task.shutdown(task, :brutal_kill) do
      {:ok, outcome} -> outcome
      _stopped -> {:failed, "left after #{waited} ms without an answer"}
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
