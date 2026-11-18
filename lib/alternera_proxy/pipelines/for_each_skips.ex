defmodule AlterneraProxy.Pipelines.ForEachSkips do
  @moduledoc """
  The save warning for the steps a For each will not run. A loop runs its
  callee in one phase (`Pipelines.Runner`'s `for_each_item/5`): a callee
  step runs when that phase is one of its `needs`, or when it is phase-free
  (any-phase or neutral). Every other step is passed over without a word
  at run time, so `Changes.ValidateSections` says so on the write. A
  choice or cache container that waits for the body is decided in the
  loop's phase (`Runner`'s `visit_choice/2` and `visit_cache/2`; an inline
  loop's never waits, `Runner.Prepare`), so the steps in it follow the
  same rule. A step that runs in both phases of its side (`checks_head`)
  runs its head part alone in a loop of the head phase, which warns too.
  A cache keyed on the body, in a loop of a head phase, never
  caches: there is no body, so every element bypasses it. That warns too.

  Both sides are read from `Runner.prepare/2`, the form the run walks: the
  loop's phase is the prepared step's `needs`, which already holds where a
  neutral or following step was placed, and the callee's steps are its
  `call` nodes for the loop's side. A disabled step and one whose plugin
  refuses its settings are left out: neither is skipped by the phase.
  An inline loop's own steps are read the same way.

  A loop over the request body can also not run at all: a Respond ahead
  of it on its side answers in the head phase unless it reads the body,
  so the exchange ends before the body phase and the loop is recorded
  `skipped`. That warns too. A Respond after it, in a later section too,
  waits for it (`Prepare.prepare_sections/2`).

  A For each in On error is not read: a handler runs where the error
  happened. Only a write of the calling pipeline is checked, so a callee
  that changes later warns nobody until the caller is saved again.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Plugin

  @quiet %{quiet_prepare: true}
  @phase_names %{
    request: "request head",
    request_body: "request body",
    response: "response head",
    response_body: "response body"
  }

  @doc """
  One warning for each For each of `lists` (a pipeline's sections, string
  keyed) with callee steps it skips. `pipeline` gives the tenant the
  callees are read from and the pipeline's own id and name, since a loop
  may run its own pipeline, whose sections as they will stand are `lists`.
  """
  @spec warnings(map(), %{tenant_id: term(), id: term(), name: term()}) :: [String.t()]
  def warnings(lists, pipeline) do
    # With the tenant, a step that names an API definition reads it, as
    # the run does, rather than being left out as refused.
    opts = Map.put(@quiet, :tenant_id, pipeline.tenant_id)

    case loops(lists, opts) do
      [] ->
        []

      loops ->
        callees = callees(loops, lists, pipeline)
        Enum.flat_map(loops, &warning(&1, callees, opts)) ++ unreached(loops, lists, opts)
    end
  end

  defp unreached(loops, lists, opts) do
    case for(%{phase: :request_body} = loop <- loops, do: loop) do
      [] ->
        []

      body_loops ->
        %{flow: flow} = Runner.prepare(lists, opts)

        case Enum.find(steps(flow.request), &answers_in_head?/1) do
          nil -> []
          respond -> Enum.map(body_loops, &unreached_warning(&1, respond))
        end
    end
  end

  defp answers_in_head?(step),
    do: step.plugin == "respond" and runnable?(step) and :request in step.needs

  defp unreached_warning(%{step: step}, respond) do
    section = step.path |> String.split("/") |> hd()

    "#{section} step #{step.id}: a For each over the request body runs in the request body " <>
      "phase, and Respond step #{respond.id || respond.plugin} can answer in the request head " <>
      "phase before it, so the loop does not run"
  end

  defp loops(lists, opts) do
    %{flow: flow} = Runner.prepare(lists, opts)

    for side <- [:request, :response],
        %{plugin: "for_each", needs: [phase | _]} = step <- steps(Map.fetch!(flow, side)),
        runnable?(step),
        do: %{step: step, side: side, phase: phase}
  end

  defp warning(%{step: step, side: side, phase: phase}, callees, opts) do
    case callee(step, callees) do
      %{} = callee ->
        section = step.path |> String.split("/") |> hd()
        call = callee_call(callee, opts)

        skip_warning(section, step, callee, call, side, phase) ++
          head_part_warning(section, step, callee, call, side, phase) ++
          cache_warning(section, step, callee, call, side, phase)

      _none ->
        []
    end
  end

  defp skip_warning(section, step, callee, call, side, phase) do
    case skipped(call, side, phase) do
      [] ->
        []

      skipped ->
        [
          "#{section} step #{step.id}: a For each runs #{callee.name} in the " <>
            "#{@phase_names[phase]} phase alone, so its steps #{Enum.join(skipped, ", ")} do not run"
        ]
    end
  end

  # A step that runs in its side's head phase and again in the body phase
  # (a plugin's `checks_head`, `needs` of both): a loop of the head phase
  # runs its head part alone, and the body part never runs.
  defp head_part_warning(section, step, callee, call, side, phase)
       when phase in [:request, :response] do
    case head_parts(call, side, phase) do
      [] ->
        []

      parts ->
        [
          "#{section} step #{step.id}: a For each runs #{callee.name} in the " <>
            "#{@phase_names[phase]} phase, which has no body, so its steps " <>
            "#{Enum.join(parts, ", ")} run on the head alone and leave the body unchecked"
        ]
    end
  end

  defp head_part_warning(_section, _step, _callee, _call, _side, _phase), do: []

  defp head_parts(call, side, phase) do
    for step <- steps(Map.fetch!(call, side)),
        runnable?(step),
        match?([^phase, _body], step.needs),
        checks_head?(step) do
      step.id || step.plugin
    end
    |> Enum.uniq()
  end

  # A plugin's trait; a construct (Call, Choice) has none.
  defp checks_head?(%{module: module}) when is_atom(module) and not is_nil(module),
    do:
      function_exported?(module, :__call__, 0) and
        Plugin.CallAdapter.flag(module, :checks_head?, nil, nil)

  defp checks_head?(_step), do: false

  # A cache keyed on the body, in a loop of a head phase: the iteration has
  # no body, so the key never resolves and every element bypasses it
  # (`Runner`'s `visit_cache/2`, `key_unresolved`). Its steps still run.
  defp cache_warning(section, step, callee, call, side, phase)
       when phase in [:request, :response] do
    case body_caches(Map.fetch!(call, side)) do
      [] ->
        []

      caches ->
        [
          "#{section} step #{step.id}: a For each runs #{callee.name} in the " <>
            "#{@phase_names[phase]} phase, which has no body, so its caches " <>
            "#{Enum.join(caches, ", ")} key on the body and never cache"
        ]
    end
  end

  defp cache_warning(_section, _step, _callee, _call, _side, _phase), do: []

  # An inline loop's steps are prepared with it, in its own side.
  defp callee(%{opts: %{callee: %{flow: flow}}}, _callees),
    do: %{name: "its inline steps", flow: flow}

  defp callee(step, callees), do: Map.get(callees, step.opts.pipeline_id)

  defp callee_call(callee, opts) do
    %{call: call} = Map.get(callee, :flow) || Runner.prepare(callee.lists, opts).flow
    call
  end

  defp skipped(call, side, phase) do
    for step <- steps(Map.fetch!(call, side)), runnable?(step), not runs_in?(step, phase) do
      step.id || step.plugin
    end
    |> Enum.uniq()
  end

  # As the runner's `phase_context/2` decides for an iteration's frame.
  defp runs_in?(step, phase),
    do: phase in step.needs or step[:any_phase?] == true or step[:neutral?] == true

  defp runnable?(step), do: step[:disabled] != true and is_nil(step[:error])

  # The prepared steps of `nodes` at any depth.
  defp steps(nodes), do: Enum.flat_map(nodes, &node_steps/1)

  defp node_steps(%{disabled: true, type: _container}), do: []

  defp node_steps(%{type: :choice} = node),
    do: Enum.flat_map(node.branches, &steps(&1.steps)) ++ steps(node.otherwise)

  defp node_steps(%{type: :try} = node),
    do: steps(node.steps) ++ Enum.flat_map(node.catches, &steps(&1.steps))

  defp node_steps(%{type: type} = node) when type in [:cache, :throttle, :circuit_breaker],
    do: steps(node.steps)

  defp node_steps(%{} = step), do: [step]

  # The enabled cache containers of `nodes`, at any depth, whose key reads
  # the body: their ids, or paths when they have none.
  defp body_caches(nodes) do
    nodes
    |> Enum.flat_map(&containers/1)
    |> Enum.filter(&(&1.type == :cache and CacheKey.reads_body?(Map.get(&1, :key))))
    |> Enum.map(&(&1.id || &1.path))
    |> Enum.uniq()
  end

  defp containers(%{disabled: true, type: _container}), do: []

  defp containers(%{type: :choice} = node),
    do: [node | Enum.flat_map(node.branches ++ [%{steps: node.otherwise}], &children/1)]

  defp containers(%{type: :try} = node),
    do: [node | children(node) ++ Enum.flat_map(node.catches, &children/1)]

  defp containers(%{type: type} = node) when type in [:cache, :throttle, :circuit_breaker],
    do: [node | children(node)]

  defp containers(_step), do: []

  defp children(%{steps: steps}), do: Enum.flat_map(steps, &containers/1)

  defp callees(loops, lists, pipeline) do
    own = to_string(pipeline.id)

    ids =
      loops
      |> Enum.map(& &1.step.opts.pipeline_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.reject(&(&1 == own))
      |> Enum.filter(&match?({:ok, _uuid}, Ecto.UUID.cast(&1)))

    pipeline.tenant_id
    |> read(ids)
    |> Map.put(own, %{name: pipeline.name, lists: lists})
  end

  defp read(_tenant_id, []), do: %{}

  defp read(tenant_id, ids) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^ids)
    |> Ash.Query.select([:id, :name | Flow.keys()])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, fn pipeline ->
          {to_string(pipeline.id), %{name: pipeline.name, lists: Flow.sections(pipeline)}}
        end)

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines tenant #{tenant_id}'s For each steps call: " <>
            inspect(error)
        )

        %{}
    end
  end
end
