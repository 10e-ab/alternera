defmodule Alternera.Intakes.Changes.SetActorUser do
  @moduledoc """
  Sets `attribute` (a user id) to the acting user's id when the actor is a
  user; leaves it alone for the system actor (an import, the shipped types).
  """

  use Ash.Resource.Change

  alias Alternera.Checks.ActorRoles

  @impl true
  def change(changeset, opts, context) do
    attribute = Keyword.fetch!(opts, :attribute)

    case ActorRoles.user_id(context.actor) do
      {:ok, id} when is_binary(id) ->
        Ash.Changeset.force_change_attribute(changeset, attribute, id)

      _ ->
        changeset
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
