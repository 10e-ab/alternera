defmodule Alternera.Intakes.Changes.LandInSpec do
  @moduledoc """
  A move to `:built` of a request that names a spec writes what the
  request changed into the spec, in the transaction of the move:

    * its landscape (`Alternera.Specs.Library.apply_change/6`, whose
      module `Alternera.Specs.Change` has the rules): the request's
      `systems`, `flows` and `data_rows` against `spec_base`;
    * its scenarios (`Alternera.Specs.Library.apply_scenario_changes/6`,
      rules in `Alternera.Specs.ScenarioChange`): every row of
      `scenario_changes` that has not landed yet, added, reworded or
      removed in the spec, its tests linked to the scenario it wrote.

  Both carry the request's id and title as the reason the spec's history
  shows. The writes skip the spec's policies, since who marks a request
  built need not be allowed to edit specs, and carry the acting user, so
  the spec's history says who.

  Afterwards `spec_base` is the spec's landscape as the write left it,
  with the request's own three lists under `"request"`, and each written
  scenario row carries `"landed_build"` (the request's new
  `build_number`), the scenario it wrote as `"scenario_id"` and what that
  scenario says as `"was"`: building again brings only what changed since.

  A scenario the request adds must sit under a feature: while one has
  none, the move is refused with a sentence that says how many. A
  scenario that is not proven does not stop the move.

  What the writes did is on the result as metadata, `spec_change`:
  `%{added:, changed:, removed:, kept:}` for the landscape and, under
  `scenarios`, `%{added:, reworded:, removed:, kept:, features:}`.

  A write that fails fails the move, with a sentence. A spec that is gone
  (the request's `spec_id` is emptied when its spec is deleted; this is
  the same found late) does not: the request becomes built, a warning is
  logged and its `spec_id` is emptied; its scenario changes stay as they
  are. A move to `:built` from `:built`, and a request without a spec,
  write nothing.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Specs.Library
  alias Alternera.Specs.ScenarioRows

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data

    if Ash.Changeset.get_argument(changeset, :to) == :built and data.status != :built and
         data.spec_id != nil do
      case unplaced(data.scenario_changes) do
        0 ->
          Ash.Changeset.before_action(changeset, &land(&1, context.actor))

        count ->
          Ash.Changeset.add_error(changeset,
            field: :scenario_changes,
            message: unplaced_words(count)
          )
      end
    else
      changeset
    end
  end

  @doc """
  How many of the rows would stop a build: scenarios the request adds
  that sit under no feature yet and have not landed.
  """
  @spec unplaced([map()] | nil) :: non_neg_integer()
  def unplaced(rows) do
    Enum.count(List.wrap(rows), fn row ->
      row["kind"] == "added" and row["feature"] == nil and not ScenarioRows.landed?(row)
    end)
  end

  defp unplaced_words(1),
    do:
      "1 scenario has no feature yet: place it under a feature of the spec " <>
        "before the request is built"

  defp unplaced_words(count),
    do:
      "#{count} scenarios have no feature yet: place each under a feature of the spec " <>
        "before the request is built"

  defp land(changeset, actor) do
    request = changeset.data

    own = %{
      "systems" => request.systems,
      "flows" => request.flows,
      "data_rows" => request.data_rows
    }

    reason = %{request_id: request.id, request_name: request.title}
    build = Ash.Changeset.get_attribute(changeset, :build_number) || 1

    with {:ok, %{landscape: landscape} = summary} <-
           Library.apply_change(
             request.tenant_id,
             actor,
             request.spec_id,
             own,
             request.spec_base,
             reason
           ),
         {:ok, %{rows: rows} = scenarios} <-
           Library.apply_scenario_changes(
             request.tenant_id,
             actor,
             request.spec_id,
             request.scenario_changes,
             build,
             reason
           ) do
      metadata =
        summary
        |> Map.delete(:landscape)
        |> Map.put(:scenarios, Map.delete(scenarios, :rows))

      changeset
      |> Ash.Changeset.force_change_attribute(:spec_base, Map.put(landscape, "request", own))
      |> Ash.Changeset.force_change_attribute(:scenario_changes, rows)
      |> Ash.Changeset.after_action(fn _changeset, built ->
        {:ok, Ash.Resource.put_metadata(built, :spec_change, metadata)}
      end)
    else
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
