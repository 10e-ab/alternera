defmodule AlterneraProxy.Pipelines.SharedNames do
  @moduledoc """
  The names under which steps share state across a tenant's pipelines, for
  the editors to suggest: two Throttle steps that give the same name take
  turns from one throttle, so a misspelt name silently splits it.

  A step reports its names through its plugin
  (`c:AlterneraProxy.Plugin.Provisional.Analysis.shared_names/1`,
  `Pipelines.StepAnalysis.shared_names/1`), under the plugin's id. A
  Throttle or Circuit breaker container (`Pipelines.Node`) shares the gate
  of the step plugin of its kind's name (`Pipelines.Guards`: a container
  and a step of one kind with one name enter the same gate), so its `name`
  is counted under that id too.

  Names only, with the pipelines that use them; never the gates' state.
  """

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis

  @typedoc "A name in use and the pipelines that use it, as a step editor gets it."
  @type entry :: %{name: String.t(), used_in: [String.t()]}

  @doc """
  Every `{plugin_id, name}` the nodes of `lists` (a pipeline's lists,
  stored) share state under, in walk order, inside inline For each steps
  too.
  """
  @spec in_lists(map()) :: [{String.t(), String.t()}]
  def in_lists(lists) when is_map(lists) do
    for %{node: node} <- Walk.nodes(lists), entry <- node_names(node), do: entry
  end

  @doc """
  The names in use across `pipelines` (stored, each with its `name` and
  its lists), by plugin id: `%{plugin_id => %{name => [pipeline name]}}`,
  each pipeline named once.
  """
  @spec by_plugin([map()]) :: %{String.t() => %{String.t() => [String.t()]}}
  def by_plugin(pipelines) do
    pipelines
    |> Enum.flat_map(fn pipeline ->
      for {plugin, name} <- in_lists(pipeline), do: {plugin, name, Map.get(pipeline, :name)}
    end)
    |> Enum.reduce(%{}, fn {plugin, name, pipeline}, acc ->
      update_in(acc, [Access.key(plugin, %{}), Access.key(name, [])], &add(&1, pipeline))
    end)
  end

  @doc """
  The names steps of `plugin` share, as a step editor gets them (sorted by
  name): those `by_plugin/1` found elsewhere and those `here` (the
  `in_lists/1` of the pipeline being edited), which say `here_label`.
  """
  @spec for_plugin(map(), String.t() | nil, [{String.t(), String.t()}], String.t()) :: [entry()]
  def for_plugin(elsewhere, plugin, here \\ [], here_label \\ "this pipeline")

  def for_plugin(elsewhere, plugin, here, here_label) when is_binary(plugin) do
    own = for {^plugin, name} <- here, reduce: %{}, do: (acc -> Map.put(acc, name, [here_label]))

    elsewhere
    |> Map.get(plugin, %{})
    |> Map.merge(own, fn _name, others, mine -> mine ++ others end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {name, used_in} -> %{name: name, used_in: used_in} end)
  end

  def for_plugin(_elsewhere, _plugin, _here, _here_label), do: []

  defp add(names, nil), do: names
  defp add(names, pipeline), do: if(pipeline in names, do: names, else: names ++ [pipeline])

  defp node_names(node) do
    case Node.type(node) do
      :step ->
        plugin = to_string(field(node, "plugin"))
        for name <- StepAnalysis.shared_names(node), do: {plugin, name}

      guard when guard in [:throttle, :circuit_breaker] ->
        case Node.settings(node)["name"] do
          name when is_binary(name) and name != "" -> [{Atom.to_string(guard), name}]
          _none -> []
        end

      _container ->
        []
    end
  end

  defp field(node, "plugin"), do: Node.step_kind(node)
  defp field(node, key), do: Map.get(node, key) || Map.get(node, String.to_existing_atom(key))
end
