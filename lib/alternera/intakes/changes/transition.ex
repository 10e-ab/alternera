defmodule Alternera.Intakes.Changes.Transition do
  @moduledoc """
  Moves an intake to the status `to`, when `Intakes.Flow` allows the move.
  Submitting a draft or answering "needs information" goes through
  `:submit`, which checks the answers, never through here; moving to "needs
  information" needs a note, the question the requester answers.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Flow

  @impl true
  def change(changeset, _opts, _context) do
    from = changeset.data.status
    to = Ash.Changeset.get_argument(changeset, :to)
    note = Ash.Changeset.get_argument(changeset, :note)

    cond do
      to == :submitted and Flow.submittable?(from) ->
        Ash.Changeset.add_error(changeset,
          field: :to,
          message: "submit the intake instead: submitting checks its answers"
        )

      not Flow.allowed?(from, to) ->
        Ash.Changeset.add_error(changeset,
          field: :to,
          message: "an intake cannot move from #{Flow.label(from)} to #{Flow.label(to)}"
        )

      to == :needs_information and blank?(note) ->
        Ash.Changeset.add_error(changeset,
          field: :note,
          message: "say what information is needed"
        )

      true ->
        Ash.Changeset.force_change_attribute(changeset, :status, to)
    end
  end

  defp blank?(nil), do: true
  defp blank?(text), do: String.trim(text) == ""
end
