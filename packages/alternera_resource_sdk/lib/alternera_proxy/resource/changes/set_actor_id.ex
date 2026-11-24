defmodule AlterneraProxy.Resource.Changes.SetActorId do
  @moduledoc """
  Stamps a version row with the id of the actor that made the change
  (`c:AlterneraProxy.Resource.Host.actor_id/1`), on the version resource's
  create. AshPaperTrail's `belongs_to_actor` needs the actor's resource
  module, which a package cannot name.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.Resource.Host

  @impl true
  def change(changeset, _opts, context) do
    actor = context.actor || get_in(changeset.context, [:private, :actor])

    case actor && Host.impl().actor_id(actor) do
      id when is_binary(id) -> Ash.Changeset.force_change_attribute(changeset, :actor_id, id)
      _ -> changeset
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
