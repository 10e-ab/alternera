defmodule Alternera.Specs.Proof do
  @moduledoc """
  A scenario's proof state, computed from its question and the latest
  results of the pipeline tests linked to it; never stored.

    * `:question`: the scenario has a question. It wins over every other
      state: what is asked may change what the scenario says.
    * `:failing`: the latest result of a linked test is a failure.
    * `:cannot_run`: none failed, but a linked test could not run at all: it
      has no recorded answer for a call, say. Nothing is known of the scenario.
    * `:proven`: at least one linked test, and the latest result of every
      one passed.
    * `:not_run`: linked tests, none failed and not all have passed: one
      never ran (or last ran while it was disabled).
    * `:no_test`: no linked test that counts.

  Only enabled tests count: a disabled test proves nothing and fails
  nothing, so a scenario whose linked tests are all disabled is
  `:no_test`. The rule over the outcomes is
  `Testing.PipelineTestVerdict.of/1`. A request's scenario changes are
  judged by this module too (`Intakes.ScenarioChanges`).
  """

  alias Alternera.Testing.PipelineTestVerdict

  @states [:proven, :failing, :cannot_run, :not_run, :no_test, :question]
  @words %{
    proven: "proven",
    failing: "failing",
    cannot_run: "cannot-run",
    not_run: "not-run",
    no_test: "untested",
    question: "question"
  }

  @type state :: :proven | :failing | :cannot_run | :not_run | :no_test | :question

  @doc "The proof states, in the order counts are listed."
  @spec states() :: [state()]
  def states, do: @states

  @doc """
  The state of a scenario with this `question` and these linked tests,
  each `%{enabled: boolean, outcome: atom | nil}`.
  """
  @spec state(String.t() | nil, [%{enabled: boolean(), outcome: atom() | nil}]) :: state()
  def state(question, _tests) when is_binary(question), do: :question

  def state(nil, tests) do
    case PipelineTestVerdict.of(for(%{enabled: true} = test <- tests, do: test.outcome)) do
      :passes -> :proven
      :fails -> :failing
      :cannot_run -> :cannot_run
      :not_run -> :not_run
      :none -> :no_test
    end
  end

  @doc "How many of `states` are in each state, every state named."
  @spec counts([state()]) :: %{state() => non_neg_integer()}
  def counts(states),
    do: Map.merge(Map.new(@states, &{&1, 0}), Enum.frequencies(states))

  @doc "A state as the one word `Specs.Library.brief/1` says it with."
  @spec word(state()) :: String.t()
  def word(state), do: Map.fetch!(@words, state)
end
