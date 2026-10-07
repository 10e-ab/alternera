defmodule ReactiveProxy.Pipelines.Changes.RefuseDeleteWhileCalled do
  @moduledoc """
  Refuses to delete a pipeline that another pipeline of the tenant calls
  (a `call` step in any section, at any depth), naming the callers: the
  calls would otherwise fail with `not_found` on every exchange. Disabling
  the pipeline is allowed; deleting it after its callers no longer call it
  too.
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Sections

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      pipeline = changeset.data

      case callers(pipeline) do
        [] ->
          changeset

        names ->
          Logger.warning(
            "Refused to delete pipeline #{inspect(pipeline.name)} (#{pipeline.id}): " <>
              "called by #{Enum.join(names, ", ")}"
          )

          Ash.Changeset.add_error(changeset,
            field: :id,
            message:
              "#{pipeline.name} is called by #{Enum.join(names, ", ")}: remove those calls first, or disable it"
          )
      end
    end)
  end

  @doc "The names of the tenant's other pipelines that call `pipeline`."
  @spec callers(map()) :: [String.t()]
  def callers(%{id: id, tenant_id: tenant_id}) do
    ReactiveProxy.Pipelines.Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id and id != ^id)
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        pipelines
        |> Enum.filter(&calls?(&1, to_string(id)))
        |> Enum.map(& &1.name)
        |> Enum.sort()

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check callers: #{inspect(error)}"
        )

        []
    end
  end

  defp calls?(pipeline, id) do
    Sections.keys()
    |> Enum.flat_map(&Sections.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.any?(&(&1["plugin"] == "call" and get_in(&1, ["settings", "pipeline_id"]) == id))
  end
end
