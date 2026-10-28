defmodule AlterneraProxy.Editing.Changes.ApplyOp do
  @moduledoc """
  Compare-and-set write of one operation to a `Draft`: the update only
  affects the row while its `rev` is still `base_rev`, otherwise the data
  layer raises `Ash.Error.Changes.StaleRecord`.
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

    changeset
    |> Ash.Changeset.filter(expr(rev == ^base_rev))
    |> Ash.Changeset.force_change_attribute(:rev, base_rev + 1)
    |> Ash.Changeset.force_change_attribute(
      :document,
      Ash.Changeset.get_argument(changeset, :document)
    )
    |> Ash.Changeset.force_change_attribute(:dirty, true)
    |> Ash.Changeset.force_change_attribute(
      :last_editor,
      Ash.Changeset.get_argument(changeset, :last_editor)
    )
    |> Ash.Changeset.force_change_attribute(:log, Enum.take(log ++ [entry], -Draft.log_cap()))
  end
end
