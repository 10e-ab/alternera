defmodule AlterneraProxy.Editing.Errors.WriteRefused do
  @moduledoc """
  A write that goes with a save (`Session.commit/3`'s `with:`) refused, so
  the whole save is rolled back. It carries the write's `index` in the list
  and its `reason`, so they survive the transaction (`Ash.transact/3` turns
  any error into an Ash error); the session gives them back as
  `{:with, index, reason}`.
  """
  use Splode.Error, fields: [:index, :reason], class: :invalid

  def message(%{index: index, reason: reason}),
    do: "the write #{index} that goes with the save was refused: #{inspect(reason)}"
end
