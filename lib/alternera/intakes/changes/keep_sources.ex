defmodule Alternera.Intakes.Changes.KeepSources do
  @moduledoc """
  Keeps `answer_sources` true (plan 072 phase 4, "a fact taken from a mail
  shows its source"): an answer changed in an edit that does not name a new
  source for it loses the one it had, since it is no longer what the
  message said.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    before = Ash.Changeset.get_data(changeset, :answers) || %{}
    after_ = Ash.Changeset.get_attribute(changeset, :answers) || %{}
    old_sources = Ash.Changeset.get_data(changeset, :answer_sources) || %{}
    sources = Ash.Changeset.get_attribute(changeset, :answer_sources) || %{}

    stale =
      for {key, _id} <- sources,
          Map.get(before, key) != Map.get(after_, key),
          Map.get(old_sources, key) == Map.get(sources, key),
          do: key

    if stale == [],
      do: changeset,
      else:
        Ash.Changeset.force_change_attribute(changeset, :answer_sources, Map.drop(sources, stale))
  end
end
