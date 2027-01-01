defmodule Alternera.Accounts.TenantDeletion do
  @moduledoc """
  The rules and the cleanup behind deleting a tenant. Pure functions over
  `Alternera.Repo`; wired into the Tenant `:destroy` action by
  `Alternera.Accounts.Validations.TenantDeletable` (refuse) and
  `Alternera.Accounts.Changes.CascadeTenantDeletion` (cascade), so the
  admin UI, the MCP `delete_tenant` tool and `DELETE /api/json/tenants/:id`
  all behave identically.

  Deleting a tenant is deliberately HARD but POSSIBLE:

    * `blockers/2` — the tenant must be disabled, have no other members, and
      hold none of the user-authored content or credentials listed in
      `@blockers` (environments but the built-in Saved one, variables,
      tests, rules, scenarios, saved searches, auth profiles, API keys,
      every certificate kind, reverse sites). The operator removes those by
      hand first; the error names each kind with a count.
    * What goes WITH the tenant: its Saved environment, clients (+ IP
      addresses), memberships, all recorded traffic (the tenant's partitions
      are dropped and its rows in the global default partitions deleted),
      the version rows of everything it held and of the tenant itself,
      call counts and metric snapshots, notifications, rate-limit state,
      compiled modules, scenario executions, cleanup stats, body files and
      leftover SSL material on disk, pending Oban jobs. The per-client "preserve audit trail" rule is a
      within-tenant rule; deleting the tenant is the decision to discard it.
    * Kept on purpose (`kept_tables/0`): the tombstones of deleted client
      certificates, which stop another tenant from registering them.
    * Never touched: `users`, `observatory_*` (tenant ids there may point at a
      remote instance), Oban history.

  A new table with a `tenant_id` has to land in one of these groups: give it
  a foreign key to `tenants` with `ON DELETE CASCADE`, or list it here. A
  paper-trail version table has no such key and goes in
  `@unlinked_purge_tables`. `tenant_deletion_test.exs` reads the database's
  catalogue and fails on a table that is in none.

  Everything here runs on `Alternera.Repo` — never `TrafficRepo` — so
  it is sandbox-visible in tests and transactional where it should be.
  """

  import Ecto.Query

  require Logger

  alias Alternera.Accounts.Hooks
  alias Alternera.Accounts.User
  alias Alternera.BodyStorage
  alias Alternera.Partition.FileCleanup
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Repo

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

  # Every table with a tenant_id is a blocker, cascaded by a foreign key,
  # partitioned traffic, or in one of the three lists below;
  # `tenant_deletion_test.exs` fails on one that is none of them.
  # (`environments` is not here: its FK cascades, and by now it holds only
  # the built-in Saved one, the one environment that is not a blocker.)

  # Purged before the tenant row goes, because a foreign key without a cascade
  # (their own, or their parent's) would refuse the delete.
  @linked_purge_tables ~w(reverse_site_hostnames scenario_executions cleanup_stats)

  # No foreign key to follow: purged after the tenant row is deleted, in the
  # same transaction (`purge_unlinked_rows/1`).
  @unlinked_purge_tables ~w(
    alert_call_minutes
    api_definitions_versions
    assistant_tenant_settings_versions
    client_api_keys_versions
    client_parts_versions
    external_system_endpoints_versions
    external_systems_versions
    people_versions
    pipeline_api_examples_versions
    pipeline_conventions_versions
    pipeline_metric_snapshots
    pipeline_recipes_versions
    pipeline_schemas_versions
    pipeline_tests_versions
    pipelines_versions
    spec_links_versions
    spec_scenarios_versions
    specs_versions
    system_roles_versions
    tests_versions
  )

  # Outlive the tenant on purpose: a tombstone keeps another tenant from
  # registering a client certificate this one deleted
  # (`Alternera.SSL.ProxyClientCertificateTombstone`).
  @kept_tables ~w(proxy_client_certificate_tombstones)

  @recording_buffers [
    Alternera.Proxy.ExchangeBuffer,
    Alternera.Proxy.ConnectionBuffer,
    Alternera.Proxy.WebSocketMessageBuffer,
    Alternera.Proxy.WebSocketSessionBuffer,
    Alternera.Testing.TestExecutionBuffer
  ]

  @doc """
  Everything that still prevents `tenant` from being deleted, in message
  order; `[]` means deletable.

  `opts[:actor]` — when it is a `%Alternera.Accounts.User{}`, that user's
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

  @doc "The tables whose rows the destroy deletes itself."
  @spec purged_tables() :: [String.t()]
  def purged_tables, do: @linked_purge_tables ++ @unlinked_purge_tables

  @doc "The tables whose rows refuse the delete until they are removed by hand."
  @spec blocker_tables() :: [String.t()]
  def blocker_tables,
    do: [
      "user_tenant_memberships",
      "environments",
      "api_keys" | Map.values(@simple_blocker_tables)
    ]

  @doc "The tables whose rows outlive the tenant on purpose."
  @spec kept_tables() :: [String.t()]
  def kept_tables, do: @kept_tables

  @doc "Ids of the tenant's clients (collect BEFORE the row delete cascades them away)."
  @spec client_ids(String.t()) :: [String.t()]
  def client_ids(tenant_id) do
    from(p in "clients",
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
  Deletes the rows that would refuse the tenant row's delete, and the
  tenant's rows in the global default partitions. Meant to run INSIDE the
  destroy transaction, before the tenant row is deleted;
  `purge_unlinked_rows/1` does the rest after it.

  Returns `{:ok, %{table => deleted_rows}}`, or `{:error, {table, reason}}`,
  logged, when a delete fails — the caller turns that into an error so the
  destroy rolls back and the operator gets a message. It must NOT raise: an
  exception in an Ash transaction hook propagates out of `Ash.destroy/2`
  instead of becoming `{:error, _}`, which crashes the LiveView and bypasses
  the MCP/JSON:API error paths.
  """
  @spec purge_rows(String.t()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, {String.t(), term()}}
  def purge_rows(tenant_id) do
    with {:ok, linked} <- delete_from(tenant_columns(@linked_purge_tables), tenant_id),
         {:ok, defaults} <- purge_default_partitions(tenant_id) do
      {:ok, Map.merge(linked, defaults)}
    end
  end

  @doc """
  Deletes the rows no foreign key ties to the tenant: the paper-trail
  versions (the tenant's own included), metric snapshots and call counts.
  Meant to run INSIDE the destroy transaction, AFTER the tenant row is
  deleted. Before it, a concurrent update of, say, a person could still
  commit a version behind the purge: the version locks nothing the destroy
  waits for. Once the cascade has run, every such writer has either
  committed, and its version is seen here, or finds its row gone.

  Returns as `purge_rows/1` does.
  """
  @spec purge_unlinked_rows(String.t()) ::
          {:ok, %{String.t() => non_neg_integer()}} | {:error, {String.t(), term()}}
  def purge_unlinked_rows(tenant_id) do
    delete_from(
      [{"tenants_versions", :version_source_id} | tenant_columns(@unlinked_purge_tables)],
      tenant_id
    )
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
    client_ids = Map.get(info, :client_ids, [])

    dropped = drop_partitions(tenant_id)
    purge_files(tenant_id)
    invalidate_caches(tenant_id, client_ids)
    cancelled = cancel_jobs(tenant_id)

    Logger.warning(
      "Tenant #{tenant_id} deleted by #{describe_actor(actor)}: " <>
        "#{length(client_ids)} clients, partitions dropped: #{inspect(dropped)}, " <>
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
  `<id>` layouts), leftover SSL material under `priv/ssl/tenants/<id>`
  (the certificate rows themselves are blockers; this catches generated
  domain certs and the `active/` bundle) and the bodies its MCP clients
  exported (`FileCleanup.mcp_export_dir/1`).
  """
  @spec purge_files(String.t()) :: :ok
  def purge_files(tenant_id) do
    # The id is joined into four `rm_rf` targets; only a UUID is safe there.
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
    rm_rf(FileCleanup.mcp_export_dir(tenant_id))
    :ok
  end

  @doc """
  Evicts every per-node cache that could still answer for the tenant. The
  steps are `Hooks.tenant_deleted_steps/2`, each best-effort on its own.
  """
  @spec invalidate_caches(String.t(), [String.t()]) :: :ok
  def invalidate_caches(tenant_id, client_ids) do
    steps = safely("cache steps", fn -> Hooks.tenant_deleted_steps(tenant_id, client_ids) end)

    Enum.each(steps || [], fn {label, fun} -> safely(label, fun) end)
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
        Alternera.ObanRepo.update_all(query,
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

  # The built-in Saved environment goes with the tenant row (its FK
  # cascades).
  defp count_blocker(:environments, tenant_id, _exclude) do
    from(e in "environments",
      where: e.tenant_id == type(^tenant_id, Ecto.UUID) and not e.builtin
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

  defp tenant_columns(tables), do: Enum.map(tables, &{&1, :tenant_id})

  defp delete_from(tables, tenant_id) do
    Enum.reduce_while(tables, {:ok, %{}}, fn {table, column}, {:ok, acc} ->
      case delete_where(table, column, tenant_id) do
        {:ok, count} -> {:cont, {:ok, Map.put(acc, table, count)}}
        {:error, reason} -> {:halt, {:error, {table, reason}}}
      end
    end)
  end

  defp delete_where(table, column, tenant_id) do
    {count, _} =
      from(r in table, where: field(r, ^column) == type(^tenant_id, Ecto.UUID))
      |> Repo.delete_all()

    {:ok, count}
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.error("Tenant #{tenant_id}: failed to purge #{table}: #{Exception.message(error)}")
      {:error, error}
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
    paths = Application.get_env(:alternera, :storage_paths, [])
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
