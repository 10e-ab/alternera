defmodule Alternera.Pipelines.StepOutcomes do
  @moduledoc """
  Puts the outcomes of a phase that runs after the request (the response
  head, and the request and response bodies through
  `Streaming.BodyRewrite.record_outcome/3`) into the execution data the
  recorder writes.

  `Pipelines.Engine` builds each applied pipeline's `execution_data` when
  the request phase has run, all but the steps' entries, which are built
  when the exchange is recorded (below). As recorded, `summary.steps`
  (format 2) holds one entry
  per node the request phase visited, keyed by its `path`, and
  `success`/`error_message` come from the request phase. The response
  and the bodies arrive later, in the forwarder's or codec's process, so
  their outcomes are folded in here: an entry with the same path gains a
  key named after the phase (`response`, `request_body`, `response_body`)
  with the outcome, the plugin's summary and the error, and when the
  entry is the head phase's placeholder for a step that runs in a body
  phase (`:skipped`, nothing more), the entry's own `outcome` becomes the
  phase's (the executions list reads it), and so it does for a step that
  runs in both phases (`checks_head: true`) when its head run was skipped
  by a Configuration step or a later run failed; a node the
  request phase never visited (a response-side step, an On error step) is
  appended as an entry of its own. A failed step marks the execution
  `success: false` with its error unless an earlier failure already did.

  `record_stop/2` records a later phase's answer or uncaught failure
  (`Pipelines.Runner.stop/1`).

  The entries are built only for an exchange that is recorded. Until then
  the execution data is deferred (`defer/1`): `summary.steps` is empty,
  the request phase's outcomes stay where the runner left them
  (`step_outcomes` on the pipeline) and each later phase's are kept beside
  it, large values cut as an entry's are, since a response can stream for
  hours after the step that wrote one. `build/1` makes the entries from
  them, once, where the recording takes the pipelines
  (`record_body_index/2`, `Engine.execution_rows/2`);
  an exchange nobody records, with recording paused or declined, never
  pays for them. What is read of every exchange is there without them: the
  failure marks are set as each phase is recorded, and `costs/1` and
  `timeouts/1` read deferred outcomes as they read entries.
  """

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.StepVars
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld

  @entry_keys [
    :id,
    :path,
    :section,
    :side,
    :phase,
    :type,
    :error_type,
    :branch,
    :branch_name,
    :caught,
    :cache,
    :time_us,
    :reductions,
    :outside_us,
    :outside,
    :memory_peak_bytes,
    :memory_limit_bytes,
    :memory_factor,
    :memory_claim_bytes,
    :memory_claim_wait_ms,
    :largest_record_bytes,
    :written,
    :call_request
  ]

  # What a step holds of the exchange's values: an entry keeps them cut
  # (`StepVars.cut/1`).
  @value_keys [:vars, :outputs, :inputs, :context, :call_context]

  @doc """
  Records `outcomes` (pipeline key → that pipeline's outcomes for `phase`,
  as `Pipelines.Runner` returns them) on the matching pipelines. A pipeline
  without execution data or without outcomes is returned as it was.
  """
  @spec record([map()], atom(), %{optional(term()) => [map()]}) :: [map()]
  def record(pipelines, _phase, outcomes) when outcomes == %{}, do: pipelines

  def record(pipelines, phase, outcomes) when is_list(pipelines) do
    Enum.map(pipelines, fn pipeline ->
      with [_ | _] = pipeline_outcomes <- Map.get(outcomes, key(pipeline)),
           %{summary: %{steps: _}} = data <- Map.get(pipeline, :execution_data) do
        data =
          data |> put_outcomes(phase, pipeline_outcomes) |> mark_failure(phase, pipeline_outcomes)

        Map.put(pipeline, :execution_data, data)
      else
        _ -> pipeline
      end
    end)
  end

  # Deferred: the outcomes wait for `build/1`, the latest phase's first.
  defp put_outcomes(%{deferred: later} = data, phase, outcomes),
    do: %{data | deferred: [{phase, Enum.map(outcomes, &cut_values/1)} | later]}

  defp put_outcomes(%{summary: %{steps: steps} = summary} = data, phase, outcomes),
    do: %{data | summary: %{summary | steps: fold(steps, phase, outcomes)}}

  defp fold(steps, phase, outcomes),
    do: Enum.reduce(outcomes, steps, &put_outcome(&2, phase, &1))

  # The values `summary/1` cuts, cut on the outcome itself (its calls' too).
  # What is cut passes `StepVars.cut/1` again as it is.
  defp cut_values(outcome) do
    outcome =
      Enum.reduce(@value_keys, outcome, fn key, outcome ->
        case outcome do
          %{^key => %{} = values} -> %{outcome | key => StepVars.cut(values)}
          _none -> outcome
        end
      end)

    case outcome do
      %{calls: calls} when is_list(calls) -> %{outcome | calls: Enum.map(calls, &cut_values/1)}
      _outcome -> outcome
    end
  end

  @doc """
  Marks execution data whose `summary.steps` is not built: the entries come
  from the pipeline's `step_outcomes` and what `record/3` adds, when
  `build/1` is asked for them.

  Until then `summary.steps` reads as `[]`, with no sign that a step ran: a
  reader of the entries calls `build/1` first (it returns built data as it
  is), or takes the rows from `Engine.execution_rows/2`.
  """
  @spec defer(map()) :: map()
  def defer(execution_data), do: Map.put(execution_data, :deferred, [])

  @doc """
  The pipelines with the entries of deferred execution data (`defer/1`)
  built. Execution data that is built, or a pipeline without any, is
  returned as it was.
  """
  @spec build([map()]) :: [map()]
  def build(pipelines) when is_list(pipelines), do: Enum.map(pipelines, &build_one/1)

  defp build_one(%{execution_data: %{deferred: later, summary: summary} = data} = pipeline) do
    steps = pipeline |> Map.get(:step_outcomes, []) |> Enum.map(&summary/1)

    steps =
      later
      |> Enum.reverse()
      |> Enum.reduce(steps, fn {phase, outcomes}, steps -> fold(steps, phase, outcomes) end)

    data = data |> Map.delete(:deferred) |> Map.put(:summary, %{summary | steps: steps})
    %{pipeline | execution_data: data}
  end

  defp build_one(pipeline), do: pipeline

  # What `costs/1` and `timeouts/1` walk: the entries, or the outcomes they
  # would be built from.
  defp entries(%{execution_data: %{deferred: later}} = pipeline) do
    Map.get(pipeline, :step_outcomes, []) ++
      Enum.reduce(later, [], fn {_phase, outcomes}, acc -> outcomes ++ acc end)
  end

  defp entries(%{execution_data: %{summary: %{steps: steps}}}), do: steps
  defp entries(_pipeline), do: []

  @doc """
  Records the stop a later phase left (`Pipelines.Runner.stop/1`): an
  answer as `answered_by` (a mock's that replaced a pipeline's as
  `%{test_id}`, with the replaced answer as `replaced_answer_of`), an
  uncaught error as `error` (with its `cause`,
  `Runner.Error.summary/1`; and the execution unsuccessful), the pipeline
  whose On error answered as `handled_by` (nil when none did) and every
  pipeline whose On error ran as `handlers`, in order. A nil stop changes
  nothing.
  """
  @spec record_stop([map()], map() | nil) :: [map()]
  def record_stop(pipelines, nil), do: pipelines

  def record_stop(pipelines, stop) when is_list(pipelines) do
    Enum.map(pipelines, fn pipeline ->
      case Map.get(pipeline, :execution_data) do
        %{summary: %{} = summary} = data ->
          summary =
            summary
            |> Map.put(:handled_by, Map.get(stop, :handled_by))
            |> put_handlers(stop)
            |> put_stop(stop)

          data = %{data | summary: summary} |> mark_stop_failure(pipeline, stop)
          Map.put(pipeline, :execution_data, data)

        _ ->
          pipeline
      end
    end)
  end

  @doc """
  Records on every execution how the exchange indexed its bodies
  (`summary.body_index`, by side): the setting it ran with
  (`Runner.json_index/2`: `"auto"`, `"always"` or `"off"`) and `built`,
  whether a JSON index was built: `"json"`, `"not_json"` (the scan found
  the body is not JSON), `"none"`, and for a side whose body phase did not
  run: `"no_body_steps"` when no step asked for it
  (`Runner.needs_phase?/2`), `"no_body"` when the message has none (a
  request without one, a HEAD, 204 or 304 response: the skip reason
  `summary.body.<side>` holds, `Unheld` kind `:absent`), else `"skipped"`
  (a bypass, a body the proxy did not hold). `exchange` is the runner's,
  whose body phases noted theirs (`:body_index`). It is the recording's
  first step with the pipelines (`Streaming.Recording.exchange_fields/1`),
  so it builds deferred entries too (`build/1`).
  """
  @spec record_body_index([map()], map() | nil) :: [map()]
  def record_body_index([], _exchange), do: []

  def record_body_index(pipelines, exchange) when is_list(pipelines) do
    pipelines = build(pipelines)
    noted = (is_map(exchange) && Map.get(exchange, :body_index)) || %{}

    body_index =
      Map.new([{:request, :request_body}, {:response, :response_body}], fn {side, phase} ->
        {side,
         Map.get(noted, side) ||
           %{
             setting: Atom.to_string(Runner.json_index(pipelines, phase)),
             built: unrun_body(pipelines, side, phase)
           }}
      end)

    Enum.map(pipelines, fn pipeline ->
      case Map.get(pipeline, :execution_data) do
        %{summary: %{} = summary} = data ->
          Map.put(pipeline, :execution_data, %{
            data
            | summary: Map.put(summary, :body_index, body_index)
          })

        _ ->
          pipeline
      end
    end)
  end

  # Why a side's body phase did not run, as `record_body_index/2` records it.
  defp unrun_body(pipelines, side, phase) do
    cond do
      not Runner.needs_phase?(pipelines, phase) -> "no_body_steps"
      Enum.any?(pipelines, &bodiless?(&1, side)) -> "no_body"
      true -> "skipped"
    end
  end

  # The body outcome the codec recorded on the execution
  # (`BodyRewrite.record_outcome/3`) says the message has no body.
  defp bodiless?(pipeline, side) do
    with %{summary: %{body: %{} = body}} <- Map.get(pipeline, :execution_data),
         %{} = outcome <- Map.get(body, side),
         reason when is_binary(reason) <- Map.get(outcome, :reason) do
      Unheld.from_reason(reason).kind == :absent
    else
      _ -> false
    end
  end

  defp put_handlers(summary, %{handlers: handlers}) when is_list(handlers),
    do: Map.put(summary, :handlers, handlers)

  defp put_handlers(summary, _stop), do: summary

  # A mock answered in the pipeline's place (`LocalAnswer.replace_with_mock/3`):
  # the mock is who answered, and the pipeline's answer it replaced is kept.
  defp put_stop(summary, %{status: :respond, replaced_answer_of: %{} = replaced} = stop) do
    summary
    |> Map.put(:answered_by, %{test_id: Map.get(stop, :mock_test_id)})
    |> Map.put(:replaced_answer_of, replaced)
    |> put_error(Map.get(stop, :error))
  end

  defp put_stop(summary, %{status: :respond} = stop) do
    Map.put(summary, :answered_by, %{
      pipeline_id: Map.get(stop, :handled_by) || Map.get(stop, :pipeline_id),
      step_id: Map.get(stop, :step_id)
    })
    |> put_error(Map.get(stop, :error))
  end

  defp put_stop(summary, stop), do: put_error(summary, Map.get(stop, :error))

  defp put_error(summary, %Error{} = error), do: Map.put(summary, :error, Error.summary(error))
  defp put_error(summary, _none), do: summary

  defp mark_stop_failure(%{success: false} = data, _pipeline, _stop), do: data

  defp mark_stop_failure(data, pipeline, %{status: :error, error: %Error{} = error}) do
    if key(pipeline) == error.pipeline_id do
      %{
        data
        | success: false,
          error_message: "step #{error.step_id || "?"} (#{error.type}): #{error.message}"
      }
    else
      data
    end
  end

  defp mark_stop_failure(data, _pipeline, _stop), do: data

  @doc """
  The outcomes On error's handlers left (`Pipelines.Runner.handle_error/5`,
  `upstream_failure/5`: `outcomes_by_handler`), keyed as `record/3` takes
  them: each handler's outcomes on its own pipeline. A handler that is not
  among `applied` is left out.
  """
  @spec by_handler([map()], map()) :: %{optional(term()) => [map()]}
  def by_handler(applied, %{outcomes_by_handler: by_handler}) when is_list(by_handler) do
    for {handler_id, outcomes} <- by_handler,
        pipeline = Enum.find(applied, &(key(&1) == handler_id)),
        pipeline != nil,
        into: %{},
        do: {key(pipeline), outcomes}
  end

  def by_handler(_applied, _handled), do: %{}

  @doc """
  Keys a pipeline the way `record/3` looks it up: the interpreted cache
  names its id `id`, the compiled payload `pipeline_id`.
  """
  @spec key(map()) :: term()
  defdelegate key(pipeline), to: PipelineHook

  @doc """
  One outcome as an execution summary records it (`Pipelines.Runner`'s
  outcome, the keys a recording keeps): the step id (absent for a step
  without one), `path`, `section`, `side`, `phase`, the plugin (or `type` for a
  container), the outcome, `time_us` (the step's own time, its calls'
  excluded; absent for a container and a step that did not run) and
  `reductions` (its reductions alike, `Plugin.Provisional.Reductions`),
  `memory_peak_bytes` and `memory_limit_bytes` (the most memory its own
  process reached and that process's limit, `Plugin.Provisional.HeapPeak`;
  absent for a step that ran in the exchange's process),
  `memory_factor`, `memory_claim_bytes` and `memory_claim_wait_ms` (what
  the step reserved on the held-bytes budget, `Pipelines.BodyClaim`: the
  factor, the bytes and how long it waited for them; absent when it
  reserved nothing, the wait when it did not wait), `largest_record_bytes`
  (the largest record a Script step run per record read from a file, its
  claim a fixed working set beside it, a factor of 1), the
  plugin's summary, the error and its type,
  a choice's `branch`, a try's `caught`, a cache container's `cache`
  (`status`, `key`, `age_s`, `reason`, `skipped_write`), the step's Changes
  record (`written`, `Pipelines.Runner`'s, each value already cut; redacted
  when recorded), a call's nested `calls`, the
  entries a lenient load skipped, and the variables after a step that
  wrote (a value over `StepVars.recorded_bytes/0` cut, `StepVars.cut/1`;
  redacted when the execution is recorded, `StepVars.redact_summary/3`),
  and a Call step's `inputs` alike, with the request (`call_request`) and
  the context (`call_context`, cut alike) the call found.
  The description is not recorded.
  """
  @spec summary(map()) :: map()
  def summary(outcome) do
    base = %{
      plugin: Map.get(outcome, :plugin),
      outcome: outcome.outcome,
      summary: Map.get(outcome, :summary, %{})
    }

    base =
      Enum.reduce(@entry_keys, base, fn key, acc ->
        case Map.get(outcome, key) do
          nil -> acc
          value -> Map.put(acc, key, value)
        end
      end)

    base = if Map.get(outcome, :error), do: Map.put(base, :error, outcome.error), else: base

    base =
      case outcome do
        %{skipped_entries: [_ | _] = skipped} -> Map.put(base, :skipped_entries, skipped)
        _outcome -> base
      end

    base =
      case outcome do
        %{calls: calls} when is_list(calls) -> Map.put(base, :calls, Enum.map(calls, &summary/1))
        _outcome -> base
      end

    # The record keeps a cut copy of a large value (`StepVars.cut/1`): the
    # summary copies the variables after every step that wrote, and its
    # outputs (`Plugin.StepOutputs`) are cut alike.
    # A Call step's inputs (spec 059) and a step's context writes (spec 063)
    # are values like the variables.
    Enum.reduce(@value_keys, base, &put_cut(&2, outcome, &1))
  end

  defp put_cut(base, outcome, key) do
    case Map.get(outcome, key) do
      %{} = values -> Map.put(base, key, StepVars.cut(values))
      _none -> base
    end
  end

  @typedoc """
  What the applied pipelines' steps cost an exchange (`costs/1`): their own
  time by phase, the part of it spent waiting on calls outside the proxy,
  their reductions, and the work they ran outside the BEAM, which the
  reductions leave out (`nil` when they ran none).
  """
  @type costs :: %{
          time: %{atom() => non_neg_integer()},
          outbound: non_neg_integer(),
          reductions: non_neg_integer(),
          outside: %{us: non_neg_integer(), kinds: [String.t()]} | nil
        }

  @doc """
  What the pipelines' execution data records their steps cost, in one walk
  over every entry, the later phases' sub-entries and the calls nested in
  them included (a pipeline without execution data adds nothing):

    * `time`, in µs, by the phase each step ran in (`request`,
      `request_body`, `response`, `response_body`): each entry's `time_us`;
    * `outbound`, in µs: each entry's `summary.outbound_us` (a Request
      step's calls, every attempt and redirect, its failed ones too, and a
      token fetch, an Authorize step's too), a called pipeline's included.
      Part of the steps' time, not added to it;
    * `reductions`: each entry's `reductions` (`Plugin.Provisional.Reductions`), every
      phase's. An entry recorded before steps counted them adds nothing;
    * `outside`: each entry's `outside_us` and the names in its `outside`
      (`Plugin.Provisional.Reductions.add_outside/2`), work the reductions
      do not count; `nil` when no step ran any.

  It runs on every exchange a pipeline applied to, more than once, so it is
  one pass with a tuple for the sums rather than one walk per figure.
  """
  @spec costs([map()]) :: costs()
  def costs(pipelines) when is_list(pipelines) do
    {request, request_body, response, response_body, outbound, reductions, outside_us,
     outside_kinds} =
      for pipeline <- pipelines,
          step <- entries(pipeline),
          reduce: {0, 0, 0, 0, 0, 0, 0, []},
          do: (acc -> walk(step, acc))

    %{
      time: %{
        request: request,
        request_body: request_body,
        response: response,
        response_body: response_body
      },
      outbound: outbound,
      reductions: reductions,
      outside: outside(outside_us, outside_kinds)
    }
  end

  defp outside(_us, []), do: nil
  defp outside(us, kinds), do: %{us: us, kinds: kinds |> Enum.uniq() |> Enum.sort()}

  @later_phases [:request, :request_body, :response, :response_body]

  @doc """
  The steps of `pipelines` whose own timeout ended them, as their execution
  data records it: one `%{step_id, plugin, phase}` per outcome of type
  `timeout`, an entry's or a later phase's sub-entry's (the step id and
  plugin are the entry's, the phase the outcome's). Such a step stopped at
  its timeout itself (a Script's sandbox, a Request step's task, a called
  pipeline's steps) or finished past it and had its result discarded.

  A step the watchdog killed is not here: its outcome went with the killed
  process (`Pipelines.StepWatchdog`). Nor is a `deadline`, the pipeline's
  budget running out, or a called pipeline's own steps (`calls`), which
  are that pipeline's.
  """
  @spec timeouts([map()]) :: [
          %{step_id: String.t() | nil, plugin: String.t() | nil, phase: atom()}
        ]
  def timeouts(pipelines) when is_list(pipelines) do
    for pipeline <- pipelines,
        %{} = entry <- entries(pipeline),
        outcome <- [
          entry | for(key <- @later_phases, %{} = later <- [Map.get(entry, key)], do: later)
        ],
        Map.get(outcome, :error_type) == "timeout" do
      %{
        step_id: Map.get(entry, :id),
        plugin: Map.get(entry, :plugin),
        phase: Map.get(outcome, :phase)
      }
    end
  end

  @doc "`costs/1`'s `time`: the steps' own time in µs by phase."
  @spec step_time([map()]) :: %{atom() => non_neg_integer()}
  def step_time(pipelines) when is_list(pipelines), do: costs(pipelines).time

  @doc "`costs/1`'s `outbound`: the steps' time waiting on outbound calls, in µs."
  @spec outbound_time([map()]) :: non_neg_integer()
  def outbound_time(pipelines) when is_list(pipelines), do: costs(pipelines).outbound

  @doc "`costs/1`'s `reductions`: the steps' reductions, every phase's."
  @spec total_reductions([map()]) :: non_neg_integer()
  def total_reductions(pipelines) when is_list(pipelines), do: costs(pipelines).reductions

  defp walk(%{} = entry, acc) do
    acc
    |> add_time(Map.get(entry, :phase), Map.get(entry, :time_us))
    |> add_outbound(Map.get(entry, :summary))
    |> add_reductions(Map.get(entry, :reductions))
    |> add_outside(Map.get(entry, :outside), Map.get(entry, :outside_us))
    |> walk_calls(Map.get(entry, :calls))
    |> walk_later(Map.get(entry, :request))
    |> walk_later(Map.get(entry, :request_body))
    |> walk_later(Map.get(entry, :response))
    |> walk_later(Map.get(entry, :response_body))
  end

  defp walk(_none, acc), do: acc

  # A later phase's sub-entry, under the key named after its phase.
  defp walk_later(acc, %{} = later), do: walk(later, acc)
  defp walk_later(acc, _none), do: acc

  # The sums are positions in the accumulator: the four phases' time, then
  # outbound time, then reductions, then the time and names outside the BEAM.
  defp add_time(acc, :request, us) when is_integer(us), do: add(acc, 1, us)
  defp add_time(acc, :request_body, us) when is_integer(us), do: add(acc, 2, us)
  defp add_time(acc, :response, us) when is_integer(us), do: add(acc, 3, us)
  defp add_time(acc, :response_body, us) when is_integer(us), do: add(acc, 4, us)
  defp add_time(acc, _phase, _us), do: acc

  defp add_outbound(acc, %{outbound_us: us}) when is_integer(us) and us > 0, do: add(acc, 5, us)
  defp add_outbound(acc, _summary), do: acc

  defp add_reductions(acc, n) when is_integer(n), do: add(acc, 6, n)
  defp add_reductions(acc, _none), do: acc

  defp add_outside(acc, [_ | _] = kinds, us) do
    acc = if is_integer(us), do: add(acc, 7, us), else: acc
    :erlang.setelement(8, acc, kinds ++ :erlang.element(8, acc))
  end

  defp add_outside(acc, _kinds, _us), do: acc

  defp add(acc, position, n),
    do: :erlang.setelement(position, acc, :erlang.element(position, acc) + n)

  defp walk_calls(acc, [call | rest]), do: walk_calls(walk(call, acc), rest)
  defp walk_calls(acc, _done), do: acc

  # The entry for the outcome's node, by path; a node the request phase did
  # not visit gets an entry of its own.
  defp put_outcome(steps, phase, outcome) do
    path = Map.get(outcome, :path)

    case path && Enum.find_index(steps, &(Map.get(&1, :path) == path)) do
      nil ->
        steps ++ [summary(outcome)]

      index ->
        List.update_at(steps, index, &(&1 |> Map.put(phase, entry(outcome)) |> ran(outcome)))
    end
  end

  # The head phase records a step that runs in a body phase as `:skipped`
  # with nothing more (`Runner`'s walk: every step of the side gets an
  # outcome there), a placeholder. When the body phase ran it, its outcome
  # replaces the placeholder's, so the entry says what the step did, as a
  # Choice the head phase passes says what the body phase decided. A step
  # that runs in both phases (`checks_head: true`) keeps its head run's
  # outcome unless a Configuration step left that run out (`left_out`).
  # A later phase's failure is the step's outcome, whatever the head phase
  # recorded: a step that failed in its body run failed.
  # A Choice's branch and a Try's catch come with it. The error, the
  # summary, the time and the rest stay on the phase's sub-entry alone:
  # `costs/1` and `timeouts/1` read both, and would count them twice.
  @lifted_keys [:branch, :branch_name, :caught]

  defp ran(entry, %{outcome: outcome} = later) when outcome != :skipped do
    if placeholder?(entry) or left_out_head?(entry) or outcome == :failed do
      Enum.reduce(@lifted_keys, %{entry | outcome: outcome}, fn key, entry ->
        case Map.get(later, key) do
          nil -> entry
          value -> Map.put(entry, key, value)
        end
      end)
    else
      entry
    end
  end

  defp ran(entry, _later), do: entry

  defp placeholder?(%{outcome: :skipped} = entry),
    do: Map.get(entry, :summary, %{}) == %{} and is_nil(Map.get(entry, :error))

  defp placeholder?(_entry), do: false

  # A head run a Configuration step left out (`Runner`'s `visit_part/3`).
  defp left_out_head?(%{outcome: :skipped, summary: %{left_out: "head"}}), do: true
  defp left_out_head?(_entry), do: false

  defp entry(outcome),
    do: Map.drop(summary(outcome), [:id, :path, :section, :side, :plugin, :type])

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
