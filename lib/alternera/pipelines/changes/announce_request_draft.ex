defmodule Alternera.Pipelines.Changes.AnnounceRequestDraft do
  @moduledoc """
  Tells the tenant's open pages and editing sessions that a request's draft
  of a pipeline was taken, saved or discarded, once the write committed, on
  `RequestDraft.topic/1`:

    * `{:request_draft_changed, tenant_id, id, %{pipeline_id, intake_id, by}}`
    * `{:request_draft_deleted, tenant_id, id, %{pipeline_id, intake_id, by}}`,
      with `into_pipeline?: true` when it went because it was put into its
      pipeline (`put_into_pipeline/1`)

  `by` is a `Changes.Meta` (who, through what, and the process that wrote
  it); it is left out where the draft follows something else (`changed/1`).

  Never on a pipeline's own topic: nothing about the pipeline changed.

  A write inside a surrounding transaction (`Pipelines.in_transaction_context/0`)
  announces nothing: whoever runs the transaction does, once it committed.
  """
  use Ash.Resource.Change

  require Logger

  alias Alternera.Changes.Meta
  alias Alternera.Pipelines.RequestDraft

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_transaction(changeset, fn
      %{context: %{announce: :after_commit}}, {:ok, _draft} = result ->
        result

      changeset, {:ok, draft} ->
        broadcast(changeset.action_type, draft, %{by: by(changeset, draft, context)})
        {:ok, draft}

      _changeset, error ->
        error
    end)
  end

  defp by(changeset, draft, context) do
    meta = Meta.from_changeset(changeset, draft, actor: context.actor)
    %{meta | origin: meta.origin || self()}
  end

  @doc "Announces a draft whose request changed as one that was saved."
  @spec changed(RequestDraft.t()) :: :ok | {:error, term()}
  def changed(draft), do: broadcast(:update, draft)

  @doc "Announces a draft that is gone because its pipeline has it now."
  @spec put_into_pipeline(RequestDraft.t()) :: :ok | {:error, term()}
  def put_into_pipeline(draft), do: broadcast(:destroy, draft, %{into_pipeline?: true})

  defp broadcast(action_type, draft, more \\ %{}) do
    tag = if action_type == :destroy, do: :request_draft_deleted, else: :request_draft_changed
    meta = %{pipeline_id: to_string(draft.pipeline_id), intake_id: to_string(draft.intake_id)}
    message = {tag, draft.tenant_id, to_string(draft.id), Map.merge(meta, more)}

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
