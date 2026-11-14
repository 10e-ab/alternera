defmodule AlterneraProxyWeb.PipelinesLive.FlowCallInputs do
  @moduledoc """
  The inputs a dry run's Call, For each and Script steps passed, for their
  boxes on the flow, each input's name and its value as text, with a For
  each's item count and a Script's call count.

  A step's outcome holds them (`inputs`; a For each's are the ones every
  iteration shares, the element being each iteration's own). A called
  pipeline's outcomes sit under its caller's (`calls`), so a Call inside a
  drawn frame is found by going down them, as `FlowContextValues` does; a
  For each's sit one level further, under its iterations. A Call that runs
  in a loop has one box and several runs: the box says what the last
  recorded iteration passed.

  A Script's `pipeline.call`s sit under it too, one outcome per call that
  reached its pipeline, in the order they ran, each with that call's
  `inputs`. No callee is drawn inside a Script, so its box says how many
  calls it made and what the last passed, and when the calls went to more
  than one pipeline, which pipeline that last was. A Script in a loop has
  one box and several runs: the box adds up their calls. A Script that
  failed has no `calls` in its outcome, and no box.

  Only a masked result goes in (`Preview.mask/3`): the values are text as
  the viewer may see them. A Call that passed nothing has no entry; a For
  each has one for its item count, a Script for its call count.
  """

  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowStepChanges
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  # How many inputs a box shows before counting the rest.
  @box_inputs 6

  @typedoc "`text` is cut for the box, `title` holds the whole value."
  @type input :: %{name: String.t(), text: String.t(), title: String.t()}

  @typedoc """
  Flow path (scoped) => the first inputs by name, how many more there are
  and those as text for a title, a For each's items (nil otherwise) and
  a Script's calls (nil otherwise), `pipeline` naming the one the inputs
  went to when the calls went to more than one.
  """
  @type t :: %{
          String.t() => %{
            inputs: [input()],
            more: non_neg_integer(),
            more_title: String.t(),
            items: non_neg_integer() | nil,
            calls: %{count: pos_integer(), pipeline: String.t() | nil} | nil
          }
        }

  @doc "How many inputs a box shows before counting the rest."
  @spec box_inputs() :: pos_integer()
  def box_inputs, do: @box_inputs

  @doc """
  The inputs of the masked dry-run `result`; `calls` are the flow's call
  frames (`FlowState`'s `calls`, the step's flow path => `scope`), so a
  callee's steps come under the paths the canvas draws them at. A callee
  no frame draws is left out.
  """
  @spec build(map(), map()) :: t()
  def build(result, calls) do
    result
    |> PreviewSetup.outcomes()
    |> walk("", calls, %{})
    |> Map.new(fn {path, {inputs, items, script}} -> {path, entry(inputs, items, script)} end)
  end

  defp walk(steps, prefix, calls, found) do
    Enum.reduce(steps, found, fn step, found ->
      found
      |> own(step, prefix <> to_string(Map.get(step, :path)))
      |> called(step, prefix, calls)
    end)
  end

  # One step can have an outcome per phase, each with the same inputs.
  defp own(found, %{inputs: %{} = inputs} = step, path) when map_size(inputs) > 0 do
    Map.update(found, path, {inputs, items(step), nil}, fn {seen, _items, script} ->
      {Map.merge(seen, inputs), items(step), script}
    end)
  end

  # A For each that shares nothing still says how many items it went over.
  defp own(found, %{summary: %{items: items}}, path),
    do: Map.put_new(found, path, {%{}, items, nil})

  defp own(found, _step, _path), do: found

  defp called(found, %{calls: [_ | _] = steps} = step, prefix, calls) do
    case to_string(Map.get(step, :plugin)) do
      "for_each" ->
        iterated(found, step, steps, prefix, calls)

      "async" ->
        started(found, step, steps, prefix, calls)

      "call" ->
        framed(found, step, steps, prefix, calls)

      _plugin ->
        scripted_and_drawn(found, steps, prefix <> to_string(Map.get(step, :path)), calls)
    end
  end

  defp called(found, _step, _prefix, _calls), do: found

  # A Script's own entry, and the callees drawn in it, each from its last
  # call (`FlowGraph.script_callee_runs/3`).
  defp scripted_and_drawn(found, steps, path, calls) do
    calls
    |> FlowGraph.script_callee_runs(path, steps)
    |> Enum.reduce(scripted(found, steps, path), fn {scope, run}, found ->
      walk(run, scope <> ":", calls, found)
    end)
  end

  # An Async run in place (a dry run) keeps what ran as its calls: the
  # steps it holds at their stored paths, or a callee's in the frame.
  defp started(found, step, steps, prefix, calls) do
    inside = "#{Map.get(step, :path)}/async/"

    {held, callee} =
      Enum.split_with(steps, &String.starts_with?(to_string(Map.get(&1, :path)), inside))

    framed(walk(held, prefix, calls, found), step, callee, prefix, calls)
  end

  # An iteration's own outcome stands at the For each's path: what ran in
  # it is under it, the steps a For each holds at their stored paths, in
  # the same pipeline, and a callee's in the frame.
  defp iterated(found, step, iterations, prefix, calls) do
    inside = "#{Map.get(step, :path)}/each/"

    {held, callee} =
      iterations
      |> Enum.flat_map(&List.wrap(Map.get(&1, :calls)))
      |> Enum.split_with(&String.starts_with?(to_string(Map.get(&1, :path)), inside))

    framed(walk(held, prefix, calls, found), step, callee, prefix, calls)
  end

  defp framed(found, step, steps, prefix, calls) do
    case Map.get(calls, prefix <> to_string(Map.get(step, :path))) do
      %{scope: scope} -> walk(steps, scope <> ":", calls, found)
      nil -> found
    end
  end

  # One outcome per call: a failed call's own, its callee's nested under it.
  defp scripted(found, steps, path) do
    last = List.last(steps)
    pipelines = steps |> Enum.map(&pipeline/1) |> MapSet.new()

    Map.update(
      found,
      path,
      {inputs(last), nil, script(length(steps), pipelines, last)},
      fn {_inputs, _items, earlier} ->
        {inputs(last), nil,
         script(earlier.count + length(steps), MapSet.union(earlier.pipelines, pipelines), last)}
      end
    )
  end

  defp script(count, pipelines, last) do
    %{count: count, pipelines: pipelines, last: called_name(last)}
  end

  defp pipeline(%{summary: summary}), do: Map.get(summary, :pipeline_id)

  defp called_name(%{summary: summary}),
    do: Map.get(summary, :pipeline_name) || Map.get(summary, :pipeline_id)

  defp inputs(step), do: Map.get(step, :inputs) || %{}

  defp items(%{summary: %{items: items}}), do: items
  defp items(_step), do: nil

  defp entry(inputs, items, script) do
    {shown, rest} =
      inputs
      |> Enum.sort_by(fn {name, _value} -> to_string(name) end)
      |> Enum.map(&input/1)
      |> Enum.split(@box_inputs)

    %{
      inputs: shown,
      more: length(rest),
      more_title: Enum.map_join(rest, "\n", &"#{&1.name} = #{&1.text}"),
      items: items,
      calls: calls(script)
    }
  end

  defp calls(nil), do: nil

  defp calls(%{count: count, pipelines: pipelines, last: last}),
    do: %{count: count, pipeline: if(MapSet.size(pipelines) > 1, do: last)}

  defp input({name, value}) do
    text = PreviewInputs.text(value)

    %{
      name: to_string(name),
      text: FlowStepChanges.cut(text),
      title: "#{name} = #{text}"
    }
  end
end
