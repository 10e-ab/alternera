defmodule Alternera.Pipelines.Validations.SiteInMigration do
  @moduledoc """
  Keeps a reverse site that a migration has (`Pipelines.MigrationSite`) in its
  environment, and in being: who answers its requests is said for that
  environment, and would silently change with it.
  """
  use Ash.Resource.Validation

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.MigrationSite
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    if changeset.action_type == :destroy or
         Ash.Changeset.changing_attribute?(changeset, :environment_id),
       do: in_none(changeset.data),
       else: :ok
  end

  defp in_none(site) do
    MigrationSite
    |> Ash.Query.filter(reverse_site_id == ^site.id)
    |> Ash.Query.load(:unit)
    |> Ash.read(tenant: site.tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        :ok

      {:ok, used} ->
        names = Enum.map_join(used, ", ", & &1.unit.name)
        refuse("the site is in the migration #{names}: take it out there first")

      {:error, error} ->
        Logger.error("The migrations of site #{site.id} were not read: #{inspect(error)}")
        refuse("the migrations of the site could not be read")
    end
  end

  defp refuse(message),
    do: {:error, InvalidAttribute.exception(field: :environment_id, message: message)}
end
