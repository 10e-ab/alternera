defmodule AlterneraProxy.Pipelines.UnfilledSettings do
  @moduledoc """
  The save check's warning for a step that leaves a required configurable
  setting empty (`AlterneraProxy.Plugin.configurable_fields/1`) when no
  Configuration step that can run before it sets that setting
  (`plugins.<id>.<key>`, checked at save by the Configuration plugin). Such a
  step fails `not_configured` when it runs (`Pipelines.Runner.Fill`); the
  warning says so at save, when the step is written, instead of at the
  first request.

  A Configuration step counts when it is in the pipeline itself, in a
  pipeline of the tenant that can wrap it (`Pipelines.Nesting.wrappers/2`)
  or in one that calls it (`Pipelines.Callers`), anywhere in it and
  whatever conditions it runs under: which steps run depends on the
  request, so the check warns only when nothing could fill the setting.
  A disabled step is not checked, and a disabled Configuration step does
  not count.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin

  @doc """
  The warnings for `lists` (the pipeline's sections by name, as written)
  of `pipeline` (`id`, `tenant_id`, `name`, `priority`, `host_pattern`,
  `conditions`, `enabled`): one per step and setting nothing fills.
  """
  @spec warnings(map(), map()) :: [String.t()]
  def warnings(lists, pipeline) do
    case empty_required(lists) do
      [] ->
        []

      empty ->
        own = set_keys(lists)

        case Enum.reject(empty, &MapSet.member?(own, {&1.plugin, &1.key})) do
          [] -> []
          unfilled -> unfilled |> without(others(lists, pipeline)) |> Enum.map(&message/1)
        end
    end
  end

  # Each enabled plugin step's required configurable settings it leaves
  # empty, as `%{step, plugin, key, label}`.
  defp empty_required(lists) do
    for {node, _path} <- nodes(lists),
        is_map(node),
        Node.type(node) == :step,
        not Node.disabled?(node),
        plugin = Node.step_kind(node),
        is_binary(plugin),
        {:ok, module} <- [PluginRegistry.fetch(plugin)],
        settings = Node.settings(node),
        %{required: true, key: key} = field <- Plugin.configurable_fields(module),
        Plugin.empty_setting?(Map.get(settings, key)) do
      %{step: Node.id(node), plugin: plugin, key: key, label: Map.get(field, :label) || key}
    end
  end

  # The `{plugin, key}` pairs the enabled Configuration steps among
  # `lists` set: their `plugins` map as stored, which the Configuration
  # plugin checked when it was saved; `step_defaults` fills nothing.
  defp set_keys(lists) do
    for {node, _path} <- nodes(lists),
        is_map(node),
        Node.step_kind(node) == "configuration",
        not Node.disabled?(node),
        %{} = plugins <- [Map.get(Node.settings(node), "plugins")],
        {plugin, %{} = values} <- plugins,
        {key, value} <- values,
        to_string(key) != "step_defaults",
        not Plugin.empty_setting?(value),
        into: MapSet.new(),
        do: {to_string(plugin), to_string(key)}
  end

  defp nodes(lists) do
    Enum.flat_map(Flow.keys(), &Node.flatten(Flow.get(lists, &1), &1, skip_disabled: true))
  end

  defp without(unfilled, set),
    do: Enum.reject(unfilled, &MapSet.member?(set, {&1.plugin, &1.key}))

  # What the tenant's pipelines that wrap or call this one set.
  defp others(lists, pipeline) do
    case read(pipeline) do
      [] ->
        MapSet.new()

      pipelines ->
        me = Map.merge(pipeline, Map.new(Flow.keys(), &{&1, Flow.get(lists, &1)}))
        wrapping = Enum.map(Nesting.wrappers(me, pipelines), & &1.pipeline)

        (wrapping ++ Callers.callers_in(me, pipelines))
        |> Enum.map(&set_keys(Flow.sections(&1)))
        |> Enum.reduce(MapSet.new(), &MapSet.union/2)
    end
  end

  defp read(%{tenant_id: tenant_id} = pipeline) when not is_nil(tenant_id) do
    own = Map.get(pipeline, :id) && to_string(pipeline.id)

    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        Enum.reject(pipelines, &(to_string(&1.id) == own))

      {:error, error} ->
        Logger.error(
          "Could not read tenant #{tenant_id}'s pipelines to check the settings " <>
            "Configuration steps fill: #{inspect(error)}"
        )

        []
    end
  end

  defp read(_pipeline), do: []

  # "Step <id>: …", so the Text layout marks the step's line
  # (`ExportImport.PipelineText.diagnostics/2`).
  defp message(%{step: step, plugin: plugin, key: key, label: label}) do
    "Step #{step || plugin}: leaves #{label} empty, and no Configuration step in this " <>
      "pipeline, or in one around it or calling it, sets plugins.#{plugin}.#{key}: the step " <>
      "fails not_configured when it runs"
  end
end
