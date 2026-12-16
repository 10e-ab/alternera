defmodule Alternera.Conversations.Changes.DefaultAuthor do
  @moduledoc """
  Fills in who said a message when the caller did not: the assistant, for
  an assistant conversation's key (whose message is then of kind
  `:assistant`, whatever was asked), else the acting user's name.

  When a user gives someone else's name, the user is kept as `recorded_by`:
  the message is said by that person and written down by the user. Mail
  that arrives by itself (the system acting) is not recorded by anyone.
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
          recorded_by(changeset, name, context.actor)

        _ ->
          Ash.Changeset.force_change_attribute(changeset, :author_name, actor_name(context.actor))
      end
    end
  end

  defp recorded_by(changeset, _name, %{system: true}), do: changeset
  defp recorded_by(changeset, _name, nil), do: changeset

  defp recorded_by(changeset, name, actor) do
    member = actor_name(actor)

    # Their own name, however it was typed, is their own word.
    if String.downcase(to_string(member)) == String.downcase(name),
      do: changeset,
      else: Ash.Changeset.force_change_attribute(changeset, :recorded_by, member)
  end

  defp actor_name(%{system: true}), do: "Alternera"
  defp actor_name(nil), do: "Someone"
  defp actor_name(actor), do: Submissions.user_name(actor)

  defp assistant?(actor),
    do: match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor))
end
