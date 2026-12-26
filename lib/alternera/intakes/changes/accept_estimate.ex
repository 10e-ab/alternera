defmodule Alternera.Intakes.Changes.AcceptEstimate do
  @moduledoc """
  `:accept_estimate` stores who accepted the builder's estimate, when, and
  the values accepted (`Estimate.values/1`), in `estimate_accepted`. The
  stored word is never cleared: once the estimate says something else its
  `"estimate"` is no longer the request's, it no longer counts
  (`Submissions.estimate_accepted/1`), and the requester is asked again.
  """

  use Ash.Resource.Change

  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Submissions

  @impl true
  def change(changeset, _opts, context) do
    by =
      case ActorRoles.user_id(context.actor) do
        {:ok, id} -> id
        :error -> nil
      end

    Ash.Changeset.force_change_attribute(changeset, :estimate_accepted, %{
      "by" => by,
      "name" => Submissions.user_name(context.actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "estimate" => Estimate.values(changeset.data.estimate)
    })
  end
end
