defmodule AlterneraProxy.Pipelines.CallHarness do
  @moduledoc """
  A pipeline run as another calls it: a caller of one Call step whose
  callee is the pipeline (`:callee`, `Runner`) and whose inputs are the
  values given, as a script's call passes them (`:input_values`), with a
  To row that makes the call's result the response.

  The call binds the values (`Declarations.bind/3`: a missing required one
  is `input_error`) and runs Before, own Implementation steps and After,
  its pivot skipped, so what comes out is what a caller gets: a Return's
  value, else the last producing step's output. The caller's Implementation
  holds only the call, so it answers with that result once its request
  head phase is done.

  Two runs use it: the preview of a pipeline another calls (spec 059
  FR-009, `Pipelines.Preview`'s `:inputs` `call`) and a call test of one
  (`Pipelines.TestRun`, `input.kind` `"call"`). The caller carries the
  pipeline's id and name, so the run's steps are said to be the
  pipeline's, and it matches any request (`host_pattern` `*`, no
  conditions), so a test's cascade takes it; the pipeline's own
  privacy does not come with it.
  """

  alias AlterneraProxy.Pipelines.Runner

  @step_id "call-harness"

  @doc "The id of the harness's Call step."
  @spec step_id() :: String.t()
  def step_id, do: @step_id

  @doc """
  The caller of `prepared` (the pipeline with its steps prepared) passing
  `values`. `opts`: `:tenant_id`, and `:dry_run?` (the preview's own
  preparation, true there).
  """
  @spec caller(map(), map(), keyword()) :: map()
  def caller(prepared, values, opts) when is_map(values) do
    step = %{
      "id" => @step_id,
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => to_string(Map.get(prepared, :id) || @step_id),
        "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
      }
    }

    harness =
      Runner.prepare(%{implementation: [step]}, %{
        tenant_id: Keyword.get(opts, :tenant_id),
        pipeline_id: Map.get(prepared, :id),
        pipeline_name: Map.get(prepared, :name),
        dry_run?: Keyword.get(opts, :dry_run?, false)
      })

    prepared
    |> Map.take([:id, :name, :tenant_id, :deadline_ms, :body_max_bytes, :over_limit])
    |> Map.merge(%{host_pattern: "*", conditions: [], priority: 0, enabled: true})
    |> Map.merge(harness)
    |> with_callee(prepared, values)
  end

  @doc """
  The outcomes of a run of the caller with the harness's own Call step
  replaced by what it ran: the pipeline's steps.
  """
  @spec unwrapped([map()]) :: [map()]
  def unwrapped(outcomes) do
    Enum.flat_map(outcomes, fn
      %{id: @step_id} = outcome -> Map.get(outcome, :calls) || []
      outcome -> [outcome]
    end)
  end

  @doc """
  `request` with the context the pipelines around a call wrote (spec 063),
  on the runner's state as a door's request carries it. It has no owner,
  so every step reads it (`Runner`'s `visible_context/1`). Empty values
  leave it as it is.
  """
  @spec with_context(map(), map() | nil) :: map()
  def with_context(request, values) when is_map(values) and map_size(values) > 0 do
    context =
      Map.new(values, fn {name, value} -> {to_string(name), %{value: value, owner: nil}} end)

    Map.update(request, :pipeline_state, %{context: context}, &Map.put(&1, :context, context))
  end

  def with_context(request, _values), do: request

  @doc "The harness's Call step's own outcome among `outcomes`, or nil."
  @spec call_outcome([map()]) :: map() | nil
  def call_outcome(outcomes), do: Enum.find(outcomes, &match?(%{id: @step_id}, &1))

  defp with_callee(%{id: @step_id, opts: %{} = opts} = step, callee, values),
    do: %{step | opts: Map.merge(opts, %{callee: callee, input_values: values})}

  defp with_callee(%{} = map, callee, values) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, with_callee(value, callee, values)} end)

  defp with_callee(list, callee, values) when is_list(list),
    do: Enum.map(list, &with_callee(&1, callee, values))

  defp with_callee(other, _callee, _values), do: other
end
