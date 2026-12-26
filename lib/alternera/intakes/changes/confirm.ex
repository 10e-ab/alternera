defmodule Alternera.Intakes.Changes.Confirm do
  @moduledoc """
  `:confirm` stores who said that what was built works as asked, when,
  and the revision it was built as of (`built_version`), in `confirmed`.
  The stored word is never cleared: after a later build its `"version"`
  is no longer the request's `built_version`, and it no longer counts
  (`Submissions.confirmed/1`).
  """

  use Ash.Resource.Change

  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.Submissions

  @impl true
  def change(changeset, _opts, context) do
    by =
      case ActorRoles.user_id(context.actor) do
        {:ok, id} -> id
        :error -> nil
      end

    Ash.Changeset.force_change_attribute(changeset, :confirmed, %{
      "by" => by,
      "name" => Submissions.user_name(context.actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "version" => changeset.data.built_version
    })
  end
end
