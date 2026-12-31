defmodule Alternera.Intakes.Changes.RecordEvent do
  @moduledoc """
  Adds an entry to the intake's history after the action (`IntakeEvent`),
  in the same transaction, as the system actor:

    * `kind: :created`: the intake was started.
    * `kind: :status`: its status moved, with the `note` argument; answers
      the same action changed outside draft are recorded too.
    * `kind: :answers_changed`: the answers changed outside draft, each
      with its value before and after; nothing while a draft.
    * `kind: :assigned`: the assignee changed.
    * `kind: :estimate`: the builder's estimate (`Intakes.Estimate`) was
      given (an `:estimated` entry with the estimate) or changed (an
      `:estimate_changed` entry with it before and after); nothing when
      its values are the same.
    * `kind: :estimate_accepted`: the requester accepted the estimate,
      with the estimate accepted.
    * `kind: :confirmed`: the requester confirmed what was built, with the
      revision it was built as of.
    * `kind: :sent_back`: the requester said that what was built does not
      work: the `:status` entry of the move back, with what they said and
      the number of that build.
    * `kind: :tests_agreed`: a person said that the tests of scenarios are
      right, or that they have seen a note, with the scenarios' sentences.

  A failed write fails the action, so no change goes unrecorded.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.Answers
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.IntakeEvent

  @impl true
  def change(changeset, opts, context) do
    kind = Keyword.fetch!(opts, :kind)
    actor_id = actor_id(context.actor)

    Ash.Changeset.after_action(changeset, fn changeset, intake ->
      changeset
      |> entries(kind, intake)
      |> Enum.reduce_while({:ok, intake}, fn attrs, ok ->
        attrs = Map.merge(%{intake_id: intake.id, actor_id: actor_id}, attrs)

        case Ash.create(IntakeEvent, attrs,
               actor: Alternera.SystemActor.new(),
               tenant: intake.tenant_id
             ) do
          {:ok, _event} ->
            {:cont, ok}

          {:error, error} ->
            Logger.error(
              "Intake: failed to record #{kind} on intake #{intake.id}: #{inspect(error)}"
            )

            {:halt, {:error, error}}
        end
      end)
    end)
  end

  defp entries(_changeset, :created, intake), do: [%{kind: :created, to_status: intake.status}]

  defp entries(changeset, :status, intake) do
    status = %{
      kind: :status,
      from_status: changeset.data.status,
      to_status: intake.status,
      note: Ash.Changeset.get_argument(changeset, :note)
    }

    answers_entries(changeset, intake) ++ [status]
  end

  defp entries(changeset, :answers_changed, intake), do: answers_entries(changeset, intake)

  defp entries(changeset, :assigned, intake) do
    if changeset.data.assignee_id == intake.assignee_id,
      do: [],
      else: [%{kind: :assigned, details: %{"assignee_id" => intake.assignee_id}}]
  end

  defp entries(changeset, :estimate, intake) do
    before = changeset.data.estimate || %{}
    now = intake.estimate || %{}

    cond do
      Estimate.values(before) == Estimate.values(now) ->
        []

      Estimate.given?(before) ->
        [%{kind: :estimate_changed, details: %{"from" => before, "to" => now}}]

      true ->
        [%{kind: :estimated, details: now}]
    end
  end

  defp entries(_changeset, :estimate_accepted, intake),
    do: [%{kind: :estimate_accepted, details: intake.estimate || %{}}]

  defp entries(_changeset, :confirmed, intake),
    do: [%{kind: :confirmed, details: %{"version" => intake.built_version}}]

  defp entries(changeset, :sent_back, intake) do
    [
      %{
        kind: :status,
        from_status: changeset.data.status,
        to_status: intake.status,
        note: changeset |> Ash.Changeset.get_argument(:comment) |> cut(),
        details: %{"sent_back" => intake.build_number}
      }
    ]
  end

  defp entries(changeset, :tests_agreed, intake) do
    [id | _] = ids = changeset |> Ash.Changeset.get_argument(:seen) |> Map.keys()
    texts = for %{"id" => id, "text" => text} <- intake.scenario_changes, id in ids, do: text
    in_place = Map.take(intake.scenario_agreements[id], ["in_place_of"])
    [%{kind: :tests_agreed, details: Map.put(in_place, "scenarios", texts)}]
  end

  # A note takes 4000 characters.
  defp cut(text) do
    if String.length(text) > 4000, do: String.slice(text, 0, 3999) <> "…", else: text
  end

  defp answers_entries(changeset, intake) do
    before = changeset.data.answers || %{}
    diff = Answers.diff(before, intake.answers || %{})
    title_changed = changeset.data.title != intake.title

    diff =
      if title_changed,
        do: Map.put(diff, "_title", %{"from" => changeset.data.title, "to" => intake.title}),
        else: diff

    if changeset.data.status == :draft or diff == %{},
      do: [],
      else: [%{kind: :answers_changed, details: diff}]
  end

  defp actor_id(actor) do
    case ActorRoles.user_id(actor) do
      {:ok, id} -> id
      :error -> nil
    end
  end
end
