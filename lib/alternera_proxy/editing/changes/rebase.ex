defmodule AlterneraProxy.Editing.Changes.Rebase do
  @moduledoc """
  Compare-and-set reset of a `Draft` onto a new base (after a save, or
  "take theirs"): clean, not diverged, `rev` still increasing.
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

    changeset
    |> Ash.Changeset.filter(expr(rev == ^base_rev))
    |> Ash.Changeset.force_change_attribute(:rev, base_rev + 1)
    |> Ash.Changeset.force_change_attribute(:document, arg.(:document))
    |> Ash.Changeset.force_change_attribute(:base_updated_at, arg.(:base_updated_at))
    |> Ash.Changeset.force_change_attribute(:base_version_id, arg.(:base_version_id))
    |> Ash.Changeset.force_change_attribute(:dirty, false)
    |> Ash.Changeset.force_change_attribute(:diverged_at, nil)
    |> Ash.Changeset.force_change_attribute(:diverged_by, nil)
    |> Ash.Changeset.force_change_attribute(:last_editor, arg.(:last_editor))
    |> Ash.Changeset.force_change_attribute(:log, Enum.take(log ++ [entry], -Draft.log_cap()))
  end
end
