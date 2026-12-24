defmodule Alternera.Testing.PipelineTestVerdict do
  @moduledoc """
  What a set of pipeline tests comes to by their latest stored outcomes
  (`Testing.PipelineTests.latest_results/2`): the one rule behind a line's
  check on a request's Hand over (`Intakes.Built.result/2`) and a
  scenario's proof in a spec (`Specs.Proof`).

  An outcome is a `Testing.PipelineTestResult` outcome, or `nil` for a
  test that never ran. A failure is `:failed`, `:stopped_matching`,
  `:answered_by_another` or `:error`; a test that was skipped as
  `:disabled` neither passed nor failed.
  """

  @failing [:failed, :stopped_matching, :answered_by_another, :error]

  @type outcome ::
          :passed
          | :failed
          | :stopped_matching
          | :answered_by_another
          | :disabled
          | :error
          | nil

  @doc "The outcomes that are a failure."
  @spec failing() :: [atom()]
  def failing, do: @failing

  @doc "Whether a latest outcome is a failure."
  @spec failing?(outcome()) :: boolean()
  def failing?(outcome), do: outcome in @failing

  @doc """
  What the tests with these latest outcomes come to: `:fails` when one
  failed, `:passes` when every one passed, `:not_run` when none failed and
  not all have passed (one never ran, or ran disabled), and `:none` for
  no tests at all.
  """
  @spec of([outcome()]) :: :passes | :fails | :not_run | :none
  def of([]), do: :none

  def of(outcomes) do
    cond do
      Enum.any?(outcomes, &failing?/1) -> :fails
      Enum.all?(outcomes, &(&1 == :passed)) -> :passes
      true -> :not_run
    end
  end
end
