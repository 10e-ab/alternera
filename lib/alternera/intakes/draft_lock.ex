defmodule Alternera.Intakes.DraftLock do
  @moduledoc """
  A request's draft (`Pipelines.RequestDraft`) and its pipeline, locked for a
  write that depends on both: `Intakes.DraftIntoPipeline` and
  `Intakes.DraftUpToDate`. Always in this order, so that two of them never
  wait for each other: the request (`Changes.RequestOpen.lock/2`), the
  draft, what an editing session holds of it, the pipeline. Each is read
  again under its lock, and `take/1` refuses on what is stored then.
  """

  require Ash.Query

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.DraftDiff
  alias Alternera.Intakes.Changes.RequestOpen
  alias Alternera.Intakes.Errors.DraftRefused
  alias Alternera.Intakes.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.SystemActor

  @type refusal ::
          :request_closed | :draft_gone | :draft_changed | :unsaved_changes | :pipeline_gone

  @doc """
  The draft and its pipeline as stored now, locked until the caller's
  transaction ends. `read` is the draft as the caller read it: one saved
  since is refused.
  """
  @spec take(RequestDraft.t()) :: {:ok, RequestDraft.t(), Pipeline.t()} | {:error, term()}
  def take(%RequestDraft{} = read) do
    with :ok <- request_open(read),
         {:ok, draft} <- locked(RequestDraft, read.id, read.tenant_id, :draft_gone),
         :ok <- as_read(draft, read),
         :ok <- nothing_unsaved(draft),
         {:ok, pipeline} <- locked(Pipeline, draft.pipeline_id, draft.tenant_id, :pipeline_gone),
         do: {:ok, draft, pipeline}
  end

  @doc "A refusal as an error a transaction rolls back on; `reason/1` reads it back."
  @spec refuse(term()) :: {:error, Exception.t()}
  def refuse(reason), do: {:error, DraftRefused.exception(reason: reason)}

  @doc "The reason of a refusal, also from inside the error Ash wraps it in; any other error as it is."
  @spec reason(term()) :: term()
  def reason(%DraftRefused{reason: reason}), do: reason

  def reason(%{errors: [_ | _] = errors} = error) do
    case Enum.find(errors, &is_struct(&1, DraftRefused)) do
      %DraftRefused{reason: reason} -> reason
      nil -> error
    end
  end

  def reason(error), do: error

  defp request_open(%{intake_id: id, tenant_id: tenant_id}) do
    case RequestOpen.lock(id, tenant_id) do
      {:ok, status} -> if status in Flow.open(), do: :ok, else: refuse(:request_closed)
      {:error, error} -> {:error, error}
    end
  end

  # As the system: who may write is decided by the writes themselves.
  defp locked(resource, id, tenant_id, gone) do
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, nil} -> refuse(gone)
      other -> other
    end
  end

  defp as_read(%{updated_at: now}, %{updated_at: read}),
    do: if(DateTime.compare(now, read) == :eq, do: :ok, else: refuse(:draft_changed))

  # What an editing session holds unsaved would be lost, or be left on a
  # draft it was not made on. Locked, so that no edit is written before the
  # transaction ends.
  defp nothing_unsaved(%{id: id, tenant_id: tenant_id} = draft) do
    Draft
    |> Ash.Query.for_read(
      :by_key,
      %{kind: :request_draft, document_id: to_string(id)},
      actor: SystemActor.new(),
      tenant: tenant_id
    )
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one()
    |> case do
      {:ok, %{dirty: true} = editing} -> undone(editing, draft)
      {:ok, _saved_or_none} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # `dirty` stays set once anyone wrote, also when the edits put the draft
  # back as it was: the editor then says there is nothing unsaved, by this
  # same diff (`Editing.Session`). Set right here, or a session started later
  # takes the old content for unsaved changes to what is written now.
  defp undone(editing, draft) do
    stored = Document.from_stored(draft.definition)

    if DraftDiff.diff(stored, Map.merge(stored, editing.document), editing.log || []) == [],
      do: discard(editing, stored, draft),
      else: refuse(:unsaved_changes)
  end

  defp discard(editing, stored, draft) do
    editing
    |> Ash.Changeset.for_update(
      :rebase,
      %{
        base_rev: editing.rev,
        document: stored,
        base_updated_at: draft.updated_at,
        base_version_id: editing.base_version_id,
        entry: %{
          "at" => DateTime.to_iso8601(DateTime.utc_now()),
          "by" => nil,
          "type" => "discard",
          "rev" => editing.rev + 1
        },
        last_editor: editing.last_editor
      },
      actor: SystemActor.new(),
      tenant: draft.tenant_id
    )
    |> Ash.update()
    |> case do
      {:ok, _editing} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
