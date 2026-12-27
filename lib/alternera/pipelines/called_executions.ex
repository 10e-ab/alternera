defmodule Alternera.Pipelines.CalledExecutions do
  @moduledoc """
  The execution rows of the pipelines an exchange's pipelines called.

  Only the pipelines a request matched have execution data of their own
  (`Engine.applied_pipelines`); a pipeline they called ran inside the
  calling step, and its step entries are recorded under that step's entry
  (`calls`, `RecordedCalls`). So that a called pipeline, a private one
  above all, has executions of its own (its Executions list, its health,
  its metrics, tests made from its runs), `rows/1` gives it a row beside
  its caller's, on the same exchange, with the steps it ran as its own.

  One row per calling step, not per call: a Call step's row holds its one
  call; a For each, which calls once per element, and a Script's
  `pipeline.call`s of one pipeline give one row together, holding the
  first call that failed, else the first, and saying how many calls the
  step made (`called_by.calls`). A loop of hundreds of elements would
  otherwise write hundreds of rows for one step, each the same pipeline
  on the same exchange.

  An inline scope's steps (a For each's, an Async step's run in place)
  are the holding pipeline's, though their entries name it as a callee:
  marked `summary.inline`, they give no row; the walk goes through them
  as through the pipeline's own list, and a call in them gets a row under
  the step that made it. A pipeline calling itself is a call like any.

  A called pipeline's own calls give rows too, at any depth, each under
  the calling step of the pipeline that made it. A row is failed when its
  call's entry carries an error or a step of the call failed: a failure
  deeper down is the error of every calling step it rose through
  (`Runner`), so it fails each of their rows; one a Try caught does not.

  A call reaches the phases after the request too (a callee's body step
  runs in the body phase), and `StepOutcomes` records those under the
  calling step's entry, a key per phase (`response`, `request_body`,
  `response_body`) with that phase's `calls`. Before the rows are built
  each entry's phase `calls` are folded into its `calls` the same way
  (`RecordedCalls.fold_phases/1`): a step the request phase visited gains the phase's
  key, one it did not is appended. So a called pipeline's row shows each
  of its steps in every phase it ran, and a failure in a later phase
  fails its row as one in the request phase does.

  The row is its caller's with the callee's id, revision, steps, outcome
  and error, and `called_by` in its summary: `pipeline_id`, `step_id` and
  `path` of the calling step, `calls`, and the `inputs` the held call was
  given (`Pipeline.private`'s parameters, which a test of the pipeline
  starts from), and the `request` (method, URL, headers) and `context` the
  call found, which the test starts from too. Read the entries with atom
  or string keys.

  A run through a harness is no call: a trigger's run, a consumed
  message's and an Async step's run are each a caller of one Call step
  (`CallHarness.trigger_caller/3` and the callers built on it) carrying
  the run pipeline's id, whose execution data is marked `harness_run?`.
  Its harness's own call (its `CallHarness.step_id/0` step among the
  harness's top-level steps, not a called pipeline's step of that id) is
  the run: that row is written without `called_by` and without the
  harness's `answered_by` (its Respond answered the run's request, not the
  pipeline's steps), its error naming the pipeline's step that failed, and
  the harness's own row is not written (`harness_run?/1`). So a run is one
  row of the pipeline, at its revision, holding its steps, matched as a
  request's would be. A run whose call failed before the pipeline's steps
  ran has no such call entry: then the harness's row itself is written as
  the run, with its error and no steps but its On error's. The steps the
  harness ran itself besides its Call and Respond, the pipeline's On error
  (which the harness runs, `CallHarness.trigger_caller/3`), are the run's
  too and follow the call's on its row. The calls the pipeline makes get
  `called_by` rows as any do.

  An inline Async scope's run (`Pipelines.AsyncRun`) is such a run whose
  harness carries the holding pipeline's id and `async_by` (the holding
  pipeline's id, the scope step's id and path, and the starting
  exchange's id): its run row is marked `async_by` as well, a row of the
  holding pipeline holding the scope's steps.

  What is a call is `RecordedCalls.call?/1`'s: in the exchange that
  started an Async run, the step's entry names the started pipeline
  (`summary.pipeline_id`) but its steps ran in the run's own exchange, so
  it gives no row; where a pipeline test or the preview ran the pipeline
  at the step (`summary.dry_run`), it is a call like any.
  """

  alias Alternera.Pipelines.CallHarness
  alias Alternera.Pipelines.RecordedCalls
  alias Alternera.Pipelines.Runner.Error

  @typedoc "A recorder row: a pipeline's id and its execution data."
  @type row :: %{id: term(), execution_data: map()}

  @doc """
  The rows of the pipelines `rows`' pipelines called, one per calling
  step, after the caller's (see the moduledoc). `[]` when none called.
  """
  @spec rows([row()]) :: [row()]
  def rows(rows) when is_list(rows), do: Enum.flat_map(rows, &called_rows/1)
  def rows(_other), do: []

  @doc """
  Whether `row` is a run's harness (a trigger's, a message's or an Async
  step's), whose run is written as its call's row (`rows/1`) and not as a
  row of its own.
  """
  @spec harness_run?(row()) :: boolean()
  def harness_run?(%{execution_data: data}), do: run_data?(data)
  def harness_run?(_row), do: false

  defp run_data?(%{harness_run?: true}), do: true
  defp run_data?(%{async_by: %{}}), do: true
  defp run_data?(_data), do: false

  defp called_rows(%{execution_data: %{pipeline_id: caller_id} = data} = harness)
       when caller_id != nil do
    steps =
      data
      |> Map.get(:summary, %{})
      |> field(:steps)
      |> entries()
      |> Enum.map(&RecordedCalls.fold_phases/1)

    groups = groups(steps, to_string(caller_id))
    run? = run_data?(data)
    own = if run?, do: own_steps(steps), else: []

    rows =
      Enum.map(groups, fn group ->
        row = row(group, without_harness_answer(data))
        if run? and harness_call?(group), do: with_own_steps(row, own), else: row
      end)

    # A run whose call failed before the pipeline's steps ran (no callee
    # found, its inputs refused) leaves no call entry of the harness: the
    # harness's row itself is the run then, so a failed run is never left
    # without a row.
    if run? and not Enum.any?(groups, &harness_call?/1),
      do: [failed_run(harness, own) | rows],
      else: rows
  end

  defp called_rows(_row), do: []

  # A run's answer is its harness's Respond, a step no pipeline holds: no
  # row of the run, the run's own or a call's under it, names it.
  defp without_harness_answer(data) do
    if run_data?(data),
      do: Map.update(data, :summary, %{}, &Map.delete(&1, :answered_by)),
      else: data
  end

  # The steps a run's harness ran itself besides its Call and Respond: the
  # pipeline's On error, which `CallHarness.trigger_caller/3` gives the
  # harness, so that an error no try caught reaches it. They are the run's
  # steps, at the pipeline's own paths (`on_error/…`).
  # Told by each step's recorded section, not its id: an On error step may
  # have any id, the harness's own among them.
  defp own_steps(steps), do: Enum.filter(steps, &(to_string(field(&1, :section)) == "on_error"))

  defp with_own_steps(row, []), do: row

  defp with_own_steps(%{execution_data: data} = row, own),
    do: %{row | execution_data: update_in(data, [:summary, :steps], &(&1 ++ own))}

  defp harness_call?({{_caller, _path, _step_id, _callee, harness?}, _calling, _calls}),
    do: harness?

  defp failed_run(%{execution_data: data} = harness, own) do
    summary = data |> Map.get(:summary, %{}) |> Map.put(:steps, own)

    execution_data =
      data
      |> Map.drop([:async_by, :harness_run?])
      |> Map.put(:summary, summary)
      |> as_run(Map.get(data, :async_by))

    %{harness | execution_data: execution_data}
  end

  # The run's row, from the harness's call or the harness's own row:
  # without the harness's `answered_by`, marked `async_by` for an inline
  # Async scope's run, and with its error naming the pipeline's step that
  # failed rather than the harness's Call step.
  defp as_run(execution_data, async_by) do
    summary =
      execution_data
      |> Map.get(:summary, %{})
      |> Map.delete(:answered_by)
      |> put_present(:async_by, async_by)
      |> scope_error(execution_data.pipeline_id)

    execution_data
    |> Map.put(:summary, summary)
    |> Map.update(:error_message, nil, &without_harness_step/1)
    |> run_error_message()
  end

  # The harness's error names its own Call step; the step that failed is
  # under `error.step` (`Runner.Error`). It is the run's only when it is
  # the run pipeline's: a pipeline that pipeline called keeps the call's.
  defp scope_error(%{error: %{} = error} = summary, pipeline_id) do
    step = field(error, :step)

    if is_binary(field(step, :id)) and
         to_string(field(step, :pipeline_id)) == to_string(pipeline_id),
       do: %{summary | error: Map.put(error, :step_id, field(step, :id))},
       else: summary
  end

  defp scope_error(summary, _pipeline_id), do: summary

  # A call's message names the calling step (`error_message/1`); a run's
  # calling step is the harness's, which nobody wrote.
  defp without_harness_step(message) when is_binary(message),
    do: String.replace_prefix(message, "called by step #{CallHarness.step_id()}: ", "")

  defp without_harness_step(message), do: message

  defp run_error_message(%{summary: %{error: %{} = error}} = execution_data),
    do: Map.put(execution_data, :error_message, Error.row_message(error))

  defp run_error_message(execution_data), do: execution_data

  # The calls under `steps`, grouped by the calling step of the pipeline
  # that made them, in the order the steps ran, the
  # key `{caller_id, step_path, step_id, callee_id, harness?}`:
  # `[{key, calling, [entry]}]`, `calling` the caller's step entry and
  # `harness?` whether the call is the harness's own (`CallHarness`), made
  # by its step in the row's top-level steps rather than by a step of the
  # same id in a called pipeline.
  defp groups(steps, caller_id) do
    steps
    |> collect(caller_id, nil, true, {[], 0})
    |> elem(0)
    |> Enum.reverse()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {_key, [first | _]} -> first.order end)
    |> Enum.map(fn {key, [first | _] = found} ->
      {key, first.calling, Enum.map(found, & &1.entry)}
    end)
  end

  # Walks `steps` of pipeline `caller_id`; `calling` is the caller's step
  # the walk is under (a For each's iterations, a Script's calls), nil at
  # the top; `outer?` whether `steps` are the row's own, not a called
  # pipeline's. Returns `{[{key, %{entry, calling, order}}], count}`,
  # newest first, `count` the next `order`.
  defp collect(steps, caller_id, calling, outer?, acc) do
    Enum.reduce(steps, acc, fn entry, {found, count} = acc ->
      calling_step = calling || entry
      callee = if RecordedCalls.call?(entry), do: RecordedCalls.callee_id(entry)

      cond do
        inline?(entry) ->
          entry |> RecordedCalls.nested() |> collect(caller_id, calling, outer?, acc)

        callee != nil and not loop?(entry) ->
          step_id = field(calling_step, :id)
          harness? = outer? and step_id == CallHarness.step_id()
          key = {caller_id, field(calling_step, :path), step_id, callee, harness?}
          acc = {[{key, %{entry: entry, calling: calling_step, order: count}} | found], count + 1}
          entry |> RecordedCalls.nested() |> collect(callee, nil, false, acc)

        true ->
          entry |> RecordedCalls.nested() |> collect(caller_id, calling_step, outer?, acc)
      end
    end)
  end

  # An inline scope's entry (a For each's or an Async step's own steps, in
  # place: `summary.inline`) and its iterations: the steps under it are the
  # pipeline's own, walked as if they stood in its list, each call in them
  # under the step that made it.
  defp inline?(entry), do: entry |> field(:summary) |> field(:inline) == true

  # A For each's own entry: its `calls` are its iterations, each a call
  # entry of its own (`summary.item`), not the called pipeline's steps.
  defp loop?(entry) do
    to_string(field(entry, :plugin)) == "for_each" and
      entry |> field(:summary) |> field(:item) |> is_nil()
  end

  defp row({{caller_id, path, step_id, callee, harness?}, calling, calls}, data) do
    held = Enum.find(calls, &failed?/1) || hd(calls)
    steps = RecordedCalls.nested(held)

    summary =
      data
      |> Map.get(:summary, %{})
      |> consumed_only_by_harness(harness?)
      |> Map.drop([:draft_run, :draft_save])
      |> put_present(:draft_run, held |> field(:summary) |> field(:draft_run))
      |> put_present(:draft_save, held |> field(:summary) |> field(:draft_save))

    # The request and context the call found are on the calling step's
    # entry (`Runner`'s `call_at/2`): a For each records them once, not per
    # iteration; a script's calls record none.
    called_by =
      %{pipeline_id: caller_id, step_id: step_id, path: path, calls: length(calls)}
      |> put_present(:inputs, field(held, :inputs))
      |> put_present(:request, field(calling, :call_request))
      |> put_present(:context, field(calling, :call_context))

    execution_data = %{
      Map.drop(data, [:async_by, :harness_run?])
      | pipeline_id: callee,
        pipeline_revision: revision(held),
        summary: Map.put(summary, :steps, steps),
        success: not failed?(held),
        error_message: error_message(held)
    }

    %{id: callee, execution_data: marked(execution_data, data, harness?, called_by)}
  end

  # A run's harness's own call is the run (moduledoc); every other call
  # is a called pipeline's.
  defp marked(execution_data, data, true = _harness?, called_by) do
    if run_data?(data),
      do: as_run(execution_data, Map.get(data, :async_by)),
      else: put_in(execution_data, [:summary, :called_by], called_by)
  end

  defp marked(execution_data, _data, _harness?, called_by),
    do: put_in(execution_data, [:summary, :called_by], called_by)

  # A consumed message's mark (`summary.consumed`) stays on the run's own
  # rows, the harness's and the pipeline it calls, not on the pipelines that
  # pipeline calls in turn, even from a step of the harness step's id.
  defp consumed_only_by_harness(summary, true = _harness?), do: summary
  defp consumed_only_by_harness(summary, false), do: Map.delete(summary, :consumed)

  defp failed?(entry) do
    Enum.any?(
      RecordedCalls.phases(entry),
      &(failed_outcome?(&1) or field(&1, :error) not in [nil, ""])
    ) or
      Enum.any?(RecordedCalls.nested(entry), &failed_step?/1)
  end

  defp failed_outcome?(entry), do: to_string(field(entry, :outcome)) == "failed"

  defp failed_step?(step), do: Enum.any?(RecordedCalls.phases(step), &failed_outcome?/1)

  defp error_message(entry) do
    case Enum.find_value(RecordedCalls.phases(entry), &error_text/1) do
      error when is_binary(error) ->
        "called by step #{field(entry, :id) || "?"}: #{error}"

      nil ->
        case Enum.find(RecordedCalls.nested(entry), &failed_step?/1) do
          nil ->
            nil

          step ->
            failed = Enum.find(RecordedCalls.phases(step), &failed_outcome?/1)
            "step #{field(step, :id) || field(step, :plugin)}: #{failure(failed)}"
        end
    end
  end

  defp error_text(entry) do
    case field(entry, :error) do
      error when is_binary(error) and error != "" -> error
      _none -> nil
    end
  end

  # A failed step records its error; one that records none still failed.
  defp failure(step) do
    case field(step, :error) do
      error when is_binary(error) and error != "" -> error
      _none -> "failed"
    end
  end

  defp revision(entry) do
    case entry |> field(:summary) |> field(:pipeline_revision) do
      revision when is_integer(revision) and revision > 0 -> revision
      _none -> nil
    end
  end

  defp entries(steps) when is_list(steps), do: Enum.filter(steps, &is_map/1)
  defp entries(_other), do: []

  defp put_present(map, _key, value) when value in [nil, %{}], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp field(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
