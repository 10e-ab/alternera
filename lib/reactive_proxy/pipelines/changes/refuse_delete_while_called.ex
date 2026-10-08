defmodule ReactiveProxy.Pipelines.Changes.RefuseDeleteWhileCalled do
  @moduledoc """
  Refuses to delete a pipeline that another pipeline of the tenant calls,
  naming the callers: the calls would otherwise fail with `not_found` on
  every exchange. A caller is a pipeline with a `call` step naming it by
  id or name (in any section, at any depth), or a Script step whose source calls
  `pipeline.call` with a literal string that is its id or its name, the
  two `CallTargets.fetch/2` resolves. A name a script builds at run time
  cannot be seen here. Disabling the pipeline is allowed; deleting it after
  its callers no longer call it too.

  When the tenant's pipelines cannot be read the callers are unknown, and
  the delete is refused rather than let through.
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Sections

  # A `pipeline.call` with a literal string argument, in either quote.
  @lua_call_double ~r/pipeline\.call\s*\(\s*"([^"\\\n]*)"/
  @lua_call_single ~r/pipeline\.call\s*\(\s*'([^'\\\n]*)'/

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      pipeline = changeset.data

      # A bulk destroy can hand over a record without its tenant_id; the
      # changeset always has the tenant.
      tenant_id = changeset.tenant || Map.get(pipeline, :tenant_id)

      case callers(%{pipeline | tenant_id: tenant_id}) do
        {:ok, []} ->
          changeset

        {:ok, names} ->
          Logger.warning(
            "Refused to delete pipeline #{inspect(pipeline.name)} (#{pipeline.id}): " <>
              "called by #{Enum.join(names, ", ")}"
          )

          Ash.Changeset.add_error(changeset,
            field: :id,
            message:
              "#{pipeline.name} is called by #{Enum.join(names, ", ")}: remove those calls first, or disable it"
          )

        {:error, _error} ->
          Ash.Changeset.add_error(changeset,
            field: :id,
            message:
              "#{pipeline.name} was not deleted: the pipelines that may call it could not be checked"
          )
      end
    end)
  end

  @doc """
  The names of the tenant's other pipelines that call `pipeline`, sorted,
  or the error that kept them from being read.
  """
  @spec callers(map()) :: {:ok, [String.t()]} | {:error, term()}
  def callers(%{id: id, tenant_id: tenant_id} = pipeline) do
    targets = [to_string(id) | List.wrap(Map.get(pipeline, :name))]

    ReactiveProxy.Pipelines.Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        {:ok,
         pipelines
         |> Enum.filter(&calls?(&1, targets))
         |> Enum.map(& &1.name)
         |> Enum.sort()}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check callers of " <>
            "#{id}; refusing the delete: #{inspect(error)}"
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
