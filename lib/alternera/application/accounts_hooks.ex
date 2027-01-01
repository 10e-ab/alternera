defmodule Alternera.Application.AccountsHooks do
  @moduledoc """
  The implementation of `Alternera.Accounts.Hooks`: what each part above
  the Kernel does when a tenant, a client or a membership changes.

  It sits in the composition root because it names all those parts, and
  because the order below crosses them. The deletion steps run Kernel, Proxy,
  Kernel, Pipelines, Testing, SSL, ReverseProxy, SSL, so a list per part could
  not keep it. A list in code rather than in config is one the compiler checks:
  a step named in config that had been renamed would only log a failure after
  a tenant was gone, and leave its cache behind.

  ## Order and failure handling

    * Deleted: `TenantDeletion.finalize/3` runs after commit, in the order
      partitions, files, these steps, Oban jobs. It runs each step under its
      own guard, which logs a raise or an exit under the step's label and goes
      on to the next, so one dead cache evicts all the others.
    * Disable flag flipped: runs from `after_transaction`, only when the flag
      changed, with no guard, so a raise reaches the caller of a write that has
      already committed. A forward-only deployment has no `SiteCache` process,
      and a failed refresh is logged and does not stop the next call. Closing
      connections comes last and on disable only, so a client that reconnects
      at once is refused.
    * Enabling: runs from `before_transaction`, so the partitions are there
      before the first request; a failure is logged and the tenant is enabled.
    * Client changed: runs from `after_transaction`, so a request racing
      the write cannot put the old decision back. An update or a removal
      then closes the connections the client signed in to before, on
      every node.
    * Membership changed: runs from `after_action`, inside the transaction.
    * Tenant created: runs from `after_transaction`, once the tenant is
      committed; a failure is logged and the tenant stays.
  """

  @behaviour Alternera.Accounts.Hooks

  require Logger

  alias Alternera.Accounts.TenantCache
  alias Alternera.Assistant.Access
  alias Alternera.MaskedSearch
  alias Alternera.Pipelines.Cache, as: PipelinesCache
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Pipelines.Runtime, as: PipelinesRuntime
  alias Alternera.Pipelines.Store
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SiteCache
  alias Alternera.RateLimiting.RateLimitManager
  alias Alternera.SettingsCache
  alias Alternera.SSL.CertificateManager
  alias Alternera.SSL.ClientIdentityStore
  alias Alternera.SSL.ProxyClientCertStore
  alias Alternera.SSL.TenantCaProvisioner
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.Environment
  alias Alternera.Testing.TestsRuntime
  alias Alternera.Testing.TestsStorage
  alias Alternera.Workers.PartitionMaintenanceWorker

  @impl true
  def tenant_deleted_steps(tenant_id, client_ids) do
    [
      {"settings cache", fn -> SettingsCache.invalidate_tenant_sync(tenant_id) end},
      {"tenant cache", fn -> TenantCache.invalidate(tenant_id) end},
      {"proxy auth cache",
       fn -> Enum.each(client_ids, &Authenticator.invalidate_client_cache/1) end},
      {"sign-in copy", fn -> SignInCopy.changed({:deleted_tenant, tenant_id}) end},
      {"rate limits", fn -> RateLimitManager.reset_tenant_all(tenant_id) end},
      {"rule evaluator",
       fn ->
         Evaluator.invalidate_eval_mode_cache(tenant_id)
         Evaluator.invalidate_host_pipelines_cache(tenant_id)
         Evaluator.invalidate_host_no_match_cache(tenant_id)
       end},
      {"pipelines cache", fn -> PipelinesCache.forget_tenant(tenant_id) end},
      {"other nodes' pipelines", fn -> Engine.announce_tenant_deleted(tenant_id) end},
      {"pipeline store", fn -> Store.drop_tenant(tenant_id) end},
      {"rules runtime", fn -> PipelinesRuntime.unload_module(tenant_id) end},
      {"tests runtime", fn -> TestsRuntime.unload_module(tenant_id) end},
      {"tests storage", fn -> TestsStorage.invalidate_cache(tenant_id) end},
      {"client identities", fn -> ClientIdentityStore.refresh_tenant(tenant_id) end},
      {"proxy client certs", fn -> ProxyClientCertStore.refresh() end},
      {"site cache", fn -> SiteCache.refresh() end},
      {"certificate cache", fn -> CertificateManager.clear_cache() end}
    ]
  end

  @impl true
  def tenant_disabled_changed(tenant) do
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

    if tenant.disabled, do: ConnectionTracker.close_tenant(tenant.id)

    :ok
  end

  @impl true
  def tenant_enabling(tenant_id) do
    case PartitionMaintenanceWorker.maintain_tenant(tenant_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Could not create every partition of tenant #{tenant_id} before enabling it; the " <>
            "next partition maintenance will: #{inspect(reason)}"
        )
    end
  end

  @impl true
  defdelegate provision_default_ca(tenant_id, tenant_name), to: TenantCaProvisioner

  @impl true
  def client_changed(client_id),
    do: Authenticator.invalidate_client_cache(client_id)

  # Every connected node is told, as `Accounts.ApiKeyCache.invalidate_user/1`
  # tells them: a cast, since the write does not wait on them. A node that
  # runs no proxy has no tracker tables and closes nothing.
  #
  # A write made inside a surrounding transaction runs its
  # `after_transaction` hook before that transaction commits, so a client
  # closed now can come back and sign in on the row as it still stands.
  # Such a write closes a second time, `@close_again_ms` later, when the
  # transaction has committed or rolled back.
  @close_again_ms 5_000

  @impl true
  def client_access_changed(client_id) do
    close_client_connections(client_id)

    if Alternera.Repo.in_transaction?() do
      case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
             Process.sleep(@close_again_ms)
             close_client_connections(client_id)
           end) do
        {:ok, _pid} ->
          :ok

        other ->
          Logger.error(
            "[AccountsHooks] could not schedule the second close of client #{client_id}'s " <>
              "connections after its transaction: #{inspect(other)}"
          )
      end
    end

    :ok
  end

  defp close_client_connections(client_id) do
    :erpc.multicast(Node.list(), ConnectionTracker, :close_client_connections, [client_id])
    ConnectionTracker.close_client_connections(client_id)
  end

  @impl true
  def trusted_issuer_changed(issuer_id), do: JwtSignIn.forget_issuer(issuer_id)

  @impl true
  def auth_profile_in_tenant?(nil, _profile_id), do: false

  def auth_profile_in_tenant?(tenant_id, profile_id) do
    case Ash.get(AuthProfile, profile_id,
           tenant: tenant_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %AuthProfile{}} ->
        true

      {:ok, nil} ->
        false

      {:error, error} ->
        Logger.error(
          "Could not read auth profile #{inspect(profile_id)} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        false
    end
  end

  @impl true
  def membership_changed(user_id) do
    Access.forget(user_id)
    SignInCopy.changed({:user, user_id})
  end

  @impl true
  def user_access_changed(user_id), do: SignInCopy.changed({:user, user_id})

  @impl true
  def user_sessions_changed(user_id), do: SignInCopy.changed({:sessions, user_id})

  # Saved always (a failure is logged there, and the tenant stands without
  # it). The conventions are off in the test environment
  # (`:seed_default_conventions`), where a fixture tenant would otherwise
  # refuse every pipeline a test saves over MCP without tests; the tests
  # that are about the default turn it on.
  @impl true
  def tenant_created(tenant_id) do
    _ = Environment.ensure_saved(tenant_id)

    if Application.get_env(:alternera, :seed_default_conventions, true),
      do: Conventions.seed_defaults(tenant_id),
      else: :ok
  end

  @impl true
  def mask_pattern_problems(patterns), do: MaskedSearch.pattern_problems(patterns)

  @impl true
  def mask_pattern_notification_reference(tenant_id),
    do: MaskedSearch.pattern_notification_reference(tenant_id)
end
