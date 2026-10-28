defmodule AlterneraProxy.Testing.Changes.SettleOnce do
  @moduledoc """
  A `TestUpdateCandidate` settles once: the update only affects the row while
  it is still pending (`applied_at` and `dismissed_at` both nil), checked in
  the UPDATE itself rather than by reading first. A candidate that someone
  else settled between the caller's read and this write matches zero rows, and
  the data layer answers `Ash.Error.Changes.StaleRecord`.
  """
  use Ash.Resource.Change

  require Ash.Expr
  import Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.filter(changeset, expr(is_nil(applied_at) and is_nil(dismissed_at)))
  end
end
