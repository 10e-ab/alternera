defmodule AlterneraProxy.Pipelines.OutsideWork do
  @moduledoc """
  The node's running total of pipeline step work that ran outside the
  BEAM's schedulers (`Plugin.Provisional.Reductions.add_outside/2`): how
  many steps did some, and their wall-clock microseconds there. The runner
  adds each step's (`count/1`) as it takes it onto the step's outcome, and
  the Observatory's load-test probe reads the totals before and after a
  scenario (`Testing.LoadTestProbe`), so a run whose reductions per request
  leave such work out says so.

  Two `:counters` slots, created once at boot (`init/0`) and kept in
  `:persistent_term`: an add is an atomic increment, and nothing waits on
  a process. Cumulative since the node started; only differences mean
  anything.
  """

  @key {__MODULE__, :counters}

  @doc "Creates the counters; the application calls it before anything runs a step."
  @spec init() :: :ok
  def init do
    case :persistent_term.get(@key, nil) do
      nil -> :persistent_term.put(@key, :counters.new(2, [:write_concurrency]))
      _made -> :ok
    end
  end

  @doc "Adds a step's work outside the BEAM, as the runner took it; `nil` adds nothing."
  @spec count(%{us: non_neg_integer()} | nil) :: :ok
  def count(%{us: us}) when is_integer(us) do
    case :persistent_term.get(@key, nil) do
      nil ->
        :ok

      ref ->
        :counters.add(ref, 1, 1)
        :counters.add(ref, 2, us)
    end
  end

  def count(_none), do: :ok

  @doc "The totals since the node started: `steps` that ran work outside, and its `us`."
  @spec totals() :: %{steps: non_neg_integer(), us: non_neg_integer()}
  def totals do
    case :persistent_term.get(@key, nil) do
      nil -> %{steps: 0, us: 0}
      ref -> %{steps: :counters.get(ref, 1), us: :counters.get(ref, 2)}
    end
  end
end
