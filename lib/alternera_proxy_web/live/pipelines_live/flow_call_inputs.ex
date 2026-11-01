defmodule AlterneraProxyWeb.PipelinesLive.FlowCallInputs do
  @moduledoc """
  The inputs a dry run's Call and For each steps passed, for their boxes
  on the flow, each input's name and its value as text, with a For each's
  item count.

  A step's outcome holds them (`inputs`; a For each's are the ones every
  iteration shares, the element being each iteration's own). A called
  pipeline's outcomes sit under its caller's (`calls`), so a Call inside a
  drawn frame is found by going down them, as `FlowContextValues` does; a
  For each's sit one level further, under its iterations. A Call that runs
  in a loop has one box and several runs: the box says what the last
  recorded iteration passed.

  Only a masked result goes in (`Preview.mask/3`): the values are text as
  the viewer may see them. A Call that passed nothing has no entry; a For
  each has one for its item count.
  """

  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxyWeb.PipelinesLive.FlowStepChanges
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  # How many inputs a box shows before counting the rest.
  @box_inputs 6

  @typedoc "`text` is cut for the box, `title` holds the whole value."
  @type input :: %{name: String.t(), text: String.t(), title: String.t()}

  @typedoc """
  Flow path (scoped) => the first inputs by name, how many more there are
  and those as text for a title, and a For each's items (nil for a Call).
  """
  @type t :: %{
          String.t() => %{
            inputs: [input()],
            more: non_neg_integer(),
            more_title: String.t(),
            items: non_neg_integer() | nil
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
    |> Map.new(fn {path, {inputs, items}} -> {path, entry(inputs, items)} end)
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
    Map.update(found, path, {inputs, items(step)}, fn {seen, _items} ->
      {Map.merge(seen, inputs), items(step)}
    end)
  end

  # A For each that shares nothing still says how many items it went over.
  defp own(found, %{summary: %{items: items}}, path),
    do: Map.put_new(found, path, {%{}, items})

  defp own(found, _step, _path), do: found

  defp called(found, %{calls: [_ | _] = steps} = step, prefix, calls) do
    if to_string(Map.get(step, :plugin)) == "for_each",
      do: iterated(found, step, steps, prefix, calls),
      else: framed(found, step, steps, prefix, calls)
  end

  defp called(found, _step, _prefix, _calls), do: found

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

  defp items(%{summary: %{items: items}}), do: items
  defp items(_step), do: nil

  defp entry(inputs, items) do
    {shown, rest} =
      inputs
      |> Enum.sort_by(fn {name, _value} -> to_string(name) end)
      |> Enum.map(&input/1)
      |> Enum.split(@box_inputs)

    %{
      inputs: shown,
      more: length(rest),
      more_title: Enum.map_join(rest, "\n", &"#{&1.name} = #{&1.text}"),
      items: items
    }
  end

  defp input({name, value}) do
    text = PreviewInputs.text(value)

    %{
      name: to_string(name),
      text: FlowStepChanges.cut(text),
      title: "#{name} = #{text}"
    }
  end
end
