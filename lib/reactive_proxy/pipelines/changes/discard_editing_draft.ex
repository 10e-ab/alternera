defmodule ReactiveProxy.Pipelines.Changes.DiscardEditingDraft do
  @moduledoc """
  Once a pipeline is destroyed, its live-editing draft
  (`Editing.Draft`, kind `:pipeline`, document id the pipeline's id) goes
  with it. A pipeline without a draft is the usual case; a failure to remove
  one is logged and does not fail the destroy.
  """
  use Ash.Resource.Change

  require Logger

  alias ReactiveProxy.Editing.Draft
  alias ReactiveProxy.SystemActor

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, pipeline ->
      discard(pipeline)
      {:ok, pipeline}
    end)
  end

  defp discard(pipeline) do
    opts = [actor: SystemActor.new(), tenant: pipeline.tenant_id]
    document_id = to_string(pipeline.id)

    case Draft
         |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: document_id}, opts)
         |> Ash.read_one() do
      {:ok, nil} ->
        :ok

      {:ok, draft} ->
        case Ash.destroy(draft, opts) do
          :ok ->
            :ok

          {:error, error} ->
            Logger.error(
              "Could not delete the editing draft of pipeline #{document_id}: #{inspect(error)}"
            )
        end

      {:error, error} ->
        Logger.error(
          "Could not read the editing draft of pipeline #{document_id}: #{inspect(error)}"
        )
    end
  end
end
