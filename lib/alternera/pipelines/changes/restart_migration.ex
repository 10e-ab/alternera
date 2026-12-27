defmodule Alternera.Pipelines.Changes.RestartMigration do
  @moduledoc """
  A migration unit (`Pipelines.MigrationUnit`) that gets another pipeline, or
  gives its own up, starts over, in the unit's transaction: the old platform
  answers at each of its sites again, nothing is compared, and what was found and
  decided of the pipeline before is gone. A pipeline deleted while it answered
  leaves its sites saying so, which the next one must not take over: no one
  switched to it.
  """
  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Repo

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :pipeline_id) do
      changeset
      |> Ash.Changeset.force_change_attribute(:compared_at, nil)
      |> Ash.Changeset.after_action(fn _changeset, unit -> restart(unit) end)
    else
      changeset
    end
  end

  defp restart(unit) do
    opts = [tenant: unit.tenant_id, authorize?: false]

    with {:ok, sites} <-
           MigrationSite |> Ash.Query.filter(unit_id == ^unit.id) |> Ash.read(opts),
         :ok <- each(sites, opts) do
      Repo.delete_all(
        from(f in "migration_findings", where: f.unit_id == type(^unit.id, :binary_id))
      )

      {:ok, unit}
    end
  end

  defp each(sites, opts) do
    Enum.reduce_while(sites, :ok, fn site, :ok ->
      case site |> Ash.Changeset.for_update(:restart, %{}, opts) |> Ash.update() do
        {:ok, _site} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end
end
