defmodule AlterneraProxy.Accounts.Changes.DropAssistantStanding do
  @moduledoc """
  After a membership is created, changed or removed, drops the member's
  standing that `AlterneraProxy.Assistant.Access` keeps for a few seconds,
  on this node, so the pages `BroadcastAccessChanged` reloads answer from
  the new row. Another node's entry expires on its own.
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Accounts.Hooks

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, membership ->
      Hooks.membership_changed(membership.user_id)
      {:ok, membership}
    end)
  end

  # Only an after-action hook is added, which an atomic action runs as well.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
