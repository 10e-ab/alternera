defmodule ReactiveProxy.Pipelines.Callers do
  @moduledoc """
  The pipelines of a tenant that call a given pipeline. A caller is another
  pipeline with a `call` step naming it by id or name (in any section, at
  any depth), or a Script step whose source calls `pipeline.call` with a
  literal string that is its id or its name: the two `CallTargets.fetch/2`
  resolves. A name a script builds at run time cannot be seen.

  The delete guard (`Changes.RefuseDeleteWhileCalled`), the MCP tool
  `get_pipeline` and the resource's `callers` calculation (a JSON:API
  field) read `callers_of/1`, so a refused delete can be explained before
  it is tried.
  """

  require Logger
  require Ash.Query

  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Sections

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
  def callers_of(%{id: id, tenant_id: tenant_id} = pipeline) do
    targets = [to_string(id) | List.wrap(Map.get(pipeline, :name))]

    Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.Query.select([:id, :name | Sections.keys()])
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok,
         pipelines
         |> Enum.filter(&calls?(&1, targets))
         |> Enum.map(&%{id: to_string(&1.id), name: &1.name})
         |> Enum.sort_by(& &1.name)}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to find the callers of " <>
            "#{id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp calls?(pipeline, targets) do
    Sections.keys()
    |> Enum.flat_map(&Sections.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.any?(&calls_step?(&1, targets))
  end

  # Trimmed, as `Plugins.Call.init/1` trims it before the step runs, and
  # matched by id or name: `CallTargets.fetch/2` resolves either (a save
  # checks for an id, an import does not).
  defp calls_step?(%{"plugin" => "call"} = step, targets) do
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
