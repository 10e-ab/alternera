defmodule AlterneraProxy.Accounts.Changes.RefreshSettingsCache do
  @moduledoc """
  Ash change that refreshes `AlterneraProxy.SettingsCache` after any
  create/update on a Tenant.

  Without this hook, attribute updates (e.g. `allowed_outbound_protocols`,
  `body_matching_enabled`, `body_transformations_enabled`) write to the database but the in-process
  ETS cache stays stale until the next periodic refresh — meaning
  `Streaming.PathSelector` (and every other consumer of `SettingsCache`)
  reads pre-update values for an unbounded window.

  Uses the synchronous cache update so that callers (system tests, API
  controllers, LiveView forms) observe a consistent cache immediately
  after their Ash action returns.

  Runs in an `after_transaction` hook (not `after_action`) so the cache
  refresh — which does a cross-process `GenServer.call` into `SettingsCache`
  and a DB read — happens *after* the write transaction commits. Under the
  SQL sandbox every process shares one connection, so refreshing inside the
  transaction deadlocks the create/update against `SettingsCache`'s read
  (~1s of DBConnection queue time per call). Running post-commit also keeps
  the write transaction short in production and reads committed data. This
  mirrors the `after_transaction` cache-invalidation pattern in
  `AlterneraProxy.Testing.Test`. The callback still runs before the Ash action
  returns, preserving the synchronous-freshness guarantee above.
  """

  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, tenant} = result ->
        refresh_cache(tenant)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  defp refresh_cache(tenant) do
    case GenServer.whereis(AlterneraProxy.SettingsCache.server_name()) do
      nil ->
        # Expected: this node isn't running the proxy supervision tree
        # (system-test bootstrap, mix tasks, codegen), or the cache is mid-restart.
        # The DB write is authoritative; the live proxy node reconciles via its
        # periodic :scheduled_refresh. Nothing to do here.
        :ok

      _pid ->
        try do
          AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
        catch
          kind, reason ->
            Logger.error(
              "[RefreshSettingsCache] cache refresh failed for tenant #{inspect(tenant.id)}: " <>
                "#{inspect(kind)} #{inspect(reason)}"
            )
        end
    end
  end
end
