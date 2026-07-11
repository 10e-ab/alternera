defmodule ReactiveProxy.Accounts.Changes.RefreshSettingsCache do
  @moduledoc """
  Ash change that refreshes `ReactiveProxy.SettingsCache` after any
  create/update on a Tenant.

  Without this hook, attribute updates (e.g. `allowed_outbound_protocols`,
  `body_inspection_required`) write to the database but the in-process
  ETS cache stays stale until the next periodic refresh — meaning
  `Streaming.PathSelector` (and every other consumer of `SettingsCache`)
  reads pre-update values for an unbounded window.

  Uses the synchronous cache update so that callers (system tests, API
  controllers, LiveView forms) observe a consistent cache immediately
  after their Ash action returns.
  """

  use Ash.Resource.Change

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, tenant ->
      case GenServer.whereis(ReactiveProxy.SettingsCache.server_name()) do
        nil ->
          # Expected: this node isn't running the proxy supervision tree
          # (system-test bootstrap, mix tasks, codegen), or the cache is mid-restart.
          # The DB write is authoritative; the live proxy node reconciles via its
          # periodic :scheduled_refresh. Nothing to do here.
          :ok

        _pid ->
          try do
            ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
          catch
            kind, reason ->
              Logger.error(
                "[RefreshSettingsCache] cache refresh failed for tenant #{inspect(tenant.id)}: " <>
                  "#{inspect(kind)} #{inspect(reason)}"
              )
          end
      end

      {:ok, tenant}
    end)
  end
end
