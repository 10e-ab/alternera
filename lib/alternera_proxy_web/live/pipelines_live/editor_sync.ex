defmodule AlterneraProxyWeb.PipelinesLive.EditorSync do
  @moduledoc """
  Keeps the pipeline editor and its editing session
  (`AlterneraProxy.Editing.Session`) in step. Pure: no socket, no process.

  The editor keeps its own state for the page (`EditorTree`, the match
  conditions, labels, the form) and changes it the way it always has.
  After a change, `assign_ids/3` gives everything new in it the id the
  session will know it by, `wanted/1` reads the editor's state as a
  document (`AlterneraProxy.Editing.Document`), and
  `AlterneraProxy.Editing.Diff.diff/2` against the session's document gives
  the operations to send. Ids are chosen here, before anything is sent,
  so the editor never waits for the session to name what it added.
  """

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxyWeb.EditingPostedFields
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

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
        case node do
          %{steps: steps} ->
            {steps, taken} = Enum.map_reduce(steps, taken, &node_ids/2)
            {%{node | steps: steps}, taken}

          _no_steps ->
            {node, taken}
        end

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

      # A cache's conditions are set whole (`set_cache`): no editing ids.
      :cache ->
        {steps, taken} = Enum.map_reduce(node.steps, taken, &node_ids/2)
        {%{node | steps: steps}, taken}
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
  `match_conditions` (the condition editor's map), `labels`, `parameters`
  (the declared parameters, stored form; left out, the document's stay),
  `context` (the declared context, likewise),
  `meta` (the form's fields, string keys), `linked_exchange_id` and
  `strip` (the settings a step's plugin editor holds, as stored).
  """
  @spec wanted(map()) :: map()
  def wanted(state) do
    state.sections
    |> EditorTree.to_document(state.strip)
    |> Map.merge(state.meta)
    |> Map.put("conditions", EditorTree.conditions_list(state.match_conditions, true))
    |> Map.put("labels", state.labels || %{})
    |> put_parameters(state)
    |> put_context(state)
    |> Map.put("source_exchange_id", state.linked_exchange_id)
  end

  defp put_parameters(doc, %{parameters: parameters}) when is_list(parameters),
    do: Map.put(doc, "parameters", parameters)

  defp put_parameters(doc, _state), do: doc

  defp put_context(doc, %{context: context}) when is_list(context),
    do: Map.put(doc, "context", context)

  defp put_context(doc, _state), do: doc

  @node_text_fields ["step_id", "description", "timeout_ms"]

  @doc """
  The values another client's operations changed in fields this page
  shows as text, as `EditingFocus` takes them (`editing:field-value`,
  `AlterneraProxyWeb.EditingPostedFields`): a pipeline field
  (`{"meta", field}`) and a step's id, description and timeout
  (`{id, field}`; a renamed step goes by its new id). `before` and `after`
  are the session's document before and after the operations.
  """
  @spec field_values(map(), map(), [map()]) :: [map()]
  def field_values(before, after_ops, ops) do
    ops
    |> Enum.flat_map(fn
      %{"type" => "set_meta", "field" => field} ->
        EditingPostedFields.change("meta", field, 0, before[field], after_ops[field])

      %{"type" => "set_node", "id" => id, "field" => "step_id", "value" => new}
      when is_binary(new) ->
        EditingPostedFields.change(new, "step_id", 0, id, new)

      %{"type" => "set_node", "id" => id, "field" => field} when field in @node_text_fields ->
        from = (Document.find(before, id) || %{})[field]
        to = (Document.find(after_ops, id) || %{})[field]
        EditingPostedFields.change(id, field, 0, from, to)

      _op ->
        []
    end)
    |> Enum.uniq_by(&{&1.node, &1.field, &1.input})
  end

  @doc "The pipeline's own fields another client's operations set (`set_meta`)."
  @spec fields_set([map()]) :: [String.t()]
  def fields_set(ops), do: for(%{"type" => "set_meta", "field" => field} <- ops, do: field)
end
