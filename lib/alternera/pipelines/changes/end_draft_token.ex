defmodule Alternera.Pipelines.Changes.EndDraftToken do
  @moduledoc """
  Ends one draft token by hand (`Pipelines.DraftToken`'s `:end_now`). A
  token that has ended keeps when, why and by whom it did.
  """

  use Ash.Resource.Change

  require Logger

  alias Ash.Changeset

  @impl true
  def change(%{data: %{ended_at: nil}} = changeset, _opts, context) do
    actor_id = context.actor && Map.get(context.actor, :id)

    changeset
    |> Changeset.force_change_attributes(%{
      ended_at: DateTime.utc_now(),
      ended_reason: :by_person,
      ended_by_id: actor_id
    })
    |> Changeset.after_action(fn _changeset, record ->
      Logger.info(
        "Draft token #{record.id} (\"#{record.name}\", tenant #{record.tenant_id}) " <>
          "was ended by user #{actor_id}"
      )

      {:ok, record}
    end)
  end

  def change(changeset, _opts, _context), do: changeset
end
