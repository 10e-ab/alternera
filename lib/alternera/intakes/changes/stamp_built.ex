defmodule Alternera.Intakes.Changes.StampBuilt do
  @moduledoc """
  A move to `:built` stamps the request's next version: `build_number`
  one more than before (1 at the first build), and `built_version` the
  revision it was built as of. The status reads "Built · version N", and a
  change written after it is not built yet ("Changed since version N was
  built"). A move to `:built` from `:built` stamps nothing.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    data = changeset.data

    if Ash.Changeset.get_argument(changeset, :to) == :built and data.status != :built and
         changeset.valid? do
      changeset
      |> Ash.Changeset.force_change_attribute(:built_version, data.version)
      |> Ash.Changeset.force_change_attribute(:build_number, (data.build_number || 0) + 1)
    else
      changeset
    end
  end
end
