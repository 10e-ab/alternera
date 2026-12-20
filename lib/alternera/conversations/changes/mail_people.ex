defmodule Alternera.Conversations.Changes.MailPeople do
  @moduledoc """
  After a message is committed, tells the people in its conversation by
  mail, as each chose (`Conversations.Mail`), with what the action's
  context adds under `:mail` (`Mail.written/2`'s `extra`). A mail that
  cannot go never fails the action.
  """

  use Ash.Resource.Change

  alias Alternera.Conversations.Mail

  @impl true
  def change(changeset, _opts, _context) do
    extra = Map.get(changeset.context, :mail, %{})

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, message} ->
        Mail.written(message, extra)
        {:ok, message}

      _changeset, error ->
        error
    end)
  end
end
