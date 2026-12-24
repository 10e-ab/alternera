defmodule Alternera.Intakes.Changes.LandInSpec do
  @moduledoc """
  A move to `:built` of a request that names a spec writes what the
  request changed into the spec, in the transaction of the move
  (`Alternera.Specs.Library.apply_change/6`, whose module
  `Alternera.Specs.Change` has the rules): the request's `systems`,
  `flows` and `data_rows` against `spec_base`, with the request's id and
  title as the reason the spec's history shows.

  The write skips the spec's policies, since who marks a request built
  need not be allowed to edit specs, and carries the acting user, so the
  spec's history says who. Afterwards `spec_base` is the spec's landscape
  as the write left it, with the request's own three lists under
  `"request"`: building again brings only what changed since.

  What the write did is on the result as metadata, `spec_change`:
  `%{added:, changed:, removed:, kept:}`.

  A write that fails fails the move, with a sentence. A spec that is gone
  (the request's `spec_id` is emptied when its spec is deleted; this is
  the same found late) does not: the request becomes built, a warning is
  logged and its `spec_id` is emptied. A move to `:built` from `:built`,
  and a request without a spec, write nothing.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Specs.Library

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data

    if Ash.Changeset.get_argument(changeset, :to) == :built and data.status != :built and
         data.spec_id != nil do
      Ash.Changeset.before_action(changeset, &land(&1, context.actor))
    else
      changeset
    end
  end

  defp land(changeset, actor) do
    request = changeset.data

    own = %{
      "systems" => request.systems,
      "flows" => request.flows,
      "data_rows" => request.data_rows
    }

    reason = %{request_id: request.id, request_name: request.title}

    case Library.apply_change(
           request.tenant_id,
           actor,
           request.spec_id,
           own,
           request.spec_base,
           reason
         ) do
      {:ok, %{landscape: landscape} = summary} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:spec_base, Map.put(landscape, "request", own))
        |> Ash.Changeset.after_action(fn _changeset, built ->
          {:ok, Ash.Resource.put_metadata(built, :spec_change, Map.delete(summary, :landscape))}
        end)

      {:error, :not_found} ->
        Logger.warning(
          "Intake: the spec #{request.spec_id} that request #{request.id} changes is gone; " <>
            "the request is built without it"
        )

        changeset
        |> Ash.Changeset.force_change_attribute(:spec_id, nil)
        |> Ash.Changeset.force_change_attribute(:spec_base, nil)

      {:error, error} ->
        # Logged by `Specs.Library`.
        Ash.Changeset.add_error(changeset,
          field: :spec_id,
          message:
            "the request's changes could not be written to its spec: " <>
              Library.error_message(error)
        )
    end
  end
end
