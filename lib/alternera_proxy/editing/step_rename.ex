defmodule AlterneraProxy.Editing.StepRename do
  @moduledoc """
  The operations that take what refers to a step along when its id
  changes in an editing session's document (`Editing.Document`), sent
  right after the `set_node` that changes it, so a refused id changes
  nothing (`Pipelines.StepRefs` says what a reference is):

    * `set_settings` for each step whose settings read it (a step output
      location, a template, a script's `steps[...]`);
    * `replace_condition` for each branch or catch condition that names
      it (a `step` condition, or a template in a value);
    * `set_cache` for a cache's `skip_lookup_when` or `store_when` that
      does.
  """

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.StepRefs

  @eid "_eid"

  @doc "The operations that point `doc`'s references to step `old` at `new`."
  @spec ops(map(), String.t(), String.t()) :: [map()]
  def ops(doc, old, new) when is_binary(old) and is_binary(new) and old != new do
    Enum.flat_map(Flow.names(), fn section ->
      (doc[section] || [])
      |> Node.walk(section, fn node, _path -> node_ops(node, old, new) end)
      |> List.flatten()
    end)
  end

  def ops(_doc, _old, _new), do: []

  defp node_ops(node, old, new) do
    case Node.type(node) do
      :step -> settings_ops(node, old, new)
      :choice -> conditions_ops(node["branches"], old, new)
      :try -> conditions_ops(node["catches"], old, new)
      :cache -> cache_ops(node, old, new)
      _guard -> []
    end
  end

  # The step whole, so its plugin can rewrite its own text.
  defp settings_ops(%{"id" => id, "settings" => %{} = settings} = step, old, new) do
    case StepRefs.rename(Map.take(step, ["plugin", "settings"]), old, new) do
      %{"settings" => ^settings} -> []
      %{"settings" => renamed} -> [%{"type" => "set_settings", "id" => id, "settings" => renamed}]
    end
  end

  defp settings_ops(_node, _old, _new), do: []

  defp conditions_ops(parts, old, new) do
    for %{} = part <- List.wrap(parts),
        %{@eid => eid} = condition when is_binary(eid) <- List.wrap(part["when"]),
        renamed = StepRefs.rename(condition, old, new),
        renamed != condition,
        do: %{
          "type" => "replace_condition",
          "id" => eid,
          "condition" => Map.delete(renamed, @eid)
        }
  end

  defp cache_ops(%{"id" => id} = node, old, new) do
    for field <- ~w(skip_lookup_when store_when),
        conditions = node[field],
        is_list(conditions),
        renamed = StepRefs.rename(conditions, old, new),
        renamed != conditions,
        do: %{"type" => "set_cache", "id" => id, "field" => field, "value" => renamed}
  end

  defp cache_ops(_node, _old, _new), do: []
end
