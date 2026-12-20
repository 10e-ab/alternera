defmodule Alternera.Intakes.Changes.RecordVersion do
  @moduledoc """
  Makes a request's next version, in the action's transaction, as the
  system actor:

    * `kind: :submit`: the first submit is version 1 ("Submitted"), and
      the deciders are asked for their yes from it on. A request submitted
      again after it was declined keeps its number.
    * `kind: :change` (`:apply_version`): one more than the saved version,
      with each changed key's value before and after (`Intakes.Versions.diff/3`),
      who changed it (`marks`), `why` and `source`. When it changes what the
      request type marks "changes the decision", `decision_version` moves
      to it, so the deciders' earlier yeses no longer count. A coming
      change on its day (`coming_id`) gets its number in place.

  A failed write fails the action, so no change goes unrecorded.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.IntakeVersion
  alias Alternera.Intakes.Versions
  alias Ash.Resource.Info

  @impl true
  def change(changeset, opts, context) do
    case Keyword.fetch!(opts, :kind) do
      :submit -> submit(changeset, context)
      :change -> versioned(changeset, context)
    end
  end

  defp submit(changeset, context) do
    if (changeset.data.version || 0) >= 1 do
      changeset
    else
      now = DateTime.utc_now()

      changeset
      |> Ash.Changeset.force_change_attribute(:version, 1)
      |> Ash.Changeset.force_change_attribute(:decision_version, 1)
      |> Ash.Changeset.force_change_attribute(:decision_changed_at, now)
      |> record(context, fn _intake ->
        %{
          number: 1,
          why: "Submitted",
          source: %{"kind" => "submit"},
          applied_at: now,
          changes: %{}
        }
      end)
    end
  end

  defp versioned(changeset, context) do
    number = (changeset.data.version || 0) + 1
    marks = Ash.Changeset.get_argument(changeset, :marks) || %{}

    Ash.Changeset.before_action(changeset, fn changeset ->
      changes = Versions.diff(changeset.data, changeset, marks)
      keys = Versions.decision_keys(changeset.data, Map.keys(changes))

      changeset =
        changeset
        |> Ash.Changeset.force_change_attribute(:version, number)
        |> then(fn cs ->
          if keys == [],
            do: cs,
            else:
              cs
              |> Ash.Changeset.force_change_attribute(:decision_version, number)
              |> Ash.Changeset.force_change_attribute(:decision_changed_at, DateTime.utc_now())
        end)

      changeset
      |> Ash.Changeset.put_context(:version_record, %{changes: changes, decision_keys: keys})
    end)
    |> record(context, fn _intake ->
      %{number: number, applied_at: DateTime.utc_now()}
    end)
  end

  defp record(changeset, context, attrs_fun) do
    Ash.Changeset.after_action(changeset, fn changeset, intake ->
      base = attrs_fun.(intake)
      computed = changeset.context[:version_record] || %{}

      attrs =
        %{
          intake_id: intake.id,
          state: :saved,
          why: Ash.Changeset.get_argument(changeset, :why) || base[:why],
          source:
            Ash.Changeset.get_argument(changeset, :source) || base[:source] ||
              %{"kind" => "person"},
          author_name: author_name(context.actor),
          saved_by_id: user_id(context.actor),
          changes: Map.get(computed, :changes, base[:changes] || %{}),
          decision_keys: Map.get(computed, :decision_keys, [])
        }
        |> Map.merge(Map.take(base, [:number, :applied_at]))

      result =
        case argument(changeset, :coming_id) do
          nil ->
            Ash.create(IntakeVersion, attrs,
              actor: Alternera.SystemActor.new(),
              tenant: intake.tenant_id
            )

          coming_id ->
            make_current(intake, coming_id, attrs)
        end

      case result do
        {:ok, _version} ->
          {:ok, intake}

        {:error, error} ->
          Logger.error(
            "Requests: failed to record version #{attrs.number} of #{intake.id}: #{inspect(error)}"
          )

          {:error, error}
      end
    end)
  end

  defp argument(changeset, name) do
    if Info.action_input?(changeset.resource, changeset.action.name, name),
      do: Ash.Changeset.get_argument(changeset, name),
      else: nil
  end

  # A coming change keeps its why, source and who saved it; on its day it
  # gets its number and what it changed against the request as it is then.
  defp make_current(intake, coming_id, attrs) do
    with {:ok, coming} <-
           Ash.get(IntakeVersion, coming_id,
             actor: Alternera.SystemActor.new(),
             tenant: intake.tenant_id
           ) do
      Ash.update(
        coming,
        %{
          number: attrs.number,
          state: :saved,
          applied_at: attrs.applied_at,
          changes: attrs.changes,
          decision_keys: attrs.decision_keys
        },
        actor: Alternera.SystemActor.new(),
        tenant: intake.tenant_id
      )
    end
  end

  defp author_name(actor) do
    case actor do
      %{system: true} -> "Alternera"
      %{name: name} when is_binary(name) and name != "" -> name
      %{email: email} when not is_nil(email) -> to_string(email)
      _ -> nil
    end
  end

  defp user_id(actor) do
    case ActorRoles.user_id(actor) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
