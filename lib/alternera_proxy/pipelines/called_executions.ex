defmodule AlterneraProxy.Pipelines.CalledExecutions do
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

  A called pipeline's own calls give rows too, at any depth, each under
  the calling step of the pipeline that made it. A row is failed when its
  call's entry carries an error or a step of the call failed: a failure
  deeper down is the error of every calling step it rose through
  (`Runner`), so it fails each of their rows; one a Try caught does not.

  The row is its caller's with the callee's id, revision, steps, outcome
  and error, and `called_by` in its summary: `pipeline_id`, `step_id` and
  `path` of the calling step, `calls`, and the `inputs` the held call was
  given (`Pipeline.private`'s parameters, which a test of the pipeline
  starts from), and the `request` (method, URL, headers) and `context` the
  call found, which the test starts from too. Read the entries with atom
  or string keys.
  """

  alias AlterneraProxy.Pipelines.RecordedCalls

  @typedoc "A recorder row: a pipeline's id and its execution data."
  @type row :: %{id: term(), execution_data: map()}

  @doc """
  The rows of the pipelines `rows`' pipelines called, one per calling
  step, after the caller's (see the moduledoc). `[]` when none called.
  """
  @spec rows([row()]) :: [row()]
  def rows(rows) when is_list(rows), do: Enum.flat_map(rows, &called_rows/1)
  def rows(_other), do: []

  defp called_rows(%{execution_data: %{pipeline_id: caller_id} = data}) when caller_id != nil do
    data
    |> Map.get(:summary, %{})
    |> field(:steps)
    |> entries()
    |> groups(to_string(caller_id))
    |> Enum.map(&row(&1, data))
  end

  defp called_rows(_row), do: []

  # The calls under `steps`, grouped by the calling step of the pipeline
  # that made them, in the order the steps ran, the
  # key `{caller_id, step_path, step_id, callee_id}`: `[{key, calling, [entry]}]`,
  # `calling` the caller's step entry.
  defp groups(steps, caller_id) do
    steps
    |> collect(caller_id, nil, {[], 0})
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
  # the top. Returns `{[{key, %{entry, calling, order}}], count}`, newest
  # first, `count` the next `order`.
  defp collect(steps, caller_id, calling, acc) do
    Enum.reduce(steps, acc, fn entry, {found, count} = acc ->
      calling_step = calling || entry
      callee = RecordedCalls.callee_id(entry)

      if callee != nil and not loop?(entry) do
        key = {caller_id, field(calling_step, :path), field(calling_step, :id), callee}
        acc = {[{key, %{entry: entry, calling: calling_step, order: count}} | found], count + 1}
        entry |> RecordedCalls.nested() |> collect(callee, nil, acc)
      else
        entry |> RecordedCalls.nested() |> collect(caller_id, calling_step, acc)
      end
    end)
  end

  # A For each's own entry: its `calls` are its iterations, each a call
  # entry of its own (`summary.item`), not the called pipeline's steps.
  defp loop?(entry) do
    to_string(field(entry, :plugin)) == "for_each" and
      entry |> field(:summary) |> field(:item) |> is_nil()
  end

  defp row({{caller_id, path, step_id, callee}, calling, calls}, data) do
    held = Enum.find(calls, &failed?/1) || hd(calls)
    steps = RecordedCalls.nested(held)
    summary = Map.get(data, :summary, %{})

    # The request and context the call found are on the calling step's
    # entry (`Runner`'s `call_at/2`): a For each records them once, not per
    # iteration; a script's calls record none.
    called_by =
      %{pipeline_id: caller_id, step_id: step_id, path: path, calls: length(calls)}
      |> put_present(:inputs, field(held, :inputs))
      |> put_present(:request, field(calling, :call_request))
      |> put_present(:context, field(calling, :call_context))

    %{
      id: callee,
      execution_data: %{
        data
        | pipeline_id: callee,
          pipeline_revision: revision(held),
          summary: summary |> Map.put(:steps, steps) |> Map.put(:called_by, called_by),
          success: not failed?(held),
          error_message: error_message(held)
      }
    }
  end

  defp failed?(entry) do
    to_string(field(entry, :outcome)) == "failed" or field(entry, :error) not in [nil, ""] or
      Enum.any?(RecordedCalls.nested(entry), &(to_string(field(&1, :outcome)) == "failed"))
  end

  defp error_message(entry) do
    case field(entry, :error) do
      error when is_binary(error) and error != "" ->
        "called by step #{field(entry, :id) || "?"}: #{error}"

      _none ->
        case Enum.find(RecordedCalls.nested(entry), &(to_string(field(&1, :outcome)) == "failed")) do
          nil -> nil
          step -> "step #{field(step, :id) || field(step, :plugin)}: #{failure(step)}"
        end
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
