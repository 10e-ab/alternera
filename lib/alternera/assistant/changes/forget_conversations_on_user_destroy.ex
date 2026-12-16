defmodule Alternera.Assistant.Changes.ForgetConversationsOnUserDestroy do
  @moduledoc """
  On a user's delete, ends their assistant conversations properly.

  The conversations go by the database's cascade with the user, which
  neither stops a running `ConversationServer` (it would finish its turn
  for a user who is gone, a deleted super admin's built-in tools included)
  nor removes the history files an API backend kept, which hold every tool
  result the conversation read. Their ids are read when the change is
  built, before the delete (`Conversations.ids_of_user/1`), and forgotten
  once it has committed (`Conversations.forget/1`); a delete that is
  rolled back keeps them.
  Listed on `Accounts.User`'s `:destroy` by name, as the assistant's
  validations are: Accounts does not call into the Assistant.
  """

  use Ash.Resource.Change

  alias Alternera.Assistant.Conversations

  @impl true
  def change(changeset, _opts, _context) do
    # Read when the change is built, and carried by the closure: a context
    # set in a before_action is not certain to reach the after_transaction.
    conversation_ids = Conversations.ids_of_user(changeset.data.id)

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, _user} = result ->
        Conversations.forget(conversation_ids)
        result

      _changeset, result ->
        result
    end)
  end

  # Hooks only, no attribute change: fine in an atomic destroy.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
