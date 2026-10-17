defmodule ReactiveProxyWeb.PipelinesLive.EditorSync do
  @moduledoc """
  Keeps the pipeline editor and its editing session
  (`ReactiveProxy.Editing.Session`) in step. Pure: no socket, no process.

  The editor keeps its own state for the page (`EditorTree`, the match
  conditions, labels, the form) and changes it the way it always has.
  After a change, `assign_ids/3` gives everything new in it the id the
  session will know it by, `wanted/1` reads the editor's state as a
  document (`ReactiveProxy.Editing.Document`), and
  `ReactiveProxy.Editing.Diff.diff/2` against the session's document gives
  the operations to send. Ids are chosen here, before anything is sent,
  so the editor never waits for the session to name what it added.
  """

  alias ReactiveProxy.Editing.Document
  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxyWeb.PipelinesLive.EditorTree

  @doc """
  The editor's sections and match conditions with every node's `doc_id`,
  every branch's and catch's `eid` and every condition's `"_eid"` set. A
  new node takes the id typed for it when that id is a free slug, else a
  default (`Step.default_id/2`); a new branch, catch or condition is named
  after its editor key, which no other has.
  """
  @spec assign_ids(EditorTree.sections(), map(), Document.t()) :: {EditorTree.sections(), map()}
  def assign_ids(sections, match_conditions, doc) do
    taken = MapSet.new(Document.ids(doc) ++ editor_ids(sections))

    {sections, _taken} =
      Enum.map_reduce(EditorTree.section_names(), taken, fn name, taken ->
        {nodes, taken} = Enum.map_reduce(Map.get(sections, name, []), taken, &node_ids/2)
        {{name, nodes}, taken}
      end)

    {Map.new(sections), condition_ids(match_conditions || %{})}
  end

  defp editor_ids(sections) do
    sections
    |> EditorTree.walk()
    |> Enum.map(fn {node, _list, _index} -> Map.get(node, :doc_id) end)
    |> Enum.reject(&is_nil/1)
  end

  defp node_ids(node, taken) do
    {node, taken} =
      case Map.get(node, :doc_id) do
        nil ->
          id = new_id(node, taken)
          {Map.put(node, :doc_id, id), MapSet.put(taken, id)}

        _id ->
          {node, taken}
      end

    case node.kind do
      :step ->
        {node, taken}

      :choice ->
        {branches, taken} = Enum.map_reduce(node.branches, taken, &part_ids(&1, "b", &2))

        {otherwise, taken} =
          case node.otherwise do
            nil -> {nil, taken}
            list -> Enum.map_reduce(list, taken, &node_ids/2)
          end

        {%{node | branches: branches, otherwise: otherwise}, taken}

      :try ->
        {steps, taken} = Enum.map_reduce(node.steps, taken, &node_ids/2)
        {catches, taken} = Enum.map_reduce(node.catches, taken, &part_ids(&1, "c", &2))
        {%{node | steps: steps, catches: catches}, taken}
    end
  end

  defp part_ids(part, prefix, taken) do
    part = if Map.get(part, :eid), do: part, else: Map.put(part, :eid, "#{prefix}-#{part.key}")
    {steps, taken} = Enum.map_reduce(part.steps, taken, &node_ids/2)
    {%{part | steps: steps, conditions: condition_ids(part.conditions)}, taken}
  end

  defp condition_ids(conditions) do
    Map.new(conditions, fn
      {key, condition} when is_map(condition) ->
        {key, Map.put_new(condition, "_eid", "cond-#{key}")}

      other ->
        other
    end)
  end

  defp new_id(node, taken) do
    typed = String.trim(Map.get(node, :step_id) || "")

    if typed != "" and is_nil(Step.id_error(typed)) and not MapSet.member?(taken, typed) do
      typed
    else
      base =
        case node.kind do
          :step -> node.plugin
          kind -> Atom.to_string(kind)
        end

      Step.default_id(base, taken)
    end
  end

  @doc """
  The document the editor shows. `state` holds `sections`,
  `match_conditions` (the condition editor's map), `labels`, `meta` (the
  form's fields, string keys), `linked_exchange_id` and `strip` (the
  settings a step's plugin editor holds, as stored).
  """
  @spec wanted(map()) :: map()
  def wanted(state) do
    state.sections
    |> EditorTree.to_document(state.strip)
    |> Map.merge(state.meta)
    |> Map.put("conditions", EditorTree.conditions_list(state.match_conditions, true))
    |> Map.put("labels", state.labels || %{})
    |> Map.put("source_exchange_id", state.linked_exchange_id)
  end
end
