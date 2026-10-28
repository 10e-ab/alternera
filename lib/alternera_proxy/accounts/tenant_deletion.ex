defmodule AlterneraProxy.Accounts.TenantDeletion do
  @moduledoc """
  The rules and the cleanup behind deleting a tenant. Pure functions over
  `AlterneraProxy.Repo`; wired into the Tenant `:destroy` action by
  `AlterneraProxy.Accounts.Validations.TenantDeletable` (refuse) and
  `AlterneraProxy.Accounts.Changes.CascadeTenantDeletion` (cascade), so the
  admin UI, the MCP `delete_tenant` tool and `DELETE /api/json/tenants/:id`
  all behave identically.

  Deleting a tenant is deliberately HARD but POSSIBLE:

    * `blockers/2` — the tenant must be disabled, have no other members, and
      hold none of the user-authored content or credentials listed in
      `@blockers` (environments, variables, tests, rules, scenarios, saved
      searches, auth profiles, API keys, every certificate kind, reverse
      sites). The operator removes those by hand first; the error names each
      kind with a count.
    * What goes WITH the tenant: proxy users (+ IP addresses), memberships,
      all recorded traffic (the tenant's partitions are dropped and its rows
      in the global default partitions deleted), paper-trail version rows,
      notifications, rate-limit state, compiled modules, scenario executions,
      cleanup stats, body files and leftover SSL material on disk, pending
      Oban jobs. The per-proxy-user "preserve audit trail" rule is a
      within-tenant rule; deleting the tenant is the decision to discard it.
    * Never touched: `users`, `observatory_*` (tenant ids there may point at a
      remote instance), Oban history.

  Everything here runs on `AlterneraProxy.Repo` — never `TrafficRepo` — so
  it is sandbox-visible in tests and transactional where it should be.
  """

  import Ecto.Query

  require Logger

  alias AlterneraProxy.Accounts.TenantCache
  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Partition.FileCleanup
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Cache, as: PipelinesCache
  alias AlterneraProxy.Pipelines.Runtime, as: PipelinesRuntime
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.RateLimiting.RateLimitManager
  alias AlterneraProxy.Repo
  alias AlterneraProxy.ReverseProxy.SiteCache
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.SSL.CertificateManager
  alias AlterneraProxy.SSL.ClientIdentityStore
  alias AlterneraProxy.SSL.ProxyClientCertStore
  alias AlterneraProxy.Testing.TestsRuntime
  alias AlterneraProxy.Testing.TestsStorage

  @type blocker :: %{kind: atom(), count: pos_integer()}

  # Order = order in the error message. Each entry counts rows that the
  # operator must delete by hand before the tenant can go.
  @blockers [
    :members,
    :environments,
    :variables,
    :tests,
    :pipelines,
    :scenarios,
    :saved_searches,
    :auth_profiles,
    :api_keys,
    :tenant_certificates,
    :server_certificates,
    :upstream_ca_certificates,
    :upstream_client_certificates,
    :proxy_client_certificates,
    :reverse_sites
  ]

  @simple_blocker_tables %{
    environments: "environments",
    variables: "variables",
    tests: "tests",
    # Backed by an FK since 20260822112354 (ON DELETE RESTRICT), so Postgres
    # refuses the delete if a rule is created after this count is taken. The
    # count is what turns that into a message naming what to remove.
    pipelines: "pipelines",
    scenarios: "scenarios",
    saved_searches: "saved_searches",
    auth_profiles: "auth_profiles",
    tenant_certificates: "tenant_certificates",
    server_certificates: "server_certificates",
    upstream_ca_certificates: "upstream_ca_certificates",
    upstream_client_certificates: "upstream_client_certificates",
    proxy_client_certificates: "proxy_client_certificates",
    reverse_sites: "reverse_sites"
  }

  # Tables with tenant_id but no cascading FK that are NOT blockers: purged
  # inside the destroy transaction before the tenant row goes.
  @purge_tables ~w(reverse_site_hostnames scenario_executions cleanup_stats pipelines_versions tests_versions pipeline_metric_snapshots)

  @recording_buffers [
    AlterneraProxy.Proxy.ExchangeBuffer,
    AlterneraProxy.Proxy.WebSocketMessageBuffer,
    AlterneraProxy.Proxy.WebSocketSessionBuffer,
    AlterneraProxy.Testing.TestExecutionBuffer
  ]

  @doc """
  Everything that still prevents `tenant` from being deleted, in message
  order; `[]` means deletable.

  `opts[:actor]` — when it is a `%AlterneraProxy.Accounts.User{}`, that user's
  own membership does not count (a super admin who is a member could
  otherwise never delete the tenant: the members tab refuses self-removal).
  The `disabled` flag is read fresh from the database, not from the struct,
  so a stale record cannot slip past the check.
  """
  @spec blockers(%{id: String.t()}, keyword()) :: [blocker()]
  def blockers(%{id: tenant_id}, opts \\ []) do
    exclude_user_id = actor_user_id(Keyword.get(opts, :actor))

    not_disabled =
      if disabled?(tenant_id), do: [], else: [%{kind: :not_disabled, count: 1}]

    found =
      for kind <- @blockers,
          count = count_blocker(kind, tenant_id, exclude_user_id),
          count > 0,
          do: %{kind: kind, count: count}

    not_disabled ++ found
  end

  @doc "Ids of the tenant's proxy users (collect BEFORE the row delete cascades them away)."
  @spec proxy_user_ids(String.t()) :: [String.t()]
  def proxy_user_ids(tenant_id) do
    from(p in "proxy_users",
      where: p.tenant_id == type(^tenant_id, Ecto.UUID),
      select: type(p.id, Ecto.UUID)
    )
    |> Repo.all()
  end

  @doc """
  Flushes the in-memory recording buffers so nothing for this tenant lands
  in the database after the purge. Each buffer is best-effort: a buffer that
  is not running (tests) is skipped.

  Expensive and system-wide: every buffer drains EVERY tenant's rows under a
  30s call timeout, so only call it for a destroy that is actually going to
  happen — see `flush_buffers_if_deletable/2`.
  """
  @spec flush_buffers() :: :ok
  def flush_buffers do
    Enum.each(@recording_buffers, fn mod ->
      safely("flush #{inspect(mod)}", fn -> mod.flush() end)
    end)
  end

  @doc """
  Flushes the recording buffers only when `tenant` has no blockers left.

  The flush runs before the transaction opens, but the authoritative blocker
  check runs inside it, so without this gate every REFUSED destroy would
  still drain all four buffers — every tenant's rows, up to 30s each. An
  operator who forgets to disable the tenant first would trigger a
  full-system recording flush per attempt.

  `blockers/2` is a handful of indexed counts, which is the cheap half of
  that trade. It is not a substitute for the in-transaction check
  (`TenantDeletable`), only a gate on the expensive side effect.
  """
  @spec flush_buffers_if_deletable(%{id: String.t()}, term()) ::
          :flushed | {:skipped, [blocker()]}
  def flush_buffers_if_deletable(tenant, actor) do
    case blockers(tenant, actor: actor) do
      [] ->
        flush_buffers()
        :flushed

      blockers ->
        {:skipped, blockers}
    end
  end

  @doc """
  Deletes the rows that neither a DB cascade nor a blocker covers. Meant to
  run INSIDE the destroy transaction, before the tenant row is deleted.

  Returns `{:ok, %{table => deleted_rows}}`, or `{:error, reason}` when a
  default-partition purge fails — the caller turns that into a changeset
  error so the destroy rolls back and the operator gets a message. It must
  NOT raise: an exception in an Ash transaction hook propagates out of
  `Ash.destroy/2` instead of becoming `{:error, _}`, which crashes the
  LiveView and bypasses the MCP/JSON:API error paths.
  """
  @spec purge_rows(String.t()) :: {:ok, %{String.t() => non_neg_integer()}} | {:error, term()}
  def purge_rows(tenant_id) do
    by_tenant =
      Map.new(@purge_tables, fn table ->
        {table, delete_where_tenant(table, tenant_id)}
      end)

    {versions, _} =
      from(v in "tenants_versions", where: v.version_source_id == type(^tenant_id, Ecto.UUID))
      |> Repo.delete_all()

    case purge_default_partitions(tenant_id) do
      {:ok, defaults} ->
        purged =
          by_tenant
          |> Map.put("tenants_versions", versions)
          |> Map.merge(defaults)

        {:ok, purged}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp purge_default_partitions(tenant_id) do
    Enum.reduce_while(Naming.table_types(), {:ok, %{}}, fn type, {:ok, acc} ->
      case Manager.delete_default_partition_rows(type, tenant_id) do
        {:ok, count} ->
          {:cont, {:ok, Map.put(acc, Naming.default_partition(type), count)}}

        {:error, reason} ->
          Logger.error(
            "Tenant #{tenant_id}: failed to purge #{Naming.default_partition(type)}: #{inspect(reason)}"
          )

          {:halt, {:error, {Naming.default_partition(type), reason}}}
      end
    end)
  end

  @doc """
  Post-commit cleanup: partitions, files, caches, pending jobs. Every step is
  best-effort and logged — the tenant row is already gone, so nothing here
  may change the outcome.
  """
  @spec finalize(String.t(), map(), term()) :: :ok
  def finalize(tenant_id, info, actor) do
    proxy_user_ids = Map.get(info, :proxy_user_ids, [])

    dropped = drop_partitions(tenant_id)
    purge_files(tenant_id)
    invalidate_caches(tenant_id, proxy_user_ids)
    cancelled = cancel_jobs(tenant_id)

    Logger.warning(
      "Tenant #{tenant_id} deleted by #{describe_actor(actor)}: " <>
        "#{length(proxy_user_ids)} proxy users, partitions dropped: #{inspect(dropped)}, " <>
        "rows purged: #{inspect(Map.get(info, :purged, %{}))}, oban jobs cancelled: #{cancelled}"
    )

    :ok
  end

  @doc "Drops the tenant's partitions across all table types; returns the dropped names."
  @spec drop_partitions(String.t()) :: [String.t()]
  def drop_partitions(tenant_id) do
    case Manager.drop_tenant_partitions(tenant_id) do
      {:ok, dropped} ->
        dropped

      {:error, %{dropped: dropped, failed: failed}} ->
        Logger.error(
          "Tenant #{tenant_id}: #{length(failed)} partition(s) could not be dropped and are " <>
            "now orphans — rerun Partition.Manager.drop_tenant_partitions/1: #{inspect(failed)}"
        )

        dropped
    end
  end

  @doc """
  Removes the tenant's files: body storage (current `tenants/<id>` and legacy
  `<id>` layouts) and leftover SSL material under `priv/ssl/tenants/<id>`
  (the certificate rows themselves are blockers; this catches generated
  domain certs and the `active/` bundle).
  """
  @spec purge_files(String.t()) :: :ok
  def purge_files(tenant_id) do
    # The id is joined into three `rm_rf` targets; only a UUID is safe there.
    case Ecto.UUID.cast(tenant_id) do
      {:ok, uuid} ->
        purge_tenant_trees(uuid)

      :error ->
        Logger.error("Tenant files not purged: #{inspect(tenant_id)} is not a UUID")
        :ok
    end
  end

  defp purge_tenant_trees(tenant_id) do
    safely("body storage", fn ->
      case BodyStorage.cleanup_tenant_files(tenant_id) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error("Tenant #{tenant_id}: body cleanup failed: #{inspect(reason)}")
      end
    end)

    rm_rf(Path.join(FileCleanup.get_storage_dir(), tenant_id))
    rm_rf(Path.join([ssl_base_dir(), "tenants", tenant_id]))
    :ok
  end

  @doc "Evicts every per-node cache that could still answer for the tenant."
  @spec invalidate_caches(String.t(), [String.t()]) :: :ok
  def invalidate_caches(tenant_id, proxy_user_ids) do
    steps = [
      {"settings cache", fn -> SettingsCache.invalidate_tenant_sync(tenant_id) end},
      {"tenant cache", fn -> TenantCache.invalidate(tenant_id) end},
      {"proxy auth cache",
       fn -> Enum.each(proxy_user_ids, &Authenticator.invalidate_proxy_user_cache/1) end},
      {"rate limits", fn -> RateLimitManager.reset_tenant_all(tenant_id) end},
      {"rule evaluator",
       fn ->
         Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
         Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
         Pipelines.Evaluator.invalidate_host_no_match_cache(tenant_id)
       end},
      {"pipelines cache", fn -> PipelinesCache.clear(tenant_id) end},
      {"pipeline store", fn -> Store.drop_tenant(tenant_id) end},
      {"rules runtime", fn -> PipelinesRuntime.unload_module(tenant_id) end},
      {"tests runtime", fn -> TestsRuntime.unload_module(tenant_id) end},
      {"tests storage", fn -> TestsStorage.invalidate_cache(tenant_id) end},
      {"client identities", fn -> ClientIdentityStore.refresh_tenant(tenant_id) end},
      {"proxy client certs", fn -> ProxyClientCertStore.refresh() end},
      {"site cache", fn -> SiteCache.refresh() end},
      {"certificate cache", fn -> CertificateManager.clear_cache() end}
    ]

    Enum.each(steps, fn {label, fun} -> safely(label, fun) end)
  end

  @doc "Cancels pending Oban jobs carrying this tenant's id; returns the count."
  @spec cancel_jobs(String.t()) :: non_neg_integer()
  def cancel_jobs(tenant_id) do
    safely("oban jobs", fn ->
      query =
        from(j in Oban.Job,
          where: j.state in ["available", "scheduled", "retryable"],
          where: fragment("?->>'tenant_id' = ?", j.args, ^tenant_id)
        )

      # A direct state update rather than Oban.cancel_all_jobs/1: the inline
      # testing engine ignores cancellation, and pending (non-executing) jobs
      # need nothing more than the state flip.
      {count, _} =
        AlterneraProxy.ObanRepo.update_all(query,
          set: [state: "cancelled", cancelled_at: DateTime.utc_now()]
        )

      count
    end) || 0
  end

  # --- blockers -------------------------------------------------------------

  defp count_blocker(:members, tenant_id, exclude_user_id) do
    query =
      from(m in "user_tenant_memberships", where: m.tenant_id == type(^tenant_id, Ecto.UUID))

    query =
      if exclude_user_id,
        do: where(query, [m], m.user_id != type(^exclude_user_id, Ecto.UUID)),
        else: query

    Repo.aggregate(query, :count)
  end

  defp count_blocker(:api_keys, tenant_id, _exclude) do
    from(k in "api_keys",
      where:
        k.tenant_id == type(^tenant_id, Ecto.UUID) or
          k.default_tenant_id == type(^tenant_id, Ecto.UUID)
    )
    |> Repo.aggregate(:count)
  end

  defp count_blocker(kind, tenant_id, _exclude) do
    table = Map.fetch!(@simple_blocker_tables, kind)

    from(r in table, where: r.tenant_id == type(^tenant_id, Ecto.UUID))
    |> Repo.aggregate(:count)
  end

  defp disabled?(tenant_id) do
    from(t in "tenants", where: t.id == type(^tenant_id, Ecto.UUID), select: t.disabled)
    |> Repo.one()
    |> case do
      # Row already gone: nothing to disable; the destroy itself will report it.
      nil -> true
      disabled -> disabled == true
    end
  end

  defp actor_user_id(%User{id: id}), do: id
  defp actor_user_id(_), do: nil

  # --- purge ----------------------------------------------------------------

  defp delete_where_tenant(table, tenant_id) do
    {count, _} =
      from(r in table, where: r.tenant_id == type(^tenant_id, Ecto.UUID))
      |> Repo.delete_all()

    count
  end

  # --- files ----------------------------------------------------------------

  defp rm_rf(path) do
    case File.rm_rf(path) do
      {:ok, _} ->
        :ok

      {:error, reason, file} ->
        Logger.error("Tenant cleanup: could not remove #{file}: #{inspect(reason)}")
    end
  end

  defp ssl_base_dir do
    paths = Application.get_env(:alternera_proxy, :storage_paths, [])
    Path.dirname(paths[:ca_cert_file] || "priv/ssl/ca-cert.pem")
  end

  # --- misc -----------------------------------------------------------------

  defp describe_actor(%User{id: id, email: email}), do: "user #{id} (#{email})"

  defp describe_actor(%{system: true}), do: "system"
  defp describe_actor(other), do: inspect(other)

  # Best-effort step: a cache GenServer that is not running (tests), or a
  # step that raises, must not turn a committed delete into a failure.
  defp safely(label, fun) do
    fun.()
  rescue
    error ->
      Logger.error("Tenant cleanup step '#{label}' failed: #{Exception.message(error)}")
      nil
  catch
    :exit, reason ->
      Logger.error("Tenant cleanup step '#{label}' exited: #{inspect(reason)}")
      nil
  end
end
