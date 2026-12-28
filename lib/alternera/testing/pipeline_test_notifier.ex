defmodule Alternera.Testing.PipelineTestNotifier do
  @moduledoc """
  Announces that a pipeline test was written, changed or deleted, once it is
  committed, on `topic/1`:

      {:pipeline_test_changed, tenant_id, test_id,
       %{pipeline_id: id, request_draft_id: id | nil, meta: %Changes.Meta{}}}

  A topic of its own: `"pipeline_tests:<tenant_id>"` carries runs.
  """

  use Ash.Notifier

  require Logger

  alias Alternera.Changes.Meta

  @doc "The topic of the tenant's changed pipeline tests."
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "pipeline_test_changes:#{tenant_id}"

  @impl true
  def notify(%{resource: Alternera.Testing.PipelineTest, data: test} = notification) do
    meta = Meta.from_changeset(notification.changeset, test, actor: notification.actor)

    about = %{
      pipeline_id: test.pipeline_id,
      request_draft_id: test.request_draft_id,
      meta: %{meta | origin: meta.origin || notification.from}
    }

    message = {:pipeline_test_changed, test.tenant_id, test.id, about}

    case Phoenix.PubSub.broadcast(Alternera.PubSub, topic(test.tenant_id), message) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Pipeline test #{test.id}: a change was not broadcast: #{inspect(error)}")
    end
  end

  # Its version rows (AshPaperTrail), which inherit nothing to announce.
  def notify(_notification), do: :ok
end
