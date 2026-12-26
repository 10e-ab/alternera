defmodule Alternera.Editing.Kinds.RequestDraft do
  @moduledoc """
  A request's draft of a pipeline in an editing session (`Editing.Kind`).
  The document is the pipeline's, and so are its diff and its save check,
  made against the pipeline as it is saved now; a save writes the draft's
  row (`Pipelines.RequestDraft`) and nothing of the pipeline. Its messages
  are the draft's own (`Pipelines.Changes.AnnounceRequestDraft`), so a save
  of the pipeline never disturbs a draft that is open.

  A draft is never created here: `Intakes.Drafts.take/3` does that, so its
  document always has a stored record.
  """

  @behaviour Alternera.Editing.Kind

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.DraftDiff
  alias Alternera.Editing.Kinds
  alias Alternera.Editing.RequestDraftDocument
  alias Alternera.Pipelines.Errors.StaleRequestDraft
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.RequestDraft

  @impl true
  def resource, do: RequestDraft

  @impl true
  def version_resource, do: nil

  @impl true
  def last_save(%RequestDraft{} = draft) do
    %{
      version_id: nil,
      at: draft.saved_at || draft.taken_at,
      by: draft.saved_by_name || "someone",
      by_user_id: draft.saved_by_id
    }
  end

  @impl true
  def document, do: RequestDraftDocument

  @impl true
  def draft_diff(base, draft, log), do: DraftDiff.diff(base, draft, log)

  @impl true
  def validate(document, stored, tenant_id) do
    case pipeline(stored, tenant_id) do
      {:ok, pipeline} -> Kinds.Pipeline.validate(document, pipeline, tenant_id)
      # Logged; the save itself reads it again and says so.
      :error -> %{}
    end
  end

  @impl true
  def update_attrs(document, _base), do: %{definition: definition(document)}

  @doc "What a draft row stores of `document`: its stored shape with string keys."
  @spec definition(Document.t()) :: map()
  def definition(document),
    do: document |> Document.to_stored() |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  # The action makes the pipeline's checks (`Changes.ValidateRequestDraft`).
  @impl true
  def refuse_save(_document, _stored, _tenant_id), do: :ok

  @impl true
  def stale?(%StaleRequestDraft{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false

  @impl true
  def topic(tenant_id), do: RequestDraft.topic(tenant_id)

  @impl true
  def outside({:request_draft_changed, tenant_id, id, _meta}, tenant_id, id) when is_binary(id),
    do: :changed

  def outside({:request_draft_deleted, tenant_id, id, _meta}, tenant_id, id) when is_binary(id),
    do: :deleted

  def outside(_message, _tenant_id, _id), do: :other

  @impl true
  def noun, do: "request's draft"

  # A step renamed in the draft takes the request's tests along; the
  # pipeline's tests still test the pipeline, whose step has its old id.
  @impl true
  def saved(%RequestDraft{} = before, %RequestDraft{} = saved, log) do
    Kinds.Pipeline.rename_in_tests(before.definition, log,
      tenant_id: saved.tenant_id,
      pipeline_id: saved.pipeline_id,
      request_draft_id: saved.id
    )
  end

  defp pipeline(%RequestDraft{pipeline_id: id}, tenant_id) do
    case Ash.get(Pipeline, id, tenant: tenant_id, authorize?: false) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error("Request draft of pipeline #{id}: pipeline not read: #{inspect(error)}")
        :error
    end
  end
end
