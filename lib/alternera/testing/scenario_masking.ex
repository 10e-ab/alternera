defmodule Alternera.Testing.ScenarioMasking do
  @moduledoc """
  Masks a `Alternera.Testing.ScenarioExecution` for a caller who may not see
  the tenant's recorded values (`Alternera.MaskingAccess`).

  A request step's `details` hold what its exchange held (headers, query
  params, bodies) and what its assertions compared, so they are masked as an
  exchange and a test execution are (`Alternera.DataMasker`,
  `Alternera.Testing.TestDisplayMasking`). The JSON:API reads come here
  through `Testing.Preparations.MaskApiScenarioExecutions`, the MCP tools
  through `Alternera.Mcp.TestingTools`. The primary `:read` stays raw; the
  Scenarios page shows no recorded value of a step.

  The keys are strings in a row read back and atoms in the record a run
  answers with, so both are looked for.
  """

  alias Alternera.DataMasker
  alias Alternera.Testing.ScenarioExecution
  alias Alternera.Testing.TestDisplayMasking

  @doc "`execution` with every recorded value of its steps masked under `scope`."
  @spec mask(struct(), DataMasker.scope()) :: struct()
  def mask(execution, :unmasked), do: execution

  def mask(%ScenarioExecution{} = execution, scope) do
    case execution.step_results do
      steps when is_list(steps) ->
        masked = Enum.map(steps, &mask_step(&1, scope))
        reason = failure_reason(execution.failure_reason, Enum.zip(steps, masked), scope)
        %{execution | step_results: masked, failure_reason: reason}

      # Left out by a `fields[...]` param: the reason cannot be matched to
      # its step, whose assertions say what in it is recorded.
      _not_loaded ->
        %{execution | failure_reason: hidden(execution.failure_reason)}
    end
  end

  # The execution's reason is the one of the step that failed first.
  defp failure_reason(reason, steps, scope) when is_binary(reason) do
    case Enum.find(steps, fn {step, _masked} -> field(step, :error_message) == reason end) do
      {_step, masked} -> field(masked, :error_message)
      nil -> DataMasker.mask_body(reason, scope)
    end
  end

  defp failure_reason(reason, _steps, _scope), do: reason

  defp hidden(reason) when is_binary(reason), do: Alternera.Settings.default_mask_value()
  defp hidden(reason), do: reason

  defp mask_step(step, scope) do
    details = field(step, :details) || %{}

    # What the masking of a test execution reads.
    compared = %{
      assertion_results: field(details, :assertion_results),
      failure_reason: field(step, :error_message)
    }

    step
    |> update(:error_message, fn _ -> TestDisplayMasking.failure_reason(compared, scope) end)
    |> update(:details, fn details ->
      details
      |> update(:request_headers, &DataMasker.mask_headers(&1, scope))
      |> update(:response_headers, &DataMasker.mask_headers(&1, scope))
      |> update(:query_params, &DataMasker.mask_query_params(&1, scope))
      |> update(:request_body, &DataMasker.mask_body(&1, scope))
      |> update(:response_body, &DataMasker.mask_body(&1, scope))
      |> update(:target_url, &DataMasker.mask_url_query(&1, scope))
      |> update(:assertion_results, fn _ ->
        TestDisplayMasking.assertion_results(compared, scope)
      end)
    end)
  end

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp update(map, key, fun) do
    Enum.reduce([key, Atom.to_string(key)], map, fn key, map ->
      case map do
        %{^key => value} when not is_nil(value) -> Map.put(map, key, fun.(value))
        _ -> map
      end
    end)
  end
end
