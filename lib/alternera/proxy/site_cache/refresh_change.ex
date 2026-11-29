defmodule Alternera.Proxy.SiteCache.RefreshChange do
  @moduledoc """
  Shared Ash change that refreshes `Alternera.Proxy.SiteCache`
  after a successful write to any resource that feeds the vhost table
  (`ReverseSite` CRUD/enable/disable, `ServerCertificate` update/destroy,
  Tenant `:update_reverse_proxy`).

  Runs in an `after_transaction` hook (not `after_action`) so the reload
  happens after the write commits — the SiteCache loader reads from
  another process, and refreshing mid-transaction would read uncommitted
  data (mirrors `Alternera.Pipelines.Changes.ClearCacheAfterChange`).
  The hook still runs before the Ash action returns, satisfying the
  local-node cache-coherence contract
  (specs/026-reverse-proxy-support/contracts/reverse_sites_api.md).

  Guarded by `Process.whereis/1`: when the SiteCache GenServer is not
  running (reverse proxy disabled, forward-only deployments, most tests)
  the write proceeds untouched. `ServerCertificate` writes additionally
  invalidate that certificate's cached `:ssl` options — that part is
  plain ETS and runs even without the GenServer.
  """

  use Ash.Resource.Change
  require Logger

  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Proxy.SiteCache

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        maybe_invalidate_cert(record)
        maybe_forget_environment(record)
        maybe_refresh(changeset, record)
        result

      _changeset, result ->
        result
    end)
  end

  defp maybe_invalidate_cert(%Alternera.SSL.ServerCertificate{id: cert_id}) do
    SiteCache.invalidate_cert(cert_id)
  end

  defp maybe_invalidate_cert(_record), do: :ok

  # A site's environment is cached apart from the vhost table, per site.
  defp maybe_forget_environment(%ReverseSite{id: site_id}),
    do: RequestEnvironment.forget_site(site_id)

  defp maybe_forget_environment(_record), do: :ok

  defp maybe_refresh(changeset, record) do
    if Process.whereis(SiteCache) do
      case SiteCache.refresh() do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "[Proxy.SiteCache] Refresh after #{inspect(record.__struct__)} #{changeset.action.name} failed: #{inspect(reason)}"
          )
      end
    else
      :ok
    end
  end
end
