defmodule Alternera.Conversations.Changes.AddSuggestions do
  @moduledoc """
  Adds the `add` argument's suggestions to a message's, each open, after
  the ones it has; a new suggestion for an answer that already has an open
  one replaces it.
  """

  use Ash.Resource.Change

  alias Alternera.Conversations.Changes.NormalizeSuggestions

  @impl true
  def change(changeset, _opts, _context) do
    added =
      changeset
      |> Ash.Changeset.get_argument(:add)
      |> NormalizeSuggestions.normalize()
      |> Enum.map(&Map.merge(&1, %{"id" => Ecto.UUID.generate(), "state" => "open"}))

    keys = MapSet.new(added, & &1["answer"])
    before = Ash.Changeset.get_data(changeset, :suggestions) || []
    kept = Enum.reject(before, &(&1["state"] == "open" and MapSet.member?(keys, &1["answer"])))

    Ash.Changeset.force_change_attribute(changeset, :suggestions, kept ++ added)
  end
end
