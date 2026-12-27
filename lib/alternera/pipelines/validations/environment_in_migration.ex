defmodule Alternera.Pipelines.Validations.EnvironmentInMigration do
  @moduledoc """
  Keeps an environment while a migration has a site in it
  (`Pipelines.MigrationSite`): its sites move to Live when it is deleted, and
  what the migration says of it would be said of Live.
  """
  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.MigrationSite
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(%{data: environment}, _opts, _context) do
    MigrationSite
    |> Ash.Query.filter(reverse_site.environment_id == ^environment.id)
    |> Ash.Query.load(:unit)
    |> Ash.read(tenant: environment.tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        :ok

      {:ok, used} ->
        names = used |> Enum.map(& &1.unit.name) |> Enum.uniq() |> Enum.join(", ")
        refuse("the environment is in the migration #{names}: take its site out there first")

      {:error, error} ->
        Logger.error("Migrations in environment #{environment.id} not read: #{inspect(error)}")
        refuse("the migrations of the environment could not be read")
    end
  end

  defp refuse(message), do: {:error, InvalidAttribute.exception(field: :id, message: message)}
end
