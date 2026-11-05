defmodule AlterneraProxy.Editing.Changes.CarryRename do
  @moduledoc """
  Compare-and-set write of a rename into a `Draft` from outside its session
  (`Draft`'s `:carry_rename`): the renamed document, a log entry, `rev`
  advanced, the unsaved edits and a divergence kept. With `move_base?` the
  base moves to the stored version the same transaction wrote.
  """
  use Ash.Resource.Change

  require Ash.Expr
  import Ash.Expr

  alias AlterneraProxy.Editing.Draft

  @impl true
  def change(changeset, _opts, _context) do
    base_rev = Ash.Changeset.get_argument(changeset, :base_rev)
    entry = Ash.Changeset.get_argument(changeset, :entry)
    log = changeset.data.log || []
    arg = &Ash.Changeset.get_argument(changeset, &1)

    changeset =
      changeset
      |> Ash.Changeset.filter(expr(rev == ^base_rev))
      |> Ash.Changeset.force_change_attribute(:rev, base_rev + 1)
      |> Ash.Changeset.force_change_attribute(:document, arg.(:document))
      |> Ash.Changeset.force_change_attribute(
        :log,
        Enum.take(log ++ [Map.put(entry, "rev", base_rev + 1)], -Draft.log_cap())
      )

    if arg.(:move_base?) do
      changeset
      |> Ash.Changeset.force_change_attribute(:base_updated_at, arg.(:base_updated_at))
      |> Ash.Changeset.force_change_attribute(:base_version_id, arg.(:base_version_id))
    else
      changeset
    end
  end
end
