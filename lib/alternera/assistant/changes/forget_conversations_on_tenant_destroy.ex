defmodule Alternera.Assistant.Changes.ForgetConversationsOnTenantDestroy do
  @moduledoc """
  On a tenant's delete, ends the assistant conversations held in it, as
  `ForgetConversationsOnUserDestroy` does on a user's: the database's
  cascade removes their rows, and with them the only record of the history
  files, which hold the recorded traffic the tools answered with. The ids
  are read when the change is built, and forgotten once the delete has
  committed.
  """

  use Ash.Resource.Change

  alias Alternera.Assistant.Conversations

  @impl true
  def change(changeset, _opts, _context) do
    conversation_ids = Conversations.ids_of_tenant(changeset.data.id)

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, _tenant} = result ->
        Conversations.forget(conversation_ids)
        result

      _changeset, result ->
        result
    end)
  end
end
