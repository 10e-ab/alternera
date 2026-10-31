defmodule AlterneraProxy.Pipelines.Callers do
  @moduledoc """
  The pipelines of a tenant that call a given pipeline. A caller is another
  pipeline with a `call` step naming it by id or name (in its flow or On
  error, at any depth), or a Script step whose source calls `pipeline.call` with a
  literal string that is its id or its name: the two `CallTargets.fetch/2`
  resolves. A name a script builds at run time cannot be seen.

  The delete guard (`Changes.RefuseDeleteWhileCalled`), the MCP tool
  `get_pipeline` and the resource's `callers` calculation (a JSON:API
  field) read `callers_of/1`, so a refused delete can be explained before
  it is tried.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Plugins.ForEach

  # A `pipeline.call` with a literal string argument, in either quote.
  @lua_call_double ~r/pipeline\.call\s*\(\s*"([^"\\\n]*)"/
  @lua_call_single ~r/pipeline\.call\s*\(\s*'([^'\\\n]*)'/

  @type caller :: %{id: String.t(), name: String.t()}

  @doc """
  The tenant's other pipelines that call `pipeline` (a map with `id`,
  `tenant_id` and `name`), as `%{id, name}` sorted by name, or the error
  that kept them from being read (logged).
  """
  @spec callers_of(map()) :: {:ok, [caller()]} | {:error, term()}
  def callers_of(pipeline) do
    targets = targets(pipeline)

    with {:ok, pipelines} <- others(pipeline) do
      {:ok,
       pipelines
       |> Enum.filter(&calls?(&1, targets))
       |> Enum.map(&%{id: to_string(&1.id), name: &1.name})
       |> Enum.sort_by(& &1.name)}
    end
  end

  @doc """
  The pipelines among `pipelines` (already read) that call `pipeline`, as
  `callers_of/1` decides it, in their order.
  """
  @spec callers_in(map(), [map()]) :: [map()]
  def callers_in(pipeline, pipelines) do
    targets = targets(pipeline)
    Enum.filter(pipelines, &calls?(&1, targets))
  end

  @doc """
  The inputs the tenant's other pipelines pass when they call `pipeline`
  (`Pipelines.CallInputs`): `{:ok, %{callers: n, passed: names,
  unknown?: boolean}}`, `unknown?` true when a script calls it (a script
  passes a table the save cannot read), or the read's error (logged). A
  pipeline not saved yet (no id) has no callers.
  """
  @spec passed_inputs(map()) ::
          {:ok, %{callers: non_neg_integer(), passed: MapSet.t(), unknown?: boolean()}}
          | {:error, term()}
  def passed_inputs(%{id: nil}), do: {:ok, %{callers: 0, passed: MapSet.new(), unknown?: false}}

  def passed_inputs(pipeline) do
    targets = targets(pipeline)

    with {:ok, pipelines} <- others(pipeline) do
      steps =
        pipelines
        |> Enum.flat_map(&(Flow.keys() |> Enum.flat_map(fn key -> Flow.get(&1, key) end)))
        |> Node.steps_in()
        |> Enum.filter(&calls_step?(&1, targets))

      passed =
        for %{"plugin" => plugin} = step <- steps,
            plugin in ["call", "for_each"],
            %{"name" => name} <- List.wrap(get_in(step, ["settings", "inputs"])),
            is_binary(name),
            into: MapSet.new(),
            do: String.trim(name)

      {:ok,
       %{
         callers: Enum.count(pipelines, &calls?(&1, targets)),
         passed:
           if(Enum.any?(steps, &(&1["plugin"] == "for_each")),
             do: Enum.into(ForEach.reserved_inputs(), passed),
             else: passed
           ),
         unknown?: Enum.any?(steps, &(&1["plugin"] == "script"))
       }}
    end
  end

  @typedoc """
  A step that calls the pipeline: its id and the input names it passes, nil
  for a Script (`pipeline.call` passes a table the save cannot read).
  """
  @type call_site :: %{step_id: String.t() | nil, passes: [String.t()] | nil}

  @doc """
  The tenant's other pipelines that call `pipeline`, each with the steps
  that do and what each passes (`call_site/0`), sorted by name: what the
  callee's save warns about against its declared parameters (spec 059
  FR-005) and what `get_pipeline` shows. A pipeline not saved yet (no id)
  has none.
  """
  @spec call_sites(map()) ::
          {:ok, [%{id: String.t(), name: String.t(), calls: [call_site()]}]} | {:error, term()}
  def call_sites(%{id: nil}), do: {:ok, []}

  def call_sites(pipeline) do
    targets = targets(pipeline)

    with {:ok, pipelines} <- others(pipeline) do
      {:ok,
       pipelines
       |> Enum.map(fn other ->
         calls =
           Flow.keys()
           |> Enum.flat_map(&Flow.get(other, &1))
           |> Node.steps_in()
           |> Enum.filter(&calls_step?(&1, targets))
           |> Enum.map(&call_site/1)

         %{id: to_string(other.id), name: other.name, calls: calls}
       end)
       |> Enum.reject(&(&1.calls == []))
       |> Enum.sort_by(& &1.name)}
    end
  end

  defp call_site(%{"plugin" => "for_each"} = step) do
    %{step_id: step["id"], passes: passes(step) ++ ForEach.reserved_inputs()}
  end

  defp call_site(%{"plugin" => "call"} = step) do
    %{step_id: step["id"], passes: passes(step)}
  end

  defp call_site(step), do: %{step_id: step["id"], passes: nil}

  defp passes(step) do
    for %{"name" => name} <- List.wrap(get_in(step, ["settings", "inputs"])),
        is_binary(name),
        do: String.trim(name)
  end

  @doc """
  The ids and names the steps of `pipeline` call (its sections and On
  error, at any depth): each Call step's `pipeline_id`, trimmed, and each
  literal string a Script step's `pipeline.call` names, the two
  `callers_of/1` matches against. Read on a stored pipeline or on the
  editor's preview map (`PipelinesLive.Editor.Save.preview_pipeline/2`).
  """
  @spec call_targets(map()) :: [String.t()]
  def call_targets(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.flat_map(&step_targets/1)
    |> Enum.uniq()
  end

  defp step_targets(%{"plugin" => plugin} = step) when plugin in ["call", "for_each"] do
    case get_in(step, ["settings", "pipeline_id"]) do
      stored when is_binary(stored) -> [String.trim(stored)]
      _other -> []
    end
  end

  defp step_targets(%{"plugin" => "script", "settings" => %{"source" => source}})
       when is_binary(source),
       do: lua_call_targets(source)

  defp step_targets(_step), do: []

  defp targets(%{id: id} = pipeline), do: [to_string(id) | List.wrap(Map.get(pipeline, :name))]

  defp others(%{id: id, tenant_id: tenant_id}) do
    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.Query.select([:id, :name | Flow.keys()])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to find the callers of " <>
            "#{id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp calls?(pipeline, targets) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.any?(&calls_step?(&1, targets))
  end

  # Trimmed, as `Plugins.Call.init/1` trims it before the step runs, and
  # matched by id or name: `CallTargets.fetch/2` resolves either (a save
  # checks for an id, an import does not).
  defp calls_step?(%{"plugin" => plugin} = step, targets) when plugin in ["call", "for_each"] do
    case get_in(step, ["settings", "pipeline_id"]) do
      stored when is_binary(stored) -> String.trim(stored) in targets
      _other -> false
    end
  end

  defp calls_step?(%{"plugin" => "script", "settings" => %{"source" => source}}, targets)
       when is_binary(source),
       do: Enum.any?(lua_call_targets(source), &(&1 in targets))

  defp calls_step?(_step, _targets), do: false

  defp lua_call_targets(source) do
    List.flatten(
      Regex.scan(@lua_call_double, source, capture: :all_but_first) ++
        Regex.scan(@lua_call_single, source, capture: :all_but_first)
    )
  end
end
