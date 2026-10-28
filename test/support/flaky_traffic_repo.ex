defmodule AlterneraProxy.FlakyTrafficRepo do
  @moduledoc """
  A stand-in for the traffic repo that fails its first N `insert_all/3` calls
  with a pool error and then delegates to the sandboxed `Repo`.

  Writers reached from an unlinked `Task` resolve their repo through the
  `:traffic_repo` app env (see `Pipelines.Engine.traffic_repo/0`), which makes
  that indirection the only seam a test has for provoking a transient database
  failure in one. Delegating to `AlterneraProxy.Repo` rather than `TrafficRepo`
  keeps the write on the connection the test env already points that indirection
  at, so the rows stay visible to the test.

  Attempts are counted in a named Agent the test owns:

      {:ok, _} = Agent.start_link(fn -> 0 end, name: AlterneraProxy.FlakyTrafficRepo)
      AlterneraProxy.FlakyTrafficRepo.fail_next(2)
  """

  @failures_key {__MODULE__, :failures}

  @doc """
  Fail the next `n` insert_all/3 calls before delegating. Stored in
  `:persistent_term` because the caller is a Task, not the test process.

  `:persistent_term` outlives the test that set it, so every caller owes a
  `reset/0` on exit — otherwise the next user of this repo inherits a failure
  budget it never asked for.
  """
  def fail_next(n) when is_integer(n) and n >= 0 do
    :persistent_term.put(@failures_key, n)
  end

  @doc "Clear the failure budget. Call from `on_exit/1` after `fail_next/1`."
  def reset do
    :persistent_term.erase(@failures_key)
    :ok
  end

  @doc "How many insert_all/3 calls this repo has seen since the Agent started."
  def attempts, do: Agent.get(__MODULE__, & &1)

  def insert_all(table, records, opts) do
    attempt = count_attempt()

    if attempt != :not_counted and attempt <= :persistent_term.get(@failures_key, 0) do
      raise DBConnection.ConnectionError, "queue timeout (simulated)"
    else
      AlterneraProxy.Repo.insert_all(table, records, opts)
    end
  end

  # The Agent is linked to the test process, so a straggler Task that outlives
  # the test reaches this with no counter to bump. Counting is diagnostics, not
  # behaviour — a dead counter must not turn a delegated write into an exit.
  defp count_attempt do
    Agent.get_and_update(__MODULE__, &{&1 + 1, &1 + 1})
  catch
    :exit, _ -> :not_counted
  end
end
