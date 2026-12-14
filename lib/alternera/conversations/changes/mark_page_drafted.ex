defmodule Alternera.Conversations.Changes.MarkPageDrafted do
  @moduledoc """
  A page the assistant wrote (a conversation's key) is drafted; one a
  person writes or changes is not.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.ApiKey

  @impl true
  def change(changeset, _opts, context) do
    assistant? =
      match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(context.actor))

    Ash.Changeset.force_change_attribute(changeset, :drafted, assistant?)
  end
end
