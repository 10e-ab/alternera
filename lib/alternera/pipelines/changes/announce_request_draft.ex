defmodule Alternera.Pipelines.Changes.AnnounceRequestDraft do
  @moduledoc """
  Tells the tenant's open pages and editing sessions that a request's draft
  of a pipeline was taken, saved or discarded, once the write committed, on
  `RequestDraft.topic/1`:

    * `{:request_draft_changed, tenant_id, id, %{pipeline_id, intake_id}}`
    * `{:request_draft_deleted, tenant_id, id, %{pipeline_id, intake_id}}`

  Never on a pipeline's own topic: nothing about the pipeline changed.
  """
  use Ash.Resource.Change

  require Logger

  alias Alternera.Pipelines.RequestDraft

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, draft} ->
        broadcast(changeset.action_type, draft)
        {:ok, draft}

      _changeset, error ->
        error
    end)
  end

  @doc "Announces a draft whose request changed as one that was saved."
  @spec changed(RequestDraft.t()) :: :ok | {:error, term()}
  def changed(draft), do: broadcast(:update, draft)

  defp broadcast(action_type, draft) do
    tag = if action_type == :destroy, do: :request_draft_deleted, else: :request_draft_changed
    meta = %{pipeline_id: to_string(draft.pipeline_id), intake_id: to_string(draft.intake_id)}
    message = {tag, draft.tenant_id, to_string(draft.id), meta}

    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           RequestDraft.topic(draft.tenant_id),
           message
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Request draft #{draft.id}: #{tag} not broadcast: #{inspect(error)}")
    end
  end
end
