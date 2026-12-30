defmodule Alternera.Pipelines.Changes.ClearCacheAfterChange do
  @moduledoc """
  Clears the pipeline cache for a tenant after any pipeline change.
  This ensures that updates to pipelines take effect immediately.

  Runs in an `after_transaction` hook (not `after_action`) so the post-write
  side effect — a `PubSub` broadcast — happens *after* the write commits.
  Broadcasting inside the transaction risks a subscriber (or a concurrent
  reader) acting on the change before it is durable. This mirrors the
  `after_transaction` cache-invalidation pattern in
  `Alternera.Testing.Test`. The callback still runs before the Ash action
  returns, so callers observe the cleared cache immediately.

  Two broadcasts: `{event, tenant_id, node()}` on the installation-wide
  `"pipelines:changes"` for `Pipelines.Engine` on every node, and on the
  tenant's `"pipelines:<tenant_id>"` for the Pipelines page and the editing
  sessions (spec 061):

    * `{:pipeline_changed, tenant_id, pipeline_id, meta}` after a create or update
    * `{:pipelines_deleted, tenant_id, [pipeline_id], meta}` after a destroy

  `meta` is a `Alternera.Changes.Meta`. A failed tenant broadcast is
  logged and never fails the write.

  A write made inside a surrounding transaction (a save that updates other
  pipelines with it, `Editing.Session.commit/3`'s `with:`) would run this
  hook before that transaction commits: a reader told of the change could
  read the old row back into the cache, and a rollback would leave the
  change announced. Such a write sets `announce: :after_commit` in its
  changeset's context; the hook then does nothing, and whoever runs the
  transaction calls `committed/3` once it has committed.
  """

  use Ash.Resource.Change
  require Logger

  alias Alternera.Changes.Meta
  alias Alternera.Pipelines

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_transaction(changeset, fn
      %{context: %{announce: :after_commit}}, {:ok, _record} = result ->
        result

      changeset, {:ok, record} = result ->
        clear_cache(changeset, record, context)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  @doc """
  Clears the tenant's pipelines on every node, and tells its open pages,
  for a change that went past the actions: what a release or the tenant's
  release control moved, or a write to a reverse site
  (`ClearCacheAfterSiteChange`, `reason` `:reverse_site_changed`),
  whose hostnames the tenant's API access table holds. Call it after the
  commit. `reason` is the clear's, for its telemetry event.
  """
  @spec announce(String.t(), atom()) :: :ok
  def announce(tenant_id, reason \\ :pipeline_released) when is_binary(tenant_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "pipelines:changes",
      {:pipeline_changed, tenant_id, node()}
    )

    Pipelines.Cache.clear(tenant_id, reason)

    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           "pipelines:#{tenant_id}",
           {:pipelines_released, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to broadcast a release of tenant #{tenant_id}: #{inspect(error)}")
    end

    :ok
  rescue
    ArgumentError ->
      Logger.debug("ETS table not found, skipping ETS cache clear")
      :ok
  end

  @doc """
  What the hook does, for a write whose changeset deferred it
  (`announce: :after_commit`), once the surrounding transaction committed:
  the caches cleared and the change broadcast, by `actor`.
  """
  @spec committed(Ash.Changeset.t(), struct(), term()) :: :ok
  def committed(changeset, record, actor) do
    clear_cache(changeset, record, %{actor: actor})
    :ok
  end

  defp clear_cache(changeset, record, context) do
    tenant_id = record.tenant_id

    if tenant_id do
      Logger.info(
        "Clearing pipeline cache for tenant #{tenant_id} after #{changeset.action.name} (pipeline: #{record.name})"
      )

      event_type =
        case changeset.action.name do
          :destroy -> :pipelines_deleted
          _ -> :pipeline_changed
        end

      # The other nodes' caches first, so they are told whatever the local
      # clear below does: `Pipelines.Engine` on every node receives this and
      # clears its own cache, except on the node named here, which does it
      # itself next.
      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "pipelines:changes",
        {event_type, tenant_id, node()}
      )

      # This node's cache, synchronously, so the caller observes the cleared
      # cache when the action returns. One clear: it used to run three
      # times per write (here, through an engine cast and again when the
      # engine received the broadcast above), each a scan of the whole
      # `:pipelines_cache` table under its write lock.
      try do
        Pipelines.Cache.clear(tenant_id, event_type)
      rescue
        ArgumentError ->
          # The table does not exist (a write before the application started
          # the cache); nothing to clear.
          Logger.debug("ETS table not found, skipping ETS cache clear")
          :ok
      end

      # The tenant's own topic carries the same event for the pipelines page
      # and the editing sessions, with the pipeline's id and who wrote it from
      # where (`Changes.Meta`). A page subscribed to the global topic above
      # received every write of every tenant only to discard it, so a
      # 1,000-pipeline import in one tenant reached every open pipelines page in
      # the installation 1,000 times.
      broadcast_to_tenant(changeset, record, event_type, context)
    end
  end

  defp broadcast_to_tenant(changeset, record, event_type, context) do
    meta = Meta.from_changeset(changeset, record, actor: context.actor)

    message =
      case event_type do
        :pipelines_deleted -> {:pipelines_deleted, record.tenant_id, [record.id], meta}
        :pipeline_changed -> {:pipeline_changed, record.tenant_id, record.id, meta}
      end

    case Phoenix.PubSub.broadcast(Alternera.PubSub, "pipelines:#{record.tenant_id}", message) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to broadcast a change of pipeline #{record.id}: #{inspect(error)}")
    end
  end
end
