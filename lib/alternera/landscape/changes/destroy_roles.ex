defmodule Alternera.Landscape.Changes.DestroyRoles do
  @moduledoc """
  Destroys the `SystemRole`s of a person or a system before the record, in
  its transaction, through the roles' own destroy action, so each one
  leaves a version as a role removed by hand does. The database would
  delete them anyway (`on_delete: :delete`), without a version.

  `key:` names the role's column that points at the record being destroyed:
  `:person_id` (the default) or `:external_system_id`.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Landscape.SystemRole
  alias Alternera.SystemActor

  @impl true
  def change(changeset, opts, context) do
    key = Keyword.get(opts, :key, :person_id)

    Ash.Changeset.before_action(changeset, fn changeset ->
      record = changeset.data

      SystemRole
      |> Ash.Query.filter(^ref(key) == ^record.id)
      |> Ash.bulk_destroy(:destroy, %{},
        actor: context.actor || SystemActor.new(),
        tenant: record.tenant_id,
        authorize?: false,
        strategy: [:stream],
        return_errors?: true
      )
      |> case do
        %Ash.BulkResult{status: :success} ->
          changeset

        %Ash.BulkResult{errors: errors} ->
          Logger.error("Could not delete the system roles of #{record.id}: #{inspect(errors)}")
          Ash.Changeset.add_error(changeset, message: "its parts in systems could not be deleted")
      end
    end)
  end
end
