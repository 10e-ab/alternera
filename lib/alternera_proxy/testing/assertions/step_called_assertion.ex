defmodule AlterneraProxy.Testing.Assertions.StepCalledAssertion do
  @moduledoc """
  Asserts how many times a step ran in a pipeline test's run: `exactly`,
  `at_least` or `never`, with `value` the count (`never` takes none). The
  step is named by `pipeline_id` and `step_id`, as a stub names it; how
  calls are counted is `StepRuns`'s.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.Testing.Assertions.StepRuns

  @impl true
  def evaluate(config, _request, response) do
    actual = StepRuns.calls(config, response)
    expected = count(config["value"])

    case Map.get(config, "operator", "exactly") do
      "exactly" when actual == expected -> {:ok, %{actual: actual, expected: expected}}
      "at_least" when actual >= expected -> {:ok, %{actual: actual, expected: expected}}
      "never" when actual == 0 -> {:ok, %{actual: 0, expected: 0}}
      "exactly" -> failed(config, "exactly #{times(expected)}", actual, expected)
      "at_least" -> failed(config, "at least #{times(expected)}", actual, expected)
      "never" -> failed(config, "never", actual, 0)
      operator -> {:error, "Unknown operator: #{operator}"}
    end
  end

  defp failed(config, wanted, actual, expected) do
    {:error,
     %{
       actual: actual,
       expected: expected,
       reason: "Step #{config["step_id"]} was called #{times(actual)}, expected #{wanted}"
     }}
  end

  defp times(1), do: "1 time"
  defp times(count), do: "#{count} times"

  defp count(value) when is_integer(value) and value >= 0, do: value

  defp count(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {count, ""} when count >= 0 -> count
      _other -> 0
    end
  end

  defp count(_value), do: 0

  @impl true
  def validate_config(%{"pipeline_id" => pipeline, "step_id" => step})
      when is_binary(pipeline) and is_binary(step),
      do: :ok

  def validate_config(_config), do: {:error, "pipeline_id and step_id are required"}

  @impl true
  def supported_operators, do: ["exactly", "at_least", "never"]

  @impl true
  def type_label, do: "Step called"

  @impl true
  def type_description, do: "Validates how many times a step ran"
end
