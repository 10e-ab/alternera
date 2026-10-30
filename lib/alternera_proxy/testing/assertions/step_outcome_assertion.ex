defmodule AlterneraProxy.Testing.Assertions.StepOutcomeAssertion do
  @moduledoc """
  Asserts how a step ended in a pipeline test's run: `equals` or
  `not_equals` a runner outcome (`applied`, `failed`, `skipped`,
  `responded`, `branched`, `caught`, `called`, `disabled`), the first of
  its phases' that was not `skipped`, as the flow's diagram shows it. A
  step that recorded nothing is `not run`.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.Testing.Assertions.StepRuns

  @outcomes ~w(applied failed skipped responded branched caught called disabled)

  @doc "The outcomes a step can be asserted to have."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @impl true
  def evaluate(config, _request, response) do
    actual = config |> StepRuns.entries(response) |> StepRuns.overall()
    expected = to_string(config["value"])

    case Map.get(config, "operator", "equals") do
      "equals" when actual == expected -> {:ok, %{actual: actual, expected: expected}}
      "not_equals" when actual != expected -> {:ok, %{actual: actual, expected: expected}}
      operator when operator in ["equals", "not_equals"] -> failed(config, actual, expected)
      operator -> {:error, "Unknown operator: #{operator}"}
    end
  end

  defp failed(config, actual, expected) do
    {:error,
     %{
       actual: actual,
       expected: expected,
       reason: "Step #{config["step_id"]} ended #{actual}"
     }}
  end

  @impl true
  def validate_config(%{"pipeline_id" => pipeline, "step_id" => step, "value" => value})
      when is_binary(pipeline) and is_binary(step) and is_binary(value),
      do: :ok

  def validate_config(_config), do: {:error, "pipeline_id, step_id and value are required"}

  @impl true
  def supported_operators, do: ["equals", "not_equals"]

  @impl true
  def type_label, do: "Step outcome"

  @impl true
  def type_description, do: "Validates how a step ended"
end
