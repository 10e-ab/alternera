defmodule AlterneraProxy.Pipelines.UnfilledSettings do
  @moduledoc """
  The save check's warning for a step that leaves a required configurable
  setting empty (`AlterneraProxy.Plugin.configurable_fields/1`) when no
  Configuration step that can run before it sets that setting
  (`plugins.<id>.<key>`, checked at save by the Configuration plugin). Such a
  step fails `not_configured` when it runs (`Pipelines.Runner.Fill`); the
  warning says so at save, when the step is written, instead of at the
  first request.

  A Configuration step counts when it can run before the step in the
  pipeline itself (`Runner.Fill` never fills a step from a later one),
  anywhere in a pipeline of the tenant that can wrap it
  (`Pipelines.Nesting.wrappers/2`), or in one that calls it
  (`Pipelines.Callers`) when it can run before a step that does: the
  callee runs where that step is, so a later step of the caller has not
  set anything yet. Whatever conditions they run under: which steps run
  depends on the request, so the check warns only when nothing could fill
  the setting.

  "Can run before" follows the pipeline's shape (`reached/1`), not its
  order on the page. A step after a container may follow any of its
  lists; a Choice's branches exclude one another, so one never fills a
  step in another; a Try's catch may follow part of its body; On error may
  follow anything in the flow. An Async step's run is an exchange of its
  own (`Pipelines.AsyncRun`) that nothing set before it reaches, and what
  it sets stays there: its inline steps start with nothing set, and an
  Async step that starts this pipeline counts as no call.
  A disabled step is not checked, and a disabled Configuration step does
  not count.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.ConfiguredBy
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
        reached = reached(lists)

        case Enum.reject(empty, &set_before?(reached, &1)) do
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

  # Whether a Configuration step of the pipeline that can run before
  # `item`'s step sets its setting. A step with no id yet may stand
  # anywhere: every one counts.
  defp set_before?({at, all}, %{step: step, plugin: plugin, key: key}),
    do: MapSet.member?(Map.get(at, step, all), {plugin, key})

  # The `{plugin, key}` pairs the enabled Configuration steps among
  # `lists` set (`Pipelines.ConfiguredBy`).
  defp set_keys(lists) do
    for {plugin, key, _step} <- ConfiguredBy.in_lists(lists),
        into: MapSet.new(),
        do: {plugin, key}
  end

  # `{at, all}`: `at` holds, for each enabled step of `lists` by id, the
  # `{plugin, key}` pairs a Configuration step can have set before it runs
  # (see the moduledoc); `all`, what any enabled Configuration step sets.
  defp reached(lists) do
    flow = Flow.keys() -- [:on_error]

    {at, set} =
      Enum.reduce(flow, {%{}, MapSet.new()}, fn key, {at, set} ->
        reach(Flow.get(lists, key), set, at)
      end)

    {at, _set} = reach(Flow.get(lists, :on_error), set, at)
    {at, set_keys(lists)}
  end

  # Walks `nodes` in order with `set` as what can be set before the first;
  # returns `at` with their steps added and what can be set after them.
  defp reach(nodes, set, at) do
    Enum.reduce(nodes, {at, set}, fn node, {at, set} ->
      if is_map(node) and not Node.disabled?(node), do: reach_node(node, set, at), else: {at, set}
    end)
  end

  defp reach_node(node, set, at) do
    case Node.type(node) do
      :step -> reach_step(node, set, Map.put(at, Node.id(node), set))
      :try -> reach_try(node, set, at)
      _container -> reach_lists(node, set, at)
    end
  end

  defp reach_step(node, set, at) do
    kind = Node.step_kind(node)
    set = MapSet.union(set, MapSet.new(ConfiguredBy.sets(node), fn {p, k, _v} -> {p, k} end))

    case Node.children(node) do
      [] ->
        {at, set}

      # An Async's: its own exchange, which nothing set here reaches and
      # nothing it sets comes back from.
      [{_async, steps}] when kind == "async" ->
        {at, _inner} = reach(steps, MapSet.new(), at)
        {at, set}

      # A For each's: in place, as a called pipeline's steps.
      [{_each, steps}] ->
        reach(steps, set, at)
    end
  end

  # A Try's catch may follow any part of its body.
  defp reach_try(node, set, at) do
    [{_try, body} | catches] = Node.children(node)
    {at, after_body} = reach(body, set, at)

    Enum.reduce(catches, {at, after_body}, fn {_segment, steps}, {at, out} ->
      {at, after_catch} = reach(steps, after_body, at)
      {at, MapSet.union(out, after_catch)}
    end)
  end

  # Any one of a container's lists may run (a Choice's branches exclude
  # one another): each starts from `set`, and after it any may have run.
  defp reach_lists(node, set, at) do
    Enum.reduce(Node.children(node), {at, set}, fn {_segment, steps}, {at, out} ->
      {at, after_list} = reach(steps, set, at)
      {at, MapSet.union(out, after_list)}
    end)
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

        targets = Callers.targets(me)
        calling = Callers.callers_in(me, pipelines)

        Enum.map(wrapping, &set_keys(Flow.sections(&1)))
        |> Enum.concat(Enum.map(calling, &set_before_calls(&1, targets)))
        |> Enum.reduce(MapSet.new(), &MapSet.union/2)
    end
  end

  # What a caller's Configuration steps can set before a step of it that
  # calls this pipeline in place (Call, For each, a Script's
  # `pipeline.call`): the callee's steps run there. An Async step's run
  # passes nothing on.
  defp set_before_calls(caller, targets) do
    lists = Flow.sections(caller)
    {at, _all} = reached(lists)

    for step <-
          Node.steps_in(Enum.flat_map(Flow.keys(), &Flow.get(lists, &1)), skip_disabled: true),
        Node.step_kind(step) != "async",
        Callers.calls_step?(step, targets),
        {:ok, set} <- [Map.fetch(at, Node.id(step))],
        reduce: MapSet.new(),
        do: (acc -> MapSet.union(acc, set))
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
      "pipeline, or in one around it or before a call to it, sets plugins.#{plugin}.#{key}: the step " <>
      "fails not_configured when it runs"
  end
end
