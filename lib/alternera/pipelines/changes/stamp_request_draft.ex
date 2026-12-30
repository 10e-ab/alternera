defmodule Alternera.Pipelines.Changes.StampRequestDraft do
  @moduledoc """
  Writes who saved a request's draft, and when, on the draft itself: the
  user, and the name to show (an API key's own name for a save made with
  one, as the version history names it; "the assistant" for a save made
  with a conversation's key). Each save takes the next
  `save_number`.
  """
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Checks.ActorRoles

  @impl true
  def change(changeset, _opts, context) do
    user_id =
      case ActorRoles.user_id(context.actor) do
        {:ok, id} when is_binary(id) -> id
        _none -> nil
      end

    Ash.Changeset.force_change_attributes(changeset, %{
      saved_by_id: user_id,
      saved_by_name: name(context.actor),
      saved_at: DateTime.utc_now()
    })
    |> Ash.Changeset.atomic_update(:save_number, expr(save_number + 1))
  end

  defp name(actor) do
    case ApiKey.from_actor(actor) do
      # A conversation key's name is "assistant:" and the conversation's id:
      # nothing a reader can use.
      %{conversation_id: id} when is_binary(id) -> "the assistant"
      %{name: name} when is_binary(name) and name != "" -> name
      _no_key -> person(actor)
    end
  end

  defp person(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp person(%{name: name}) when is_binary(name) and name != "", do: name
  defp person(_actor), do: "someone"
end
