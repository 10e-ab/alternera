defmodule Alternera.Intakes.Changes.RecordVersion do
  @moduledoc """
  Makes a request's next version, in the action's transaction, as the
  system actor:

    * `kind: :submit`: the first submit is version 1 ("Submitted"), and
      the deciders are asked for their yes from it on. A request submitted
      again after it was declined keeps its number.
    * `kind: :change` (`:apply_version`): a change written to the request,
      with each changed key's value before and after (`Intakes.Versions.diff/3`),
      who changed it (`marks`), and an optional `why` and `source`. It
      folds into the newest revision (each save kept as one of its
      `steps`, so it can be undone alone) when that is the same person's (or
      the assistant's, or Alternera's) from the last
      `Versions.group_minutes/0` minutes and nothing happened to the
      request since (`open_revision/2`: no move of its status, no yes
      given); otherwise it is the next revision, one more than the
      request's `version`. When it changes what the request type marks
      "changes the decision", `decision_version` moves to it, so the
      deciders' earlier yeses no longer count. A coming change on its
      day (`coming_id`) is always a revision of its own.

  The revision numbers are internal: they order the history and tie a yes,
  a link and a build to the request as it was. People see dates, and a
  version number only where the request was built (`build_number`).

  A failed write fails the action, so no change goes unrecorded.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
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
    marks = Ash.Changeset.get_argument(changeset, :marks) || %{}

    Ash.Changeset.before_action(changeset, fn changeset ->
      data = changeset.data
      diff = Versions.diff(data, changeset, marks)
      new_keys = Versions.decision_keys(data, Map.keys(diff))

      open =
        if argument(changeset, :coming_id),
          do: nil,
          else: open_revision(changeset, context.actor)

      step = %{"at" => DateTime.to_iso8601(DateTime.utc_now()), "changes" => diff}

      {number, changes, steps} =
        case open do
          nil ->
            {(data.version || 0) + 1, diff, [step]}

          revision ->
            {revision.number, fold(revision.changes, diff), Versions.steps(revision) ++ [step]}
        end

      changeset =
        changeset
        |> Ash.Changeset.force_change_attribute(:version, number)
        |> then(fn cs ->
          if new_keys == [] or (data.decision_version || 0) >= number,
            do: cs,
            else:
              cs
              |> Ash.Changeset.force_change_attribute(:decision_version, number)
              |> Ash.Changeset.force_change_attribute(:decision_changed_at, DateTime.utc_now())
        end)

      Ash.Changeset.put_context(changeset, :version_record, %{
        changes: changes,
        steps: steps,
        decision_keys: Versions.decision_keys(data, Map.keys(changes)),
        amend: open,
        number: number
      })
    end)
    |> record(context, fn _intake -> %{applied_at: DateTime.utc_now()} end)
  end

  # The newest revision, when this change folds into it: the same author
  # (a person by their id, the assistant or Alternera by name) and kind of
  # source, saved in the last `Versions.group_minutes/0` minutes, and
  # nothing happened to the request since (its status moved, a yes was
  # given), so a yes or a build always names a revision no later change
  # rewrites.
  defp open_revision(changeset, actor) do
    data = changeset.data
    source = Ash.Changeset.get_argument(changeset, :source) || %{"kind" => "person"}
    since = DateTime.add(DateTime.utc_now(), -Versions.group_minutes(), :minute)

    with number when is_integer(number) and number >= 2 <- data.version,
         {:ok, %IntakeVersion{} = latest} <- Versions.version(data, number),
         true <- same_author?(latest, actor),
         true <- latest.source["kind"] == source["kind"],
         # An import, an undo and a restore are each a change of their own:
         # a second undo folded into the first would keep only its source.
         false <- source["kind"] in ["import", "undo", "restore"],
         true <- DateTime.compare(latest.applied_at || latest.inserted_at, since) == :gt,
         true <- quiet_since?(data, latest.applied_at || latest.inserted_at) do
      latest
    else
      _ -> nil
    end
  end

  defp same_author?(latest, actor) do
    case user_id(actor) do
      nil -> latest.saved_by_id == nil and latest.author_name == author_name(actor)
      id -> latest.saved_by_id == id
    end
  end

  defp quiet_since?(intake, at) do
    yes_since? =
      intake.yeses
      |> Kernel.||(%{})
      |> Map.values()
      |> Enum.any?(fn yes ->
        with %{"at" => given} <- yes,
             {:ok, given, _} <- DateTime.from_iso8601(given) do
          DateTime.compare(given, DateTime.truncate(at, :second)) != :lt
        else
          _ -> false
        end
      end)

    not yes_since? and not moved_since?(intake, at)
  end

  defp moved_since?(intake, at) do
    Alternera.Intakes.IntakeEvent
    |> Ash.Query.filter(intake_id == ^intake.id and kind == :status and inserted_at > ^at)
    |> Ash.exists?(actor: Alternera.SystemActor.new(), tenant: intake.tenant_id)
    |> case do
      moved when is_boolean(moved) ->
        moved

      {:error, error} ->
        Logger.error("Requests: failed to read the moves of #{intake.id}: #{inspect(error)}")
        true
    end
  end

  # A change folded into a revision: each key keeps the value before the
  # revision and takes the newest after it; a key put back drops out.
  defp fold(old, new) do
    new
    |> Enum.reduce(old || %{}, fn {key, change}, acc ->
      case Map.fetch(acc, key) do
        {:ok, kept} -> Map.put(acc, key, %{change | "from" => kept["from"]})
        :error -> Map.put(acc, key, change)
      end
    end)
    |> Enum.reject(fn {_key, change} -> Versions.same?(change["from"], change["to"]) end)
    |> Map.new()
  end

  defp record(changeset, context, attrs_fun) do
    Ash.Changeset.after_action(changeset, fn changeset, intake ->
      base = attrs_fun.(intake)
      computed = changeset.context[:version_record] || %{}

      attrs = version_attrs(changeset, context, intake, base, computed)

      case write(intake, attrs, computed[:amend], argument(changeset, :coming_id)) do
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

  defp version_attrs(changeset, context, intake, base, computed) do
    %{
      intake_id: intake.id,
      state: :saved,
      why: Ash.Changeset.get_argument(changeset, :why) || base[:why],
      source:
        Ash.Changeset.get_argument(changeset, :source) || base[:source] || %{"kind" => "person"},
      author_name: author_name(context.actor),
      saved_by_id: user_id(context.actor),
      changes: Map.get(computed, :changes, base[:changes] || %{}),
      steps: Map.get(computed, :steps, []),
      decision_keys: Map.get(computed, :decision_keys, []),
      number: computed[:number] || base[:number]
    }
    |> Map.merge(Map.take(base, [:applied_at]))
  end

  # Folded into the open revision, a new revision, or a coming change made
  # current.
  defp write(intake, attrs, %IntakeVersion{} = open, _coming_id) do
    Ash.update(open, Map.take(attrs, [:changes, :steps, :decision_keys, :applied_at]),
      actor: Alternera.SystemActor.new(),
      tenant: intake.tenant_id
    )
  end

  defp write(intake, attrs, nil, nil) do
    Ash.create(IntakeVersion, attrs, actor: Alternera.SystemActor.new(), tenant: intake.tenant_id)
  end

  defp write(intake, attrs, nil, coming_id), do: make_current(intake, coming_id, attrs)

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
          steps: attrs.steps,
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
      %{email: email} when not is_nil(email) -> MemberName.shown(actor)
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
