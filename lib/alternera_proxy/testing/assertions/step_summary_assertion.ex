defmodule AlterneraProxy.Testing.Assertions.StepSummaryAssertion do
  @moduledoc """
  Asserts what a step's outcome recorded in a pipeline test's run: a field
  of its summary (`field`, dotted: `status`, `call.url`; empty for the
  whole summary as JSON), or `error`, the step's error when the summary has
  no such field. `equals`, `contains` or `exists`. A step runs in several
  phases, each with its own summary: one of them holding is enough. A step
  that did not run fails.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.Testing.Assertions.StepRuns

  @impl true
  def evaluate(config, _request, response) do
    case config |> StepRuns.entries(response) |> StepRuns.ran() do
      [] ->
        why = StepRuns.why_not_run(config, response)
        {:error, %{actual: nil, reason: "Step #{config["step_id"]} did not run (#{why})"}}

      entries ->
        values = Enum.map(entries, &read(&1, config["field"]))
        judged(config, values)
    end
  end

  defp judged(config, values) do
    expected = to_string(config["value"] || "")
    actual = Enum.find(values, List.first(values), &(not is_nil(&1)))

    case Map.get(config, "operator", "equals") do
      operator when operator in ["equals", "contains", "exists"] ->
        if Enum.any?(values, &holds?(operator, &1, expected)),
          do: {:ok, %{actual: actual, expected: expected}},
          else: failed(config, actual, expected)

      operator ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  defp holds?("exists", value, _expected), do: not is_nil(value)
  defp holds?(_operator, nil, _expected), do: false
  defp holds?("equals", value, expected), do: value == expected
  defp holds?("contains", value, expected), do: String.contains?(value, expected)

  defp failed(config, actual, expected) do
    field = if config["field"] in [nil, ""], do: "summary", else: config["field"]

    {:error,
     %{
       actual: actual,
       expected: expected,
       reason: "Step #{config["step_id"]}: #{field} is #{inspect(actual)}"
     }}
  end

  defp read(entry, field) when field in [nil, ""],
    do: entry |> StepRuns.field(:summary) |> text()

  defp read(entry, field) do
    segments = String.split(field, ".")
    summary = StepRuns.field(entry, :summary) || %{}

    case Enum.reduce_while(segments, summary, &step_into/2) do
      nil -> if field == "error", do: text(StepRuns.field(entry, :error))
      value -> text(value)
    end
  end

  defp step_into(segment, %{} = map) do
    case Enum.find(map, fn {key, _value} -> to_string(key) == segment end) do
      {_key, value} -> {:cont, value}
      nil -> {:halt, nil}
    end
  end

  defp step_into(_segment, _value), do: {:halt, nil}

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_atom(value) or is_number(value), do: to_string(value)

  defp text(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _not_json} -> inspect(value)
    end
  end

  @impl true
  def validate_config(%{"pipeline_id" => pipeline, "step_id" => step})
      when is_binary(pipeline) and is_binary(step),
      do: :ok

  def validate_config(_config), do: {:error, "pipeline_id and step_id are required"}

  @impl true
  def supported_operators, do: ["equals", "contains", "exists"]

  @impl true
  def type_label, do: "Step summary"

  @impl true
  def type_description, do: "Validates what a step recorded in its summary"
end
