defmodule AlterneraProxy.Pipelines.Changes.SelectVersionedAttributes do
  @moduledoc """
  Makes an update or destroy of a pipeline return every attribute its
  version holds, whatever the record it was given was read with.

  `Pipeline` tracks its versions as snapshots: paper_trail dumps every
  attribute of the action's result but the ignored ones into the
  version's `changes`. A caller that read the pipeline with a narrower
  `select` (the pipelines list reads `@pipeline_list_fields` and hands
  those records to its bulk Enable, Disable and Delete) gets a result
  without the attributes it did not read, and the version could not be
  written. The ones the record lacks are read in a `before_action`, inside
  the action's transaction, and put on the record the action starts from,
  so its result has them; a record that has them all costs no read. A
  failed read is logged and fails the action, which would otherwise fail
  writing its version.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Ash.Resource.Info, as: ResourceInfo
  alias AshPaperTrail.Resource.Info, as: PaperTrailInfo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &load_missing/1)
  end

  defp load_missing(changeset) do
    missing =
      Enum.filter(versioned(changeset.resource), fn name ->
        match?(%Ash.NotLoaded{}, Map.get(changeset.data, name))
      end)

    if missing == [], do: changeset, else: load(changeset, missing)
  end

  defp load(changeset, missing) do
    id = changeset.data.id

    query =
      changeset.resource
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select(missing)

    tenant = changeset.tenant || Map.get(changeset.data, :tenant_id)

    case Ash.read(query, authorize?: false, tenant: tenant) do
      {:ok, [row | _]} ->
        %{changeset | data: Map.merge(changeset.data, Map.take(row, missing))}

      # Gone since it was read: the destroy itself fails on it.
      {:ok, []} ->
        changeset

      {:error, error} ->
        Logger.error(
          "Failed to read pipeline #{id}'s attributes for its version: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # The attributes a version holds: all but the primary key and the
  # ignored ones (`paper_trail`'s `ignore_attributes`).
  defp versioned(resource) do
    skip = ResourceInfo.primary_key(resource) ++ PaperTrailInfo.ignore_attributes(resource)

    resource
    |> ResourceInfo.attributes()
    |> Enum.map(& &1.name)
    |> Enum.reject(&(&1 in skip))
  end
end
