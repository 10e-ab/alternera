defmodule Alternera.Intakes.Changes.CopyFromSpec do
  @moduledoc """
  A request that names a spec (`spec_id`) starts from the spec's
  landscape: its `systems` (the spec's system links, each with its role),
  `flows` and `data_rows`, the rows with the ids the spec gives them, and
  `spec_base`, the same three lists kept for the comparison when the
  request is built (`Changes.LandInSpec`).

  The spec must be one of the request's tenant: another tenant's, or an id
  that is none, is refused. Systems the create was given beside the spec
  (a guest's pick) are added to the spec's with the role they came with.
  A request without a spec is left as it is.
  """

  use Ash.Resource.Change

  alias Alternera.Landscape.FlowRows
  alias Alternera.Specs.Library

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :spec_id) do
      nil -> changeset
      spec_id -> copy(changeset, spec_id)
    end
  end

  defp copy(changeset, spec_id) do
    tenant = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant

    case Library.landscape(tenant, spec_id) do
      {:ok, %{"systems" => systems, "flows" => flows, "data_rows" => data_rows} = landscape} ->
        given = FlowRows.normalize(:systems, Ash.Changeset.get_attribute(changeset, :systems))
        held = MapSet.new(systems, & &1["id"])
        extra = Enum.reject(given, &(&1["id"] in held))

        changeset
        |> Ash.Changeset.force_change_attribute(:systems, systems ++ extra)
        |> Ash.Changeset.force_change_attribute(:flows, flows)
        |> Ash.Changeset.force_change_attribute(:data_rows, data_rows)
        |> Ash.Changeset.force_change_attribute(:spec_base, landscape)

      {:error, :not_found} ->
        Ash.Changeset.add_error(changeset,
          field: :spec_id,
          message: "is not a spec of this tenant"
        )

      {:error, error} ->
        # Logged by `Specs.Library`.
        Ash.Changeset.add_error(changeset,
          field: :spec_id,
          message: "could not be read (#{Library.error_message(error)}); try again"
        )
    end
  end
end
