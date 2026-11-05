defmodule AlterneraProxy.Accounts.UsagePlan.Changes.DefaultBurst do
  @moduledoc """
  A plan's burst is its rate's request count unless it names another, and
  goes with the rate when the rate is removed.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    requests = Ash.Changeset.get_attribute(changeset, :rate_requests)
    burst = Ash.Changeset.get_attribute(changeset, :rate_burst)

    cond do
      is_nil(requests) and not is_nil(burst) and
          not Ash.Changeset.changing_attribute?(changeset, :rate_burst) ->
        Ash.Changeset.force_change_attribute(changeset, :rate_burst, nil)

      is_integer(requests) and is_nil(burst) ->
        Ash.Changeset.force_change_attribute(changeset, :rate_burst, requests)

      true ->
        changeset
    end
  end
end
