defmodule Alternera.Pipelines.Changes.ManageMigrationSites do
  @moduledoc """
  Gives a migration unit the reverse sites `site_ids` names, one for each
  environment, in the unit's transaction (`Pipelines.MigrationSite`). One that
  stays keeps who answers there. One is taken away only where that changes
  nothing for clients: not where the pipeline answers, nor where it is held and
  enabled in a named environment, which would run it from the next request.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.ReverseSite
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_argument(changeset, :site_ids) do
      {:ok, ids} when is_list(ids) ->
        Ash.Changeset.after_action(changeset, fn _changeset, unit ->
          with :ok <- manage(unit, ids |> Enum.map(&to_string/1) |> Enum.uniq()), do: {:ok, unit}
        end)

      _kept ->
        changeset
    end
  end

  defp manage(unit, ids) do
    opts = [tenant: unit.tenant_id, authorize?: false]

    with :ok <- some(ids),
         {:ok, wanted} <-
           ReverseSite
           |> Ash.Query.filter(id in ^ids and tenant_id == ^unit.tenant_id)
           |> Ash.read(opts),
         :ok <- all(wanted, ids),
         {:ok, environments} <- environments(unit),
         :ok <- one_each(wanted, environments),
         {:ok, now} <-
           MigrationSite
           |> Ash.Query.filter(unit_id == ^unit.id)
           |> Ash.Query.load(:reverse_site)
           |> Ash.read(opts),
         {:ok, pipeline} <- pipeline(unit, opts),
         gone = Enum.reject(now, &(to_string(&1.reverse_site_id) in ids)),
         :ok <- each(gone, &may_go(&1, pipeline, environments)),
         :ok <- each(gone, &Ash.destroy(&1, [action: :remove] ++ opts)) do
      known = Enum.map(now, &to_string(&1.reverse_site_id))

      each(ids -- known, fn id ->
        MigrationSite
        |> Ash.Changeset.for_create(:add, %{unit_id: unit.id, reverse_site_id: id}, opts)
        |> Ash.create()
      end)
    end
  end

  defp environments(unit) do
    with :error <- MigrationSite.environments(to_string(unit.tenant_id)),
         do: refuse("the environments could not be read")
  end

  defp some([]), do: refuse("choose the site its requests come in through")
  defp some(_ids), do: :ok

  defp all(wanted, ids),
    do: if(length(wanted) == length(ids), do: :ok, else: refuse("the site does not exist"))

  defp one_each(wanted, environments) do
    wanted
    |> Enum.group_by(&MigrationSite.environment(&1, environments))
    |> Enum.find(fn {_environment, sites} -> length(sites) > 1 end)
    |> case do
      nil ->
        :ok

      {environment, sites} ->
        refuse(
          "#{Enum.map_join(sites, " and ", & &1.name)} are both in " <>
            "#{(environment && environment.name) || "Live (default)"}: choose one site for each environment"
        )
    end
  end

  defp pipeline(%{pipeline_id: nil}, _opts), do: {:ok, nil}
  defp pipeline(%{pipeline_id: id}, opts), do: Ash.get(Pipeline, id, opts)

  # With its pipeline deleted, the site only says so still.
  defp may_go(_site, nil, _environments), do: :ok

  defp may_go(%{answers: :new} = site, _pipeline, _environments),
    do: refuse("the new pipeline answers at #{site.reverse_site.name}: switch back there first")

  defp may_go(site, %{enabled: true} = pipeline, environments) do
    case MigrationSite.environment(site.reverse_site, environments) do
      nil ->
        :ok

      environment ->
        refuse(
          "switch the pipeline #{pipeline.name} off first: without the migration it could " <>
            "answer in #{environment.name} at once"
        )
    end
  end

  defp may_go(_site, _pipeline, _environments), do: :ok

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:ok, _record} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp refuse(message),
    do: {:error, InvalidAttribute.exception(field: :site_ids, message: message)}
end
