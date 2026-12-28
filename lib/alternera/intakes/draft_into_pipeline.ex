defmodule Alternera.Intakes.DraftIntoPipeline do
  @moduledoc """
  Puts a request's draft (`Pipelines.RequestDraft`) into its pipeline, by
  `Intakes.Drafts.put_into_pipeline/2`: the draft's definition is saved as
  the pipeline's next revision, the draft's tests become the pipeline's, and
  the draft goes. All in one transaction, in this order:

    1. The request, the draft and the pipeline are locked and read again
       (`Intakes.DraftLock`), and the refusals below are decided on what is
       stored then.
    2. The pipeline is saved by its own `:update` as the actor, so every
       check, the revision, the version and the link to the actor's task are
       those of a save in the editor. A draft that says what the pipeline
       says already takes no revision.
    3. The pipeline's own tests follow the steps the draft renamed
       (`Editing.DraftMerge.renames/2`). The draft keeps no record of its
       renames, so a step renamed and changed at once is not recognised:
       its tests stay on the old id and show that they need a look.
    4. The draft's tests lose their draft (`PipelineTests.take_over/2`),
       before the draft is destroyed, which would delete them. They keep
       their ids, so a scenario names the same test.
    5. The alert rules the draft changed go live with the pipeline where it
       follows saves, which is refused unless the actor is a tenant admin,
       and otherwise wait for the release (`Alerts.DraftRules.put_in/4`).
    6. The draft is destroyed, its editing draft with it.

  A name the draft renamed that other pipelines use (an input, a context
  name, a store: `Editing.RenamePlan`) is not renamed in them, as the
  editor's save offers to: they are live, and no part of the request. The
  first try is refused with their names, `{:others_use, names}`, and goes
  through once the caller says it told of them (`told:`). Read before the
  transaction, because the plan asks the open editing sessions, which may
  be waiting for the rows it locks.

  The exchange the pipeline is connected to (`source_exchange_id`) stays the
  pipeline's: it is no part of the definition, and connecting another takes
  no revision, so a draft cannot tell that its own is out of date.

  What the save and the destroy announce waits for the commit; a rollback
  announces nothing. Results stored for a test on the draft say nothing of
  the pipeline and are not carried over: the caller runs the pipeline's
  tests afterwards, as the editor does after a save.
  """

  require Logger

  alias Alternera.Alerts.DraftRule
  alias Alternera.Alerts.DraftRules
  alias Alternera.Alerts.OwnRule
  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.DraftMerge
  alias Alternera.Editing.Kinds
  alias Alternera.Editing.RenamePlan
  alias Alternera.Intakes.DraftLock
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Changes.AnnounceRequestDraft
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @typedoc "The pipeline as saved, whether it took a revision, and how many tests it took over."
  @type result :: %{
          pipeline: Pipeline.t(),
          changed?: boolean(),
          tests: non_neg_integer(),
          alert_rules: %{live: non_neg_integer(), waiting: non_neg_integer()}
        }

  @type refusal ::
          DraftLock.refusal()
          | :others_unread
          | {:others_use, [String.t()]}
          | {:behind, pos_integer()}
          | {:goes_live, String.t()}

  @doc """
  Puts `draft`, as the caller read it, into its pipeline as `actor`. `told:`
  names the pipelines the actor was told still use a name the draft renamed,
  `rules:` the alert rule changes they were told of (`DraftRules.stamp/1`).
  """
  @spec run(RequestDraft.t(), term(), keyword()) ::
          {:ok, result()} | {:error, refusal() | term()}
  def run(%RequestDraft{} = draft, actor, opts \\ []) do
    result =
      with :ok <- others_told(draft, Keyword.get(opts, :told, [])) do
        Ash.transact([Pipeline, RequestDraft, PipelineTest, Draft, OwnRule, DraftRule], fn ->
          write(draft, actor, opts[:rules])
        end)
      end

    case result do
      {:ok, %{changeset: changeset, result: result, draft: draft}} ->
        if result.changed?, do: Pipelines.announce_committed(changeset, result.pipeline, actor)
        AnnounceRequestDraft.put_into_pipeline(draft)
        DraftRules.committed(draft.tenant_id)
        {:ok, result}

      {:error, error} ->
        reason = DraftLock.reason(error)

        Logger.warning(
          "Requests: draft #{draft.id} was not put into pipeline #{draft.pipeline_id}: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  # Read as the system: the pipelines a rename breaks are named whoever asks.
  defp others_told(draft, told) do
    with {:ok, pipeline} <-
           Ash.get(Pipeline, draft.pipeline_id, tenant: draft.tenant_id, authorize?: false),
         document = Document.from_stored(draft.definition),
         {:ok, items} <-
           pipeline
           |> RenamePlan.subject(document)
           |> RenamePlan.plan(RenamePlan.changes(pipeline, document)) do
      # One whose unsaved edits alone use the name is not live with it.
      names = for item <- items, item.stored != nil or item.draft == nil, do: item.name
      if names -- told == [], do: :ok, else: DraftLock.refuse({:others_use, names})
    else
      {:error, error} ->
        if gone?(error) do
          DraftLock.refuse(:pipeline_gone)
        else
          Logger.error("Requests: what draft #{draft.id} renames was not read: #{inspect(error)}")
          DraftLock.refuse(:others_unread)
        end
    end
  end

  defp gone?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &is_struct(&1, Ash.Error.Query.NotFound))

  defp gone?(_error), do: false

  defp write(read, actor, rules) do
    with {:ok, draft, pipeline} <- DraftLock.take(read),
         :ok <- up_to_date(draft, pipeline),
         changeset = changeset(draft, pipeline, actor),
         {:ok, saved} <- Ash.update(changeset),
         :ok <- follow_renames(draft, pipeline),
         {:ok, tests} <- PipelineTests.take_over(draft, actor),
         {:ok, alert_rules} <- alert_rules(draft, saved, rules, actor),
         :ok <- destroy(draft, actor) do
      result = %{
        pipeline: saved,
        changed?: saved.revision != pipeline.revision,
        tests: tests,
        alert_rules: alert_rules
      }

      # Bare: `Ash.transact/3` wraps it in `:ok` itself, and rolls back on an
      # error tuple.
      %{changeset: changeset, result: result, draft: draft}
    end
  end

  defp up_to_date(draft, pipeline) do
    case RequestDraft.behind(draft, pipeline) do
      0 -> :ok
      behind -> DraftLock.refuse({:behind, behind})
    end
  end

  defp changeset(draft, pipeline, actor) do
    attrs =
      draft.definition
      |> RequestDraft.attrs()
      |> Map.delete(:source_exchange_id)
      |> Map.put(:expected_updated_at, pipeline.updated_at)

    Ash.Changeset.for_update(pipeline, :update, attrs,
      actor: actor,
      tenant: pipeline.tenant_id,
      context: Kinds.Pipeline.in_transaction_context()
    )
  end

  defp alert_rules(draft, saved, read, actor) do
    case DraftRules.put_in(draft, saved.revision, read, actor) do
      {:error, {:goes_live, _text} = reason} -> DraftLock.refuse(reason)
      done -> done
    end
  end

  # The draft was taken from the revision that was just replaced, so the two
  # are the rename's before and after.
  defp follow_renames(draft, pipeline) do
    PipelineTests.rename_steps(
      pipeline.tenant_id,
      pipeline.id,
      DraftMerge.renames(pipeline, draft.definition)
    )
  end

  defp destroy(draft, actor) do
    Ash.destroy(draft,
      actor: actor,
      tenant: draft.tenant_id,
      context: Pipelines.in_transaction_context()
    )
  end
end
