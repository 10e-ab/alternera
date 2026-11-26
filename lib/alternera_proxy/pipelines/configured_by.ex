defmodule AlterneraProxy.Pipelines.ConfiguredBy do
  @moduledoc """
  Where a tenant's Configuration steps set other plugins' settings
  (`plugins.<id>.<key>`, "Settings by match" in the plugin contract), for
  a step editor to show under a step of that plugin: which Configuration
  step fills a setting depends on the request, so the editor lists every
  one that may, with its pipeline's host.

  A Configuration step counts when it and every container around it are
  enabled, in a pipeline that is enabled; `step_defaults` sets nothing a
  step runs with, and an empty value fills nothing (`Pipelines.Runner.Fill`
  skips both), so neither counts. `Pipelines.UnfilledSettings` reads the
  same pairs for its save warning.

  Matched pipelines run their request heads outer to inner, in cascade
  order (`Pipelines.Nesting.order/1`): a pipeline after another in that
  order runs its Configuration steps only once the other's request head is
  done. So for a step that runs on the request head (`cut/2`: one in
  Before with no step on the request body at or before it) `for_plugin/4`
  leaves out the pipelines after this one, except a private pipeline and
  one this pipeline calls, directly or through the pipelines it calls: a
  call runs where its step is, and the values its Configuration steps set
  reach the caller's later steps. The
  settings stay in the exchange, so every other step keeps them all.

  A Configuration step of the pipeline itself that is certain to run before
  the step (`certain?`) overrides what ran before it: the pipelines before
  this one in the cascade and this pipeline's own earlier steps. So for a
  key such a step sets, `for_plugin/4` leaves those out, keeping a private
  pipeline and one this pipeline calls, which may run after it.

  A Configuration step's own setting may decide a plugin's setting too
  (`@fed`): `pipeline_calls_send_traceparent` is what a Request step's
  Send traceparent left alone follows (`OutboundCall.send_traceparent?/2`),
  so it is listed as that step's `trace_context`, `"send"` or `"off"`,
  marked `override?`. It is weaker than `plugins.request.trace_context`,
  which fills the step itself (`Runner.Fill`): an override never hides a
  setting, while a setting hides an override as it hides a setting.
  """

  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Plugin

  @typedoc """
  A Configuration step that sets a key, as a step editor lists it: `value`
  the value it sets, `certain?` whether it sets it for every request the
  step being edited runs on (a step of the same pipeline at the top of
  Before, Implementation or After, outside any container, before a step
  that is not in On error; false for every other pipeline's, which
  depends on the request).
  """
  @type entry :: %{
          pipeline_id: String.t() | nil,
          pipeline: String.t() | nil,
          host_pattern: String.t() | nil,
          conditions: [map()],
          step: String.t() | nil,
          value: term(),
          certain?: boolean(),
          order: order() | nil,
          private: boolean(),
          called_by: MapSet.t(String.t()),
          override?: boolean()
        }

  # A Configuration step's own setting that decides a plugin's setting the
  # step leaves alone: the plugin, its key and each value's equivalent.
  @fed %{
    "pipeline_calls_send_traceparent" =>
      {"request", "trace_context", %{true => "send", false => "off"}}
  }

  @typedoc "A pipeline's place in the cascade (`Pipelines.Nesting.order/1`)."
  @type order :: {integer(), String.t()}

  @typedoc """
  The edited step's pipeline as `for_plugin/4` places the other pipelines
  against it (`cut/2`): its `order`, the ids and names it calls
  (`Pipelines.Callers.call_targets/1`), and `head?`, whether the step runs
  on the request head, where the pipelines after this one are cut. Nil:
  unknown, nothing is cut or overridden.
  """
  @type cut :: %{order: order(), calls: MapSet.t(String.t()), head?: boolean()} | nil

  @typedoc """
  Every enabled step of a pipeline in walk order, its id with the
  `{plugin_id, key, value, override?}` it sets (none but for a
  Configuration step; `override?` for what one of its own settings decides),
  the section it is in (`Flow.keys/0`) and whether it runs on every
  request the pipeline runs on (`top?`: at the top of Before,
  Implementation or After, outside any container).
  """
  @type walk :: [
          {String.t() | nil, [{String.t(), String.t(), term(), boolean()}], atom(), boolean()}
        ]

  @typedoc """
  A Configuration step of the pipeline being edited that sets a key before
  a step (`before/2`): `{plugin_id, key, step_id, %{value, certain?,
  override?}}`.
  """
  @type here ::
          {String.t(), String.t(), String.t() | nil,
           %{value: term(), certain?: boolean(), override?: boolean()}}

  @doc """
  The `{plugin_id, key, step_id}` each enabled Configuration step of
  `lists` (a pipeline's sections, stored or as written) sets, in walk
  order; not what one of its own settings decides (`override?`).
  """
  @spec in_lists(map()) :: [{String.t(), String.t(), String.t() | nil}]
  def in_lists(lists) when is_map(lists) do
    for {step, sets, _section, _top?} <- walk(lists),
        {plugin, key, _value, false} <- sets,
        do: {plugin, key, step}
  end

  @doc """
  Every enabled step of `lists` in walk order, with what it sets
  (`t:walk/0`): what `before/2` reads to find the Configuration steps that
  run before a given step.
  """
  @spec walk(map()) :: walk()
  def walk(lists) when is_map(lists) do
    for key <- Flow.keys(),
        {node, path} <- Node.flatten(Flow.get(lists, key), key, skip_disabled: true),
        is_map(node),
        Node.type(node) == :step,
        not Node.disabled?(node) do
      {Node.id(node), marked_sets(node), key, top?(key, path)}
    end
  end

  # A step at the top of Before, Implementation or After runs on every
  # request the pipeline runs on, unless an earlier step answers or fails;
  # one in a container or in On error may not.
  defp top?(section, path) when section in [:before, :implementation, :after],
    do: length(String.split(path, "/")) == 2

  defp top?(_section, _path), do: false

  @doc """
  The Configuration steps of `walk` before the step `step_id` and what
  they set (`t:here/0`): a later one never fills it (`Runner.Fill`). All
  of them when `step_id` is not in `walk` (a step not yet given an id),
  none then certain: it may run before any of them. Nor is any certain
  for a step in On error, which runs after a failure that may come before
  them.
  """
  @spec before(walk(), String.t() | nil) :: [here()]
  def before(walk, step_id) do
    {earlier, sure?} =
      case step_id && Enum.find(walk, &(elem(&1, 0) == step_id)) do
        {_id, _sets, section, _top?} ->
          {Enum.take_while(walk, &(elem(&1, 0) != step_id)), section != :on_error}

        _unknown ->
          {walk, false}
      end

    for {step, sets, _section, top?} <- earlier, {plugin, key, value, override?} <- sets do
      {plugin, key, step, %{value: value, certain?: sure? and top?, override?: override?}}
    end
  end

  @doc """
  What `node` sets when it is a Configuration step: `{plugin_id, key,
  value}` for each non-empty value of its `plugins`; none for any other
  node.
  """
  @spec sets(map()) :: [{String.t(), String.t(), term()}]
  def sets(node) do
    with "configuration" <- Node.step_kind(node),
         %{} = plugins <- Map.get(Node.settings(node), "plugins") do
      for {plugin, %{} = values} <- plugins,
          {setting, value} <- values,
          to_string(setting) != "step_defaults",
          not Plugin.empty_setting?(value),
          do: {to_string(plugin), to_string(setting), value}
    else
      _other -> []
    end
  end

  # What `node` sets (`sets/1`), each marked `override?: false`, after what
  # its own settings decide (`@fed`), marked true: in walk order a
  # setting of the same step comes later, as it wins.
  defp marked_sets(node) do
    fed =
      with "configuration" <- Node.step_kind(node),
           %{} = settings <- Node.settings(node) do
        for {own, {plugin, key, values}} <- @fed,
            {:ok, value} <- [Map.fetch(values, Map.get(settings, own))],
            do: {plugin, key, value, true}
      else
        _other -> []
      end

    fed ++ Enum.map(sets(node), fn {plugin, key, value} -> {plugin, key, value, false} end)
  end

  @doc """
  What `pipelines` (stored, each with `id`, `name`, `host_pattern`,
  `enabled`, `conditions` and its sections) set, by plugin and key:
  `%{plugin_id => %{key => [entry]}}`, in the order of `pipelines`. A
  disabled pipeline sets nothing. Each entry's `called_by` holds the ids
  and names of the pipelines in `pipelines` that call its pipeline,
  directly or through others, so that `for_plugin/4` keeps it for a
  pipeline that calls any of them.
  """
  @spec by_plugin([map()]) :: %{String.t() => %{String.t() => [entry()]}}
  def by_plugin(pipelines) do
    called_by = called_by(pipelines)

    pipelines
    |> Enum.filter(&(Map.get(&1, :enabled) != false))
    |> Enum.flat_map(fn pipeline ->
      for {step, sets, _section, _top?} <- walk(Flow.sections(pipeline)),
          {plugin, key, value, override?} <- sets do
        {plugin, key, %{entry(pipeline, step, value, called_by) | override?: override?}}
      end
    end)
    |> Enum.reduce(%{}, fn {plugin, key, entry}, acc ->
      update_in(acc, [Access.key(plugin, %{}), Access.key(key, [])], &(&1 ++ [entry]))
    end)
  end

  @doc """
  The `t:cut/0` for a step of `pipeline` (stored or a draft's map, with
  `priority`, `name` and its sections): when `head?`, the step runs on the
  request head, before the pipelines after this one have run.
  """
  @spec cut(boolean(), map()) :: cut()
  def cut(head?, pipeline) do
    %{
      order: Nesting.order(pipeline),
      calls: MapSet.new(Callers.call_targets(pipeline)),
      head?: head? == true
    }
  end

  @doc """
  The keys of `plugin` a step editor lists, each with its entries, sorted
  by key: those `by_plugin/1` found in the other pipelines, after those
  the pipeline being edited sets before the step (`here`, its `before/2`,
  each entry with `pipeline_id` nil). With a `t:cut/0` for a step on the
  request head, the other pipelines after it in the cascade are left out,
  but for a private one and one the pipeline calls. For a key an own step
  certain to run sets, what it overrides is left out: the own steps before
  it and, with a `t:cut/0`, the pipelines before this one in the
  cascade, but for a private one and one the pipeline calls.
  """
  @spec for_plugin(
          map(),
          String.t() | nil,
          [here()],
          cut()
        ) :: [{String.t(), [entry()]}]
  def for_plugin(elsewhere, plugin, here \\ [], cut \\ nil)

  def for_plugin(elsewhere, plugin, here, cut) when is_binary(plugin) do
    own =
      for {^plugin, key, step, set} <- here, reduce: %{} do
        acc -> Map.update(acc, key, [own_entry(step, set)], &(&1 ++ [own_entry(step, set)]))
      end

    own = Map.new(own, fn {key, entries} -> {key, from_last_certain(entries)} end)

    elsewhere
    |> Map.get(plugin, %{})
    |> Enum.flat_map(fn {key, entries} ->
      certain = Enum.filter(Map.get(own, key, []), & &1.certain?)

      case Enum.filter(entries, &(ran_by?(&1, cut) and not overridden?(&1, certain, cut))) do
        [] -> []
        kept -> [{key, kept}]
      end
    end)
    |> Map.new()
    |> Map.merge(own, fn _key, others, mine -> mine ++ others end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  def for_plugin(_elsewhere, _plugin, _here, _cut), do: []

  # An own step's entries without those a later one certain to run
  # replaces for each request the step runs on (`beats?/2`).
  defp from_last_certain(entries) do
    indexed = Enum.with_index(entries)

    for {entry, index} <- indexed,
        not Enum.any?(indexed, fn {later, at} ->
          at > index and later.certain? and beats?(later, entry)
        end),
        do: entry
  end

  # Whether an own step certain to run replaces an entry of a pipeline
  # whose Configuration steps run before this one's.
  defp overridden?(entry, certain, cut),
    do: before?(entry, cut) and Enum.any?(certain, &beats?(&1, entry))

  # Whether `later` replaces `earlier`: a setting replaces either, an
  # override (`@fed`) only another override.
  defp beats?(%{override?: true}, %{override?: false}), do: false
  defp beats?(_later, _earlier), do: true

  # Whether an entry's pipeline may have run by then: any without a cut or
  # for a step past the request head; a private one or one the pipeline
  # calls, directly or through a pipeline it calls, which runs where it is
  # called; else one before the cut in the cascade.
  defp ran_by?(_entry, nil), do: true
  defp ran_by?(_entry, %{head?: false}), do: true
  defp ran_by?(%{order: nil}, _cut), do: true
  defp ran_by?(%{private: true}, _cut), do: true

  defp ran_by?(entry, %{order: order} = cut), do: entry.order < order or called?(entry, cut)

  # Whether an entry's pipeline runs its Configuration steps before this
  # pipeline's: one before it in the cascade that it does not call and is
  # not private (either runs where it is called, maybe after this one's).
  defp before?(_entry, nil), do: false
  defp before?(%{order: nil}, _cut), do: false
  defp before?(%{private: true}, _cut), do: false
  defp before?(entry, %{order: order} = cut), do: entry.order < order and not called?(entry, cut)

  defp called?(entry, %{calls: calls}) do
    MapSet.member?(calls, to_string(entry.pipeline_id)) or
      MapSet.member?(calls, to_string(entry.pipeline)) or
      not MapSet.disjoint?(calls, entry.called_by)
  end

  # By pipeline id, the ids and names (`Callers.targets/1`) of the pipelines
  # that call it, directly or through others.
  defp called_by(pipelines) do
    pipelines = Enum.filter(pipelines, &(Map.get(&1, :id) != nil))

    ids_by_target =
      Enum.reduce(pipelines, %{}, fn pipeline, acc ->
        id = to_string(pipeline.id)

        Enum.reduce(Callers.targets(pipeline), acc, fn target, acc ->
          Map.update(acc, target, [id], &[id | &1])
        end)
      end)

    direct =
      Enum.reduce(pipelines, %{}, fn caller, acc ->
        caller_id = to_string(caller.id)

        caller
        |> Callers.call_targets()
        |> Enum.flat_map(&Map.get(ids_by_target, &1, []))
        |> Enum.reduce(acc, &Map.update(&2, &1, [caller_id], fn ids -> [caller_id | ids] end))
      end)

    targets = Map.new(pipelines, &{to_string(&1.id), Callers.targets(&1)})

    Map.new(pipelines, fn pipeline ->
      id = to_string(pipeline.id)

      callers =
        id
        |> callers_reaching(direct, MapSet.new())
        |> Enum.flat_map(&Map.get(targets, &1, []))

      {id, MapSet.new(callers)}
    end)
  end

  defp callers_reaching(id, direct, seen) do
    direct
    |> Map.get(id, [])
    |> Enum.reduce(seen, fn caller, seen ->
      if MapSet.member?(seen, caller),
        do: seen,
        else: callers_reaching(caller, direct, MapSet.put(seen, caller))
    end)
  end

  defp entry(pipeline, step, value, called_by) do
    %{
      pipeline_id: pipeline |> Map.get(:id) |> then(&(&1 && to_string(&1))),
      pipeline: Map.get(pipeline, :name),
      host_pattern: Map.get(pipeline, :host_pattern),
      conditions: pipeline |> Map.get(:conditions) |> List.wrap() |> Enum.filter(&is_map/1),
      step: step,
      value: value,
      certain?: false,
      order: Nesting.order(pipeline),
      private: Map.get(pipeline, :private) == true,
      called_by: Map.get(called_by, pipeline |> Map.get(:id) |> to_string(), MapSet.new()),
      override?: false
    }
  end

  defp own_entry(step, %{value: value, certain?: certain?} = set),
    do: %{
      pipeline_id: nil,
      pipeline: nil,
      host_pattern: nil,
      conditions: [],
      step: step,
      value: value,
      certain?: certain?,
      order: nil,
      private: false,
      called_by: MapSet.new(),
      override?: Map.get(set, :override?) == true
    }
end
