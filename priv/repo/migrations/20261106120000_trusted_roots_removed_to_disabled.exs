defmodule AlterneraProxy.Repo.Migrations.TrustedRootsRemovedToDisabled do
  @moduledoc """
  A trusted root is `:enabled` or `:disabled`: `:removed` (not trusted,
  hidden from the default view) trusted exactly as `:disabled` did, so the
  rows that hold it become `:disabled`. Data only; the column is text.
  """

  use Ecto.Migration

  def up do
    # The note (the API's `status_note`) says so, so the record does not pass
    # the rewrite off as the operator's own decision; who removed it, and
    # when, stay.
    execute("""
    UPDATE trusted_roots
    SET status = 'disabled',
        status_note = concat_ws('; ', status_note, 'Removed before Remove was retired; now turned off')
    WHERE status = 'removed'
    """)
  end

  # Which rows were `:removed` is not kept; they stay `:disabled`.
  def down, do: :ok
end
