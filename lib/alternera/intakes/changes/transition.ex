defmodule Alternera.Intakes.Changes.Transition do
  @moduledoc """
  Moves a request to the status `to`, when `Intakes.Flow` allows the move.
  Submitting a draft goes through `:submit`, which checks the answers,
  never through here.
  """

  use Ash.Resource.Change

  alias Alternera.Intakes.Flow

  @impl true
  def change(changeset, _opts, _context) do
    from = changeset.data.status
    to = Ash.Changeset.get_argument(changeset, :to)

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

      true ->
        Ash.Changeset.force_change_attribute(changeset, :status, to)
    end
  end
end
