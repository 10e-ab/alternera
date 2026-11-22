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

  Two runs use `caller/3`: the preview of a pipeline another calls (spec
  059 FR-009, `Pipelines.Preview`'s `:inputs` `call`) and a call test of
  one (`Pipelines.TestRun`, `input.kind` `"call"`). A trigger's run uses
  `trigger_caller/3`. The caller carries the
  pipeline's id and name, so the run's steps are said to be the
  pipeline's, and it matches any request (`host_pattern` `*`, no
  conditions), so a test's cascade takes it; the pipeline's own
  privacy does not come with it. Every caller here is marked
  `call_harness?`: no request was matched against the pipeline, so its
  execution records no match time (`Engine`'s `match_ns`).
  """

  alias AlterneraProxy.Pipelines.Runner

  @step_id "call-harness"

  # The variable a trigger's run keeps the call's result in.
  @result_var "trigger_result"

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
    |> Map.take([
      :id,
      :name,
      :tenant_id,
      :deadline_ms,
      :body_max_bytes,
      :over_limit,
      :request_body_index,
      :response_body_index
    ])
    |> Map.merge(%{
      host_pattern: "*",
      conditions: [],
      priority: 0,
      enabled: true,
      call_harness?: true
    })
    |> Map.merge(harness)
    |> with_callee(prepared, values)
  end

  @doc """
  The caller of `prepared` that a trigger's run uses
  (`Pipelines.Triggers.Run`): its Call step passes `templates`, a map of
  input name to template, as a Call step's stored inputs, so they resolve
  in the run's exchange (tenant variables and secrets among them) as any
  Call step's do. `opts`: `:tenant_id`, and `:timeout_ms`, the trigger's
  limit on a run (default `Runner.default_timeout_ms/0`).

  The trigger is the caller, so its limit is the run's: the Call step's
  timeout and the harness's deadline, the budget a called pipeline runs
  on. The pipeline's own `deadline_ms` does not apply to it, as it does
  not to any pipeline a Call step runs (`Runner`, "Pipeline calls").

  The pipeline's On error is the harness's: nothing calls a triggered
  pipeline but the trigger, so what answers a request the pipeline
  matched answers its run too. A failure no try caught goes to it, with
  the failed step as `error.step`, and its answer is the run's (a Validate
  step's 400 a source trigger rejects, `Triggers.Verdict`); when it does
  not answer, the run fails closed. An Async step's run
  (`async_caller/3`) keeps the rule of a call: the pipeline's On error does
  not run there.

  The caller is marked `harness_run?`, as the Async and message callers
  built on it are: the run's exchange records one row, the pipeline's,
  as a run of it rather than a call, and not the harness's own row
  (`Engine.build_execution_records/4`, `CalledExecutions`).
  """
  @spec trigger_caller(map(), %{String.t() => String.t()}, keyword()) :: map()
  def trigger_caller(prepared, templates, opts) when is_map(templates) do
    timeout_ms = Keyword.get(opts, :timeout_ms, Runner.default_timeout_ms())

    inputs =
      templates
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {name, template} -> %{"name" => name, "value" => template} end)

    # The result goes to a variable and the Respond step answers with it, so
    # the run always answers: with an empty body when the call returned
    # nothing, which a To row into the response body would leave unanswered.
    step = %{
      "id" => @step_id,
      "plugin" => "call",
      "timeout_ms" => timeout_ms,
      "settings" => %{
        "pipeline_id" => to_string(Map.get(prepared, :id) || @step_id),
        "inputs" => inputs,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => @result_var}}]
      }
    }

    answer = %{
      "id" => @step_id <> "-answer",
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body_from" => %{"in" => "vars", "name" => @result_var}}
    }

    harness =
      Runner.prepare(%{implementation: [step, answer]}, %{
        tenant_id: Keyword.get(opts, :tenant_id),
        pipeline_id: Map.get(prepared, :id),
        pipeline_name: Map.get(prepared, :name),
        dry_run?: false
      })

    prepared
    # The revision too: a run that failed before the pipeline's steps ran
    # is written as the harness's row (`CalledExecutions`), at the
    # pipeline's revision as any run.
    |> Map.take([
      :id,
      :name,
      :revision,
      :tenant_id,
      :body_max_bytes,
      :over_limit,
      :request_body_index,
      :response_body_index
    ])
    |> Map.merge(%{
      host_pattern: "*",
      conditions: [],
      priority: 0,
      enabled: true,
      deadline_ms: timeout_ms,
      call_harness?: true,
      # A run of the pipeline, not a call of it: its exchange records the
      # pipeline's row alone, without the harness's (`CalledExecutions`).
      harness_run?: true
    })
    |> Map.merge(harness)
    |> with_on_error(prepared, Keyword.get(opts, :on_error, true))
    |> with_callee_only(prepared)
  end

  @doc """
  The caller of `prepared` that an Async step's run uses
  (`Pipelines.AsyncRun`): as `trigger_caller/3`'s, it always answers,
  with what the pipeline returned, but its Call step passes `values`, the
  inputs the Async step resolved in its own exchange, as a script's call
  passes them. `opts`: `:tenant_id`, and `:async_by`, which an inline
  scope's run passes: the caller carries it, so the run's execution is
  written as one row marked as the scope's run, not as the harness's row
  and its call's (`Engine.build_execution_records/4`,
  `CalledExecutions`).
  """
  @spec async_caller(map(), map(), keyword()) :: map()
  def async_caller(prepared, values, opts) when is_map(values) do
    prepared
    |> trigger_caller(%{}, Keyword.put(opts, :on_error, false))
    |> with_callee(prepared, values)
    |> with_async_by(Keyword.get(opts, :async_by))
  end

  @doc """
  The caller of `prepared` that a source trigger's run uses
  (`Pipelines.Triggers.MessageRun`): `trigger_caller/3`'s, whose stored
  `templates` resolve in the run's exchange, with `message` passed over
  them as the call input `message`. The caller carries `consumed`, the
  message's `message_id` and `receive_count`, which the run's rows are
  marked with (`Engine.build_execution_records/4`), so Executions shows
  them.

  The caller refuses a body it cannot take (`over_limit` `"refuse"`,
  whatever the pipeline says), so the door fails its body steps rather
  than skipping them; the run's exchange carries `no_bypass`, which does
  the same for every pipeline the run reaches (`MessageRun`).
  """
  @spec message_caller(map(), %{String.t() => String.t()}, map(), keyword()) :: map()
  def message_caller(prepared, templates, message, opts) when is_map(message) do
    prepared
    |> trigger_caller(templates, opts)
    |> Map.put(:over_limit, "refuse")
    |> with_callee(prepared, %{"message" => message})
    |> Map.put(:consumed, %{
      message_id: Map.get(message, "id"),
      receive_count: Map.get(message, "receive_count")
    })
  end

  # The pipeline's On error as the harness's (`trigger_caller/3`).
  defp with_on_error(harness, prepared, true),
    do: Map.put(harness, :on_error, Map.get(prepared, :on_error))

  defp with_on_error(harness, _prepared, false), do: harness

  # The marked run is a row of the holding pipeline; an inline callee
  # carries that pipeline's revision (`Runner`'s `async_spec`), which
  # `trigger_caller/3` keeps.
  defp with_async_by(caller, nil), do: caller
  defp with_async_by(caller, %{} = async_by), do: Map.put(caller, :async_by, async_by)

  defp with_callee_only(%{id: @step_id, opts: %{} = opts} = step, callee),
    do: %{step | opts: Map.put(opts, :callee, callee)}

  defp with_callee_only(%{} = map, callee) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, with_callee_only(value, callee)} end)

  defp with_callee_only(list, callee) when is_list(list),
    do: Enum.map(list, &with_callee_only(&1, callee))

  defp with_callee_only(other, _callee), do: other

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
