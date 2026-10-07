defmodule ReactiveProxy.Pipelines.StepOutcomes do
  @moduledoc """
  Puts the outcomes of a phase that runs after the request (the response
  head, and the request and response bodies through
  `Streaming.BodyRewrite.record_outcome/3`) into the execution data the
  recorder writes.

  `Pipelines.Engine` builds each applied pipeline's `execution_data` when
  the request phase has run: `summary.steps` holds one entry per step, and
  `success`/`error_message` come from the request phase. The response
  and the bodies arrive later, in the forwarder's or codec's process, so
  their outcomes are folded in here: the step's entry gains a key named
  after the phase (`response`, `request_body`, `response_body`) with the
  outcome, the plugin's summary and the error, and a failed step marks the
  execution `success: false` with its error unless an earlier failure
  already did.
  """

  @doc """
  Records `outcomes` (pipeline key → that pipeline's outcomes for `phase`,
  as `Pipelines.Runner` returns them, each with its `step` position) on the
  matching pipelines. A pipeline without execution data or without
  outcomes is returned as it was.
  """
  @spec record([map()], atom(), %{optional(term()) => [map()]}) :: [map()]
  def record(pipelines, _phase, outcomes) when outcomes == %{}, do: pipelines

  def record(pipelines, phase, outcomes) when is_list(pipelines) do
    Enum.map(pipelines, fn pipeline ->
      with [_ | _] = pipeline_outcomes <- Map.get(outcomes, key(pipeline)),
           %{summary: %{steps: steps} = summary} = data <- Map.get(pipeline, :execution_data) do
        steps =
          Enum.reduce(pipeline_outcomes, steps, fn outcome, acc ->
            List.update_at(acc, outcome.step, &Map.put(&1, phase, entry(outcome)))
          end)

        data =
          %{data | summary: %{summary | steps: steps}}
          |> mark_failure(phase, pipeline_outcomes)

        Map.put(pipeline, :execution_data, data)
      else
        _ -> pipeline
      end
    end)
  end

  @doc """
  Keys a pipeline the way `record/3` looks it up: the interpreted cache
  names its id `id`, the compiled payload `pipeline_id`.
  """
  @spec key(map()) :: term()
  def key(pipeline), do: Map.get(pipeline, :id) || Map.get(pipeline, :pipeline_id)

  defp entry(outcome) do
    base = %{outcome: outcome.outcome, summary: outcome.summary}
    base = if outcome.error, do: Map.put(base, :error, outcome.error), else: base

    # The variables after a step that wrote (`Pipelines.Runner`).
    case outcome do
      %{vars: vars} -> Map.put(base, :vars, vars)
      _outcome -> base
    end
  end

  # `transform-1 (transform, response)` (step id, plugin id, phase), or
  # `transform (response)` for a step without a step id.
  defp failed_step(%{id: step_id, plugin: plugin}, phase) when is_binary(step_id),
    do: "#{step_id} (#{plugin}, #{phase})"

  defp failed_step(%{plugin: plugin}, phase), do: "#{plugin} (#{phase})"

  defp mark_failure(%{success: false} = data, _phase, _outcomes), do: data

  defp mark_failure(data, phase, outcomes) do
    case Enum.find(outcomes, &(&1.outcome == :failed)) do
      nil ->
        data

      failure ->
        %{
          data
          | success: false,
            error_message: "step #{failed_step(failure, phase)}: #{failure.error}"
        }
    end
  end
end
