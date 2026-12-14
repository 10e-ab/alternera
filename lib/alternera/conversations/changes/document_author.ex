defmodule Alternera.Conversations.Changes.DocumentAuthor do
  @moduledoc "Names who added a document: the assistant for a conversation's key, else the acting user."

  use Ash.Resource.Change

  alias Alternera.Accounts.ApiKey
  alias Alternera.Intakes.Submissions

  @impl true
  def change(changeset, _opts, context) do
    name =
      cond do
        match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(context.actor)) ->
          "Assistant"

        match?(%{system: true}, context.actor) ->
          "Alternera"

        is_nil(context.actor) ->
          nil

        true ->
          Submissions.user_name(context.actor)
      end

    Ash.Changeset.force_change_attribute(changeset, :author_name, name)
  end
end
