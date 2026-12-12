defmodule Alternera.Landscape.Changes.DestroyEndpoints do
  @moduledoc """
  Destroys a system's endpoints before the system, in its transaction,
  through the endpoints' own destroy action, so each one leaves a version
  as an endpoint deleted by hand does. The database would delete them
  anyway (`on_delete: :delete`), without a version.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Landscape.SystemEndpoint
  alias Alternera.SystemActor

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      system = changeset.data

      SystemEndpoint
      |> Ash.Query.filter(external_system_id == ^system.id)
      |> Ash.bulk_destroy(:destroy, %{},
        actor: context.actor || SystemActor.new(),
        tenant: system.tenant_id,
        authorize?: false,
        strategy: [:stream],
        return_errors?: true
      )
      |> case do
        %Ash.BulkResult{status: :success} ->
          changeset

        %Ash.BulkResult{errors: errors} ->
          Logger.error(
            "Could not delete the endpoints of system #{system.id}: #{inspect(errors)}"
          )

          Ash.Changeset.add_error(changeset,
            message: "the system's endpoints could not be deleted"
          )
      end
    end)
  end
end
