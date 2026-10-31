defmodule AlterneraProxy.CompiledVersionPruner do
  @moduledoc """
  Prunes old compiled pipeline / mock / spy module versions for a tenant.

  Compiled modules (`Pipelines.CompiledModule` and
  `Testing.CompiledTestModule`) accumulate one row per compile and
  nothing else ever deletes them — a busy tenant grows without bound (the
  System Test tenant reached ~8,000 rows / 185 MB in dev).

  The tenant setting `compiled_versions_to_keep` bounds that: per kind
  (pipelines, mocks, spies) only the newest N versions are kept. `0` disables
  pruning for the tenant.

  ## Versions that are never deleted, regardless of N

  Pruning by recency alone is not safe, so these are always excluded from the
  delete set:

  * the tenant's **active** version — `compilation_status.active_version`
    for pipelines, `test_compilation_status.active_versions[type]` for tests;
    `set_active_version` validates that the active version is listed in
    `available_versions`, so deleting it would wedge the status row;
  * any version **pinned on a proxy user** — `proxy_users.compiled_pipelines_version`,
    `mock_version`, `spy_version`; a pinned user routes through that exact
    version and would silently lose its routing.

  After deleting, the compilation-status `available_versions` (pipelines) /
  `available_versions_by_type` (tests) are re-derived from the surviving rows
  so the version pickers stop listing dead versions.

  Called by `AlterneraProxy.Workers.DataCleanupWorker` on its per-tenant tick;
  `prune_tenant/1` is also safe to call by hand for a one-off reclaim.
  """

  use Boundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.{Pipelines, Testing}],
    exports: :all

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Pipelines.CompilationStatus
  alias AlterneraProxy.Pipelines.CompiledModule
  alias AlterneraProxy.Pipelines.Storage, as: PipelinesStorage
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.Testing.CompiledTestModule
  alias AlterneraProxy.Testing.TestsStorage

  @test_types [:mock, :spy]

  @type stats :: %{pipelines: non_neg_integer(), mock: non_neg_integer(), spy: non_neg_integer()}

  @doc """
  Prunes every kind of compiled module for the tenant according to its
  `compiled_versions_to_keep` setting.

  Returns `{:ok, stats}` with the number of deleted versions per kind. A
  failure in one kind is logged and counted as 0 for that kind; the other
  kinds still run. `{:ok, %{pipelines: 0, mock: 0, spy: 0}}` when pruning is
  disabled (`compiled_versions_to_keep == 0`).
  """
  @spec prune_tenant(Tenant.t()) :: {:ok, stats()}
  def prune_tenant(%Tenant{id: tenant_id, compiled_versions_to_keep: keep}) do
    keep = keep || Defaults.compiled_versions_to_keep()

    if keep <= 0 do
      {:ok, %{pipelines: 0, mock: 0, spy: 0}}
    else
      # Fail closed: without the pin list nothing can be proven safe to delete.
      case pinned_versions(tenant_id) do
        {:ok, pins} ->
          pipelines =
            count_or_zero(
              prune_pipelines(tenant_id, keep, pins.pipelines),
              tenant_id,
              "pipelines"
            )

          tests =
            Map.new(@test_types, fn type ->
              {type,
               count_or_zero(
                 prune_tests(tenant_id, type, keep, Map.fetch!(pins, type)),
                 tenant_id,
                 type
               )}
            end)

          {:ok, Map.put(tests, :pipelines, pipelines)}

        {:error, _} ->
          {:ok, %{pipelines: 0, mock: 0, spy: 0}}
      end
    end
  end

  @doc """
  Prunes compiled PIPELINE modules for a tenant, keeping the newest `keep`
  versions plus the active version plus every version in `protected`.

  Returns `{:ok, deleted_count}`.
  """
  @spec prune_pipelines(binary(), pos_integer(), [integer()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def prune_pipelines(tenant_id, keep, protected \\ []) when keep > 0 do
    with {:ok, status} <- pipeline_status(tenant_id),
         protected = MapSet.new(protected ++ active_pipeline_versions(status)),
         {:ok, modules} <- list_pipeline_modules(tenant_id),
         {:ok, deleted, survivors} <-
           destroy_stale(CompiledModule, modules, keep, protected, tenant_id, "pipelines") do
      # Always reconcile, not only after a delete: a compile racing an earlier
      # prune can rewrite available_versions from its pre-prune read and
      # resurrect dead versions in the picker; this tick heals it.
      sync_pipeline_status(tenant_id, status, survivors)
      {:ok, deleted}
    end
  end

  @doc """
  Prunes compiled TEST modules of one type (`:mock` | `:spy`) for a tenant,
  keeping the newest `keep` versions plus the active version for that type
  plus every version in `protected`.

  Returns `{:ok, deleted_count}`.
  """
  @spec prune_tests(binary(), :mock | :spy, pos_integer(), [integer()]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def prune_tests(tenant_id, test_type, keep, protected \\ [])
      when test_type in @test_types and keep > 0 do
    with {:ok, status} <- test_status(tenant_id),
         protected = MapSet.new(protected ++ active_test_versions(status, test_type)),
         {:ok, modules} <- list_test_modules(tenant_id, test_type),
         {:ok, deleted, survivors} <-
           destroy_stale(CompiledTestModule, modules, keep, protected, tenant_id, test_type) do
      sync_test_status(tenant_id, test_type, status, survivors)
      {:ok, deleted}
    end
  end

  @doc """
  Versions pinned on the tenant's proxy users, per kind:
  `{:ok, %{pipelines: [..], mock: [..], spy: [..]}}`. `nil` (tenant default) and
  `0` (interpreted) are not versions and are dropped.
  """
  @spec pinned_versions(binary()) ::
          {:ok, %{pipelines: [integer()], mock: [integer()], spy: [integer()]}} | {:error, term()}
  def pinned_versions(tenant_id) do
    query =
      ProxyUser
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.select([:id, :compiled_pipelines_version, :mock_version, :spy_version])

    case Ash.read(query, actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, users} ->
        {:ok,
         %{
           pipelines: pins(users, :compiled_pipelines_version),
           mock: pins(users, :mock_version),
           spy: pins(users, :spy_version)
         }}

      {:error, error} ->
        Logger.error(
          "Failed to read proxy-user version pins for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # -- internals -------------------------------------------------------------

  defp pins(users, field) do
    users
    |> Enum.map(&Map.get(&1, field))
    |> Enum.filter(&(is_integer(&1) and &1 > 0))
    |> Enum.uniq()
  end

  # Modules come back newest-first from the resource's sorted read actions.
  # Keep the first `keep` regardless, then every protected one; delete the rest
  # with ONE atomic `DELETE ... WHERE id IN (...)` (a struct list would fall
  # back to per-record or batched deletes). Returns
  # `{:ok, deleted_count, surviving_versions}` — the survivors are derived
  # here so the status sync never has to re-read the rows (whose bytecode the
  # narrow select above deliberately left out).
  defp destroy_stale(resource, modules, keep, protected, tenant_id, kind) do
    {kept, candidates} = Enum.split(modules, keep)
    {kept_protected, stale} = Enum.split_with(candidates, &MapSet.member?(protected, &1.version))
    survivors = Enum.map(kept ++ kept_protected, & &1.version)

    case stale do
      [] ->
        {:ok, 0, survivors}

      stale ->
        stale_ids = Enum.map(stale, & &1.id)

        query = Ash.Query.filter(resource, tenant_id == ^tenant_id and id in ^stale_ids)

        case Ash.bulk_destroy(query, :destroy, %{},
               actor: AlterneraProxy.SystemActor.new(),
               tenant: tenant_id,
               return_errors?: true,
               return_records?: false,
               strategy: :atomic
             ) do
          %{status: :success} ->
            Logger.info(
              "Pruned #{length(stale)} compiled #{kind} version(s) for tenant #{tenant_id} " <>
                "(kept #{length(survivors)}, keep=#{keep}, protected=#{MapSet.size(protected)})"
            )

            {:ok, length(stale), survivors}

          %{errors: errors} ->
            # Atomic: nothing was deleted, so every candidate still exists.
            Logger.error(
              "Failed to prune #{length(stale)} compiled #{kind} version(s) for tenant " <>
                "#{tenant_id}: #{inspect(Enum.take(errors, 3))}"
            )

            {:ok, 0, Enum.map(modules, & &1.version)}
        end
    end
  end

  defp list_pipeline_modules(tenant_id) do
    # Never load :beam_bytecode here — thousands of rows × tens of KB each.
    CompiledModule
    |> Ash.Query.for_read(:versions_by_tenant, %{tenant_id: tenant_id})
    |> Ash.Query.select([:id, :version, :tenant_id])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)
    |> log_list_error(tenant_id, "pipelines")
  end

  defp list_test_modules(tenant_id, test_type) do
    CompiledTestModule
    |> Ash.Query.for_read(:versions_by_tenant_and_type, %{
      tenant_id: tenant_id,
      test_type: test_type
    })
    |> Ash.Query.select([:id, :version, :tenant_id, :test_type])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)
    |> log_list_error(tenant_id, test_type)
  end

  defp log_list_error({:ok, _} = ok, _tenant_id, _kind), do: ok

  defp log_list_error({:error, error}, tenant_id, kind) do
    Logger.error(
      "Failed to list compiled #{kind} modules for tenant #{tenant_id}: #{inspect(error)}"
    )

    {:error, error}
  end

  # The status row is the source of the active version, so a read FAILURE
  # (as opposed to "no row yet") must abort the prune — otherwise a DB blip
  # would leave the active version unprotected. `{:ok, nil}` = no row.
  defp pipeline_status(tenant_id) do
    case PipelinesStorage.get_compilation_status(tenant_id) do
      {:ok, status} -> {:ok, status}
      {:error, :not_found} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp test_status(tenant_id) do
    # `get_compilation_status/1` serves a per-node ETS cache (60s TTL). The
    # active version decides what may be deleted, so read the row itself: on
    # a multi-node deploy the activation could have landed on another node
    # seconds ago, and a cached miss here would delete the active version.
    TestsStorage.invalidate_cache(tenant_id)

    case TestsStorage.get_compilation_status(tenant_id) do
      {:ok, status} -> {:ok, status}
      {:error, :not_found} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp active_pipeline_versions(%{active_version: v}) when is_integer(v) and v > 0, do: [v]
  defp active_pipeline_versions(_), do: []

  defp active_test_versions(%{active_versions: active}, test_type) when is_map(active) do
    case Map.get(active, to_string(test_type)) do
      v when is_integer(v) and v > 0 -> [v]
      _ -> []
    end
  end

  defp active_test_versions(_, _), do: []

  # Write the surviving versions to the status row when it disagrees. The
  # active version is always listed even when its row is gone (a failed
  # `store_bytecode` after `record_successful_compilation`, a manual delete):
  # the status `:update` validates `active_version in available_versions`, so
  # omitting it would make this sync fail on every tick forever.
  defp sync_pipeline_status(_tenant_id, nil, _survivors), do: :ok

  defp sync_pipeline_status(tenant_id, status, survivors) do
    versions = with_active(survivors, active_pipeline_versions(status), tenant_id, "pipelines")

    if Enum.sort(status.available_versions || []) != Enum.sort(versions) do
      case CompilationStatus.update_compilation_status(
             status,
             %{available_versions: versions},
             actor: AlterneraProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to sync available pipeline versions after pruning for tenant #{tenant_id}: #{inspect(error)}"
          )

          :ok
      end
    else
      :ok
    end
  end

  defp sync_test_status(_tenant_id, _test_type, nil, _survivors), do: :ok

  defp sync_test_status(tenant_id, test_type, status, survivors) do
    listed = Map.get(status.available_versions_by_type || %{}, to_string(test_type), [])

    versions =
      with_active(survivors, active_test_versions(status, test_type), tenant_id, test_type)

    if Enum.sort(listed) != Enum.sort(versions) do
      # Logs its own failures.
      TestsStorage.put_available_versions_by_type(tenant_id, test_type, versions)
    end

    :ok
  end

  defp with_active(survivors, [], _tenant_id, _kind), do: survivors

  defp with_active(survivors, [active], tenant_id, kind) do
    if active in survivors do
      survivors
    else
      Logger.warning(
        "Active compiled #{kind} version #{active} for tenant #{tenant_id} has no module row; " <>
          "keeping it listed so the status row stays valid"
      )

      Enum.sort([active | survivors], :desc)
    end
  end

  defp count_or_zero({:ok, n}, _tenant_id, _kind), do: n

  defp count_or_zero({:error, error}, tenant_id, kind) do
    Logger.error(
      "Compiled #{kind} version pruning failed for tenant #{tenant_id}: #{inspect(error)}"
    )

    0
  end
end
