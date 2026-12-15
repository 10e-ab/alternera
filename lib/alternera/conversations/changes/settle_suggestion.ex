defmodule Alternera.Conversations.Changes.SettleSuggestion do
  @moduledoc """
  Marks the `suggestion_id` suggestion `applied` or `dismissed`. One that is
  not open, or not there, is refused.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    id = Ash.Changeset.get_argument(changeset, :suggestion_id)
    state = changeset |> Ash.Changeset.get_argument(:state) |> to_string()
    suggestions = Ash.Changeset.get_data(changeset, :suggestions) || []

    if Enum.any?(suggestions, &(&1["id"] == id and &1["state"] == "open")) do
      updated =
        Enum.map(suggestions, fn
          %{"id" => ^id} = s -> Map.put(s, "state", state)
          s -> s
        end)

      Ash.Changeset.force_change_attribute(changeset, :suggestions, updated)
    else
      Ash.Changeset.add_error(changeset,
        field: :suggestion_id,
        message: "that suggestion is not open any more"
      )
    end
  end
end
