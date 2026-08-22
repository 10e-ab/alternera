defmodule ReactiveProxy.Accounts.Changes.RefreshAuthCachesOnDisabledChange do
  @moduledoc """
  Ash change that propagates a flip of `Tenant.disabled` into the proxy's
  per-node auth caches, so disabling a tenant refuses its traffic on the next
  request instead of after each cache's TTL:

    * `Proxy.Authenticator.invalidate_tenant_cache/1` — drops the tenant's
      IP-auth and basic-auth entries and reloads its IP rows from the
      committed state (empty when disabling, restored when re-enabling).
    * `SSL.ProxyClientCertStore.refresh/0` — full reload; a disabled
      tenant's client certificates stop matching at the TLS handshake.
    * `ReverseProxy.SiteCache.refresh/0` — the tenant's reverse sites drop
      out of the vhost table (guarded like `SiteCache.RefreshChange`: a
      forward-only deployment has no SiteCache process).

  Runs only when the flag actually changed — routine tenant-settings writes
  must not trigger cache reloads. `after_transaction` so every reload reads
  committed data. Node-local like the sibling cache hooks on this resource;
  remote nodes converge via the basic-auth per-request DB re-check
  (immediate) and each cache's TTL/periodic reload.
  """

  use Ash.Resource.Change

  require Logger

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.ReverseProxy.SiteCache
  alias ReactiveProxy.SSL.ProxyClientCertStore

  # Contributes only an after_transaction hook, so it is safe on atomic
  # actions (mirrors ReactiveProxy.SSL.Changes.RefreshProxyClientCertStore).
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, tenant} = result ->
        if changeset.data.disabled != tenant.disabled do
          refresh_caches(tenant)
        end

        result

      _changeset, result ->
        result
    end)
  end

  defp refresh_caches(tenant) do
    Authenticator.invalidate_tenant_cache(tenant.id)
    ProxyClientCertStore.refresh()

    if Process.whereis(SiteCache) do
      case SiteCache.refresh() do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "[RefreshAuthCachesOnDisabledChange] SiteCache refresh after tenant " <>
              "#{tenant.id} disabled=#{tenant.disabled} failed: #{inspect(reason)}"
          )
      end
    end

    :ok
  end
end
