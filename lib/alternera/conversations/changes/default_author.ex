defmodule Alternera.Conversations.Changes.DefaultAuthor do
  @moduledoc """
  Fills in who said a message when the caller did not: the assistant, for
  an assistant conversation's key (whose message is then of kind
  `:assistant`, whatever was asked), else the acting user's name.
  """

  use Ash.Resource.Change

  alias Alternera.Accounts.ApiKey
  alias Alternera.Intakes.Submissions

  @impl true
  def change(changeset, _opts, context) do
    if assistant?(context.actor) do
      changeset
      |> Ash.Changeset.force_change_attribute(:kind, :assistant)
      |> Ash.Changeset.force_change_attribute(:author_name, "Assistant")
      |> Ash.Changeset.force_change_attribute(:author_person_id, nil)
    else
      case Ash.Changeset.get_attribute(changeset, :author_name) do
        name when is_binary(name) and name != "" ->
          changeset

        _ ->
          Ash.Changeset.force_change_attribute(changeset, :author_name, actor_name(context.actor))
      end
    end
  end

  defp actor_name(%{system: true}), do: "Alternera"
  defp actor_name(nil), do: "Someone"
  defp actor_name(actor), do: Submissions.user_name(actor)

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))
end
