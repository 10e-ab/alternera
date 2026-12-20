defmodule Alternera.Intakes.Changes.StampBuilt do
  @moduledoc """
  A move to `:built` keeps the version it was built as of (`built_version`):
  the status reads "Built · version N", and a version saved after it is
  not built yet.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.get_argument(changeset, :to) == :built and changeset.valid?,
      do: Ash.Changeset.force_change_attribute(changeset, :built_version, changeset.data.version),
      else: changeset
  end
end
