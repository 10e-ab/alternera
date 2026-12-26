defmodule Alternera.Intakes.DraftUpToDate do
  @moduledoc """
  Brings a request's draft (`Pipelines.RequestDraft`) up to date with its
  pipeline, which was saved since the draft was taken: what the pipeline
  changed since is merged into the draft (`Editing.DraftMerge`), and the
  draft counts as taken from the pipeline's present revision. The pipeline
  is not touched. By `Intakes.Drafts.up_to_date/2` and
  `Intakes.Drafts.bring_up_to_date/2`.

  `preview/2` merges and writes nothing: what comes in, what the draft keeps
  and, where both changed the same thing, the choices to make. It is called
  again after each choice, since one can do away with another or bring one
  up. `run/2` merges once more under the locks (`Intakes.DraftLock`) and
  writes the result only when the draft and the pipeline are still those of
  the preview: the choices were made against them. In that transaction:

    1. the pipeline's revision is pinned (`Pipelines.Revisions.pin/2`), as
       when a draft is taken;
    2. the definition and `base_revision` are written by one action,
       `:bring_up_to_date`, as the actor, with the checks of any save of the
       draft;
    3. the tests of the request's drafts follow the steps that have another
       id in the draft now (`Editing.DraftMerge.moved_ids/4`).

  The draft is announced as saved after the commit, so an editor open on it
  shows the new content (`Editing.Session` follows a stored document with
  nothing unsaved in it).

  The exchange the pipeline is connected to is always the pipeline's: it is
  no part of the definition, and no revision holds it reliably.
  """

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.DraftMerge
  alias Alternera.Intakes.DraftLock
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Changes.AnnounceRequestDraft
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.Revisions
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @exchange "source_exchange_id"

  @type picks :: %{String.t() => DraftMerge.pick()}

  @typedoc """
  What bringing `draft` up to date with the pipeline's `revision` does:
  `ready?` once every choice in `conflicts` is made, `incoming` what changes
  in the draft, `kept` what the draft still changes of the pipeline
  (`Editing.DraftDiff` items, those of a choice still open left out), and the
  merge's `notes` and `renumbered`. `picks` are those that decided
  something.
  """
  @type preview :: %{
          draft: RequestDraft.t(),
          revision: pos_integer(),
          ready?: boolean(),
          picks: picks(),
          conflicts: [DraftMerge.conflict()],
          incoming: [DraftDiff.item()],
          kept: [DraftDiff.item()],
          notes: [DraftMerge.note()],
          renumbered: %{String.t() => String.t()}
        }

  @type refusal ::
          DraftLock.refusal()
          | :up_to_date
          | :pipeline_changed
          | :choices_open
          | :start_unreadable
          | {:duplicate_ids, :base | :theirs | :mine, [String.t()]}

  @doc "What bringing `draft` up to date would do, with `picks` for what both changed."
  @spec preview(RequestDraft.t(), picks()) :: {:ok, preview()} | {:error, refusal() | term()}
  def preview(%RequestDraft{} = draft, picks \\ %{}) do
    result =
      with {:ok, pipeline} <- pipeline(draft),
           :ok <- behind(draft, pipeline),
           {:ok, versions} <- versions(draft, pipeline),
           {state, merged} when state in [:ok, :conflicts] <- merge(versions, picks) do
        {:ok, shown(draft, pipeline, versions, merged, picks, state == :ok)}
      end

    with {:error, error} <- result, do: refused(draft, error)
  end

  @doc """
  Writes what `preview` showed, as `actor`. Refused when the draft or the
  pipeline was saved since, or a choice is open.
  """
  @spec run(preview(), term()) :: {:ok, RequestDraft.t()} | {:error, refusal() | term()}
  def run(%{draft: draft, revision: revision, picks: picks}, actor) do
    case Ash.transact([Pipeline, RequestDraft, PipelineTest, Draft], fn ->
           write(draft, revision, picks, actor)
         end) do
      {:ok, saved} ->
        AnnounceRequestDraft.changed(saved)
        {:ok, saved}

      {:error, error} ->
        refused(draft, error)
    end
  end

  defp refused(draft, error) do
    reason = DraftLock.reason(error)

    Logger.warning(
      "Requests: draft #{draft.id} was not brought up to date with pipeline " <>
        "#{draft.pipeline_id}: #{inspect(reason)}"
    )

    {:error, reason}
  end

  # Bare on success: `Ash.transact/3` wraps it in `:ok` itself, and rolls
  # back on an error tuple.
  defp write(read, revision, picks, actor) do
    with {:ok, draft, pipeline} <- DraftLock.take(read),
         :ok <- same_revision(pipeline, revision),
         :ok <- behind(draft, pipeline),
         {:ok, versions} <- versions(draft, pipeline),
         {:ok, merged} <- decided(merge(versions, picks)),
         :ok <- Revisions.pin(draft.tenant_id, %{to_string(pipeline.id) => pipeline.revision}),
         {:ok, saved} <- update(draft, pipeline, merged, actor),
         :ok <- follow_ids(draft, versions, merged) do
      saved
    end
  end

  defp update(draft, pipeline, merged, actor) do
    Ash.update(
      draft,
      %{definition: merged.definition, base_revision: pipeline.revision},
      action: :bring_up_to_date,
      actor: actor,
      tenant: draft.tenant_id,
      context: Pipelines.in_transaction_context()
    )
  end

  defp follow_ids(draft, versions, merged) do
    PipelineTests.rename_steps(
      draft.tenant_id,
      draft.pipeline_id,
      moved_ids(versions, merged),
      draft.id
    )
  end

  # As the system: the caller read the draft as its viewer.
  defp pipeline(draft) do
    case Ash.get(Pipeline, draft.pipeline_id,
           tenant: draft.tenant_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} -> DraftLock.refuse(:pipeline_gone)
      other -> other
    end
  end

  defp behind(draft, pipeline),
    do: if(RequestDraft.behind(draft, pipeline) > 0, do: :ok, else: DraftLock.refuse(:up_to_date))

  defp same_revision(%{revision: revision}, revision), do: :ok
  defp same_revision(_pipeline, _revision), do: DraftLock.refuse(:pipeline_changed)

  defp versions(draft, pipeline) do
    id = to_string(draft.pipeline_id)

    case Revisions.fetch_whole(draft.tenant_id, id, draft.base_revision) do
      {:ok, base, _saved_at} ->
        exchange = pipeline.source_exchange_id

        {:ok,
         %{
           base: %{base | source_exchange_id: exchange},
           theirs: pipeline,
           mine: Map.put(draft.definition, @exchange, exchange)
         }}

      {:error, error} ->
        Logger.error(
          "Requests: revision #{draft.base_revision} of pipeline #{id}, which draft " <>
            "#{draft.id} was taken from, was not read: #{inspect(error)}"
        )

        DraftLock.refuse(:start_unreadable)
    end
  end

  defp merge(%{base: base, theirs: theirs, mine: mine}, picks) do
    with {:error, twice} <- DraftMerge.merge(base, theirs, mine, picks),
         do: DraftLock.refuse(twice)
  end

  defp decided({:conflicts, _merged}), do: DraftLock.refuse(:choices_open)
  defp decided(other), do: other

  defp moved_ids(%{base: base, theirs: theirs, mine: mine}, merged),
    do: DraftMerge.moved_ids(base, theirs, mine, merged)

  # ── what the preview shows ──────────────────────────────────────────────

  defp shown(draft, pipeline, versions, merged, picks, ready?) do
    open = Enum.filter(merged.conflicts, &is_nil(&1.pick))
    diff = &(&1 |> diff(merged.definition, &2) |> Enum.reject(fn item -> open?(item, open) end))

    %{
      draft: draft,
      revision: pipeline.revision,
      ready?: ready?,
      picks: Map.drop(picks, merged.unused),
      conflicts: merged.conflicts,
      incoming: diff.(versions.mine, moved_ids(versions, merged)),
      kept: diff.(pipeline, DraftMerge.renames(pipeline, merged.definition)),
      notes: merged.notes,
      renumbered: merged.renumbered
    }
  end

  defp diff(from, to, renames),
    do: DraftDiff.diff(Document.from_stored(from), Document.from_stored(to), renames)

  defp open?(%{node: node, field: field}, open) do
    Enum.any?(open, fn conflict ->
      case node do
        "meta" -> conflict.kind in [:setting, :parameter, :context] and about?(conflict, field)
        "labels" -> conflict.kind == :label and conflict.name == field
        "match" -> conflict.kind == :match
        id -> id == conflict.name or id in conflict.inside
      end
    end)
  end

  # The diff takes the parameters, and the context, as one item each.
  defp about?(%{kind: :parameter}, field), do: field == "parameters"
  defp about?(%{kind: :context}, field), do: field == "context"
  defp about?(%{name: name}, field), do: name == field
end
