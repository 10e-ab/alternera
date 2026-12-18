defmodule Alternera.Intakes.Changes.MailPeople do
  @moduledoc """
  After a status move is committed, tells the people it concerns by mail,
  as each chose (`Intakes.Mail`). Nothing is sent for a move that is
  rolled back, and a mail that cannot go never fails the action.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Mail

  @impl true
  def change(changeset, _opts, _context) do
    from = changeset.data.status

    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, intake} ->
        Mail.status_changed(intake, from)
        {:ok, intake}

      _changeset, error ->
        error
    end)
  end
end
