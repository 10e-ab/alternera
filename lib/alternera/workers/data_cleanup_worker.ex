defmodule Alternera.Workers.DataCleanupWorker do
  @moduledoc """
  Oban worker for periodic data cleanup.

  Runs every hour to clean up old data based on tenant retention policies.
  Uses batched deletion to handle large datasets efficiently.

  NOTE: http_exchanges cleanup is now handled by PartitionCleanupWorker
  which drops entire partitions instantly. This worker handles the
  non-partitioned leftovers: acknowledged notifications, the
  scenario executions past the retention of test executions, the recorded
  windows simulations keep past the retention of HTTP exchanges, old compiled
  pipeline/mock/spy module versions (`Alternera.CompiledVersionPruner`,
  bounded by the tenant's `compiled_versions_to_keep`) and the versions of
  deleted pipelines, mocks and spies that the tenant's retention has
  expired (`Alternera.DeletedVersionPruner`), the environment compiles
  left undone (`Pipelines.EnvironmentCompiles.recover/1`), the release writes
  to git whose job was lost (`Pipelines.EnvironmentGit.recover/1`), then the uploaded step
  files nothing refers to any more (`Alternera.PluginFileCleanup`).

  ## Manual runs

  A job with `manual_trigger: true` (`manual_job/1`) — the Storage tab's
  **Run Cleanup Now** and the MCP `trigger_data_cleanup` tool — skips the
  interval check and
  first applies retention through `PartitionCleanupWorker.cleanup_tenant/1`,
  because that is what an operator pressing the button after changing
  retention expects; the scheduled partition cleanup would otherwise take up
  to three hours. Its outcome is broadcast on `manual_cleanup_topic/1` as
  `{:manual_cleanup_finished, tenant_id, {:ok, stats} | {:error, message}}`,
  which the tenant page shows.

  ## Safety Features
  - Idempotent operations (safe to retry)
  - Strict tenant isolation
  - Records cleanup statistics for auditing
  - Batched deletion prevents memory issues with large datasets
  """

  # Must stay under this worker's hourly cron tick, or the completed run
  # swallows the next insert. A bare integer here is SECONDS, so the previous
  # `:timer.minutes(50)` was a 35-day window that stopped the schedule after
  # its first run.
  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3,
    unique: [period: {50, :minutes}]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.Conversations
  alias Alternera.CompiledVersionPruner
  alias Alternera.DeletedVersionPruner
  alias Alternera.Monitoring.CleanupStats
  alias Alternera.Partition.Period
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.PluginFileCleanup
  alias Alternera.Settings.Defaults
  alias Alternera.Telemetry.PipelineMetricSnapshot
  alias Alternera.Telemetry.SystemMetricSnapshot
  alias Alternera.Testing.ScenarioExecution
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.Workers.PartitionCleanupWorker

  @doc """
  The job for a manual cleanup of `tenant_id`.

  Unique only among jobs still waiting or running (`states: :incomplete`): a
  second request while one is pending is refused (`conflict?: true` on
  insert), but once it has finished the next one runs. Oban's default also
  counts completed jobs, which refused a click for a minute after a cleanup
  that took a fraction of a second.
  """
  @spec manual_job(String.t()) :: Ecto.Changeset.t()
  def manual_job(tenant_id) do
    new(%{tenant_id: tenant_id, manual_trigger: true},
      unique: [period: :infinity, states: :incomplete]
    )
  end

  @doc "The PubSub topic a manual cleanup of `tenant_id` reports its outcome on."
  @spec manual_cleanup_topic(String.t()) :: String.t()
  def manual_cleanup_topic(tenant_id), do: "manual_cleanup:#{tenant_id}"

  @doc """
  Main entry point for Oban jobs.

  ## Arguments
  - Empty map or no tenant_id: Queues cleanup for all tenants (triggered by cron)
  - %{"tenant_id" => uuid}: Processes cleanup for specific tenant
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id} = args} = _job)
      when is_binary(tenant_id) do
    # Manual triggers bypass interval checking
    is_manual = Map.get(args, "manual_trigger", false)
    start_time = System.monotonic_time(:second)

    with {:ok, tenant} <- get_tenant(tenant_id),
         :ok <- check_cleanup_interval(tenant, is_manual),
         {:ok, stats} <- run_cleanup(tenant, is_manual) do
      duration = System.monotonic_time(:second) - start_time

      # Record cleanup statistics
      record_cleanup_stats(tenant_id, stats, duration, :success)

      Logger.info("Completed data cleanup for tenant #{tenant_id}: #{inspect(stats)}")
      if is_manual, do: broadcast_manual_result(tenant_id, {:ok, stats})
      {:ok, stats}
    else
      {:skipped, reason} ->
        Logger.debug("Skipped cleanup for tenant #{tenant_id}: #{reason}")
        :ok

      {:error, :tenant_not_found} ->
        Logger.error("Tenant not found: #{tenant_id}")
        {:error, :tenant_not_found}

      {:error, reason} = error ->
        duration = System.monotonic_time(:second) - start_time
        Logger.error("Failed to cleanup tenant #{tenant_id}: #{inspect(reason)}")

        if is_manual,
          do: broadcast_manual_result(tenant_id, {:error, "Cleanup failed: #{inspect(reason)}"})

        record_cleanup_stats(
          tenant_id,
          %{},
          duration,
          :failed,
          %{
            "error_type" => "cleanup_error",
            "message" => inspect(reason),
            "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
          }
        )

        error
    end
  end

  def perform(%Oban.Job{args: _args} = _job) do
    # Catch-all for cron jobs (empty args or no tenant_id)
    Logger.info("Starting scheduled cleanup for all tenants")

    # Installation-global tables have no tenant to fan out to, so they are
    # pruned once here rather than in the per-tenant job.
    prune_system_metric_snapshots()
    prune_installation_notifications()
    prune_assistant_conversations()

    # Queue individual cleanup jobs for each tenant
    tenants = Tenant |> Ash.read!(actor: Alternera.SystemActor.new())

    Enum.each(tenants, fn tenant ->
      %{tenant_id: tenant.id}
      |> __MODULE__.new()
      |> Oban.insert()
    end)

    :ok
  end

  # Installation-scoped notifications (`tenant_id: nil`) are invisible to the
  # per-tenant sweep, which filters on a concrete tenant. Since feature 034 a
  # recovered system notification is KEPT as history rather than deleted, so
  # without this they would accumulate for the life of the installation.
  #
  # Only rows that are finished with are eligible: recovered ones, and ones an
  # operator acknowledged. A notification still describing a live, unhandled
  # condition is never swept, however old it is.
  defp prune_installation_notifications do
    cutoff = DateTime.utc_now() |> DateTime.add(-30, :day)

    deleted =
      delete_in_batches(
        Alternera.Accounts.Notification,
        expr(
          is_nil(tenant_id) and
            ((not is_nil(resolved_at) and resolved_at < ^cutoff) or
               (acknowledged == true and acknowledged_at < ^cutoff))
        ),
        nil,
        "installation notifications"
      )

    if deleted > 0 do
      Logger.info("Cleanup: deleted #{deleted} old installation notifications")
    end

    deleted
  end

  # Assistant conversations (spec 057, C4) belong to a user, not a tenant,
  # and are kept for the installation's retention period after their last
  # use. Each goes with its messages and its key; a running conversation
  # server is stopped first (`Assistant.Conversations.sweep_stale/1`).
  defp prune_assistant_conversations do
    days = Alternera.SystemSettings.assistant().retention_days
    cutoff = DateTime.add(DateTime.utc_now(), -days * 24 * 3600, :second)

    case Conversations.sweep_stale(cutoff) do
      {:ok, 0} ->
        :ok

      {:ok, removed} ->
        Logger.info("Cleanup: removed #{removed} assistant conversations unused for #{days} days")

      # Logged by sweep_stale/1; the next hourly run tries again.
      {:error, _error} ->
        :ok
    end
  end

  # `system_metric_snapshots` (feature 033) is installation-global and NOT
  # partitioned, so PartitionCleanupWorker — which prunes by dropping whole
  # per-tenant partitions — can't reach it. It has no per-tenant retention
  # setting either: one node writes one row per minute regardless of which
  # tenants are active, so it is pruned by the INSTALLATION default
  # (`PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS`).
  #
  # Rows are addressed by their UUIDv7 id, which is time-ordered — the same
  # bound the `in_range` read action uses.
  defp prune_system_metric_snapshots do
    weeks = Defaults.performance_metrics_retention_default()
    cutoff = DateTime.add(DateTime.utc_now(), -weeks * 7 * 24 * 3600, :second)
    cutoff_id = UUIDv7.from_datetime(cutoff)

    deleted = delete_system_snapshots_before(cutoff_id, 0)

    if deleted > 0 do
      Logger.info("Pruned #{deleted} system_metric_snapshots older than #{weeks} week(s)")
    end

    :ok
  rescue
    error ->
      Logger.error("Failed to prune system metric snapshots: #{inspect(error)}")
      :ok
  end

  defp delete_system_snapshots_before(cutoff_id, total) do
    batch =
      SystemMetricSnapshot
      |> Ash.Query.filter(expr(id < ^cutoff_id))
      |> Ash.Query.limit(1000)
      |> Ash.read!(actor: Alternera.SystemActor.new())

    if batch == [] do
      total
    else
      case Ash.bulk_destroy(batch, :destroy, %{},
             actor: Alternera.SystemActor.new(),
             return_errors?: true
           ) do
        %{errors: []} ->
          delete_system_snapshots_before(cutoff_id, total + length(batch))

        %{errors: errors} ->
          # Stop recursing: failing rows would match the filter again forever.
          Logger.error(
            "Failed to delete #{length(errors)} system metric snapshots: " <>
              inspect(Enum.take(errors, 3))
          )

          total + length(batch) - length(errors)
      end
    end
  end

  # Private Functions

  defp get_tenant(tenant_id) do
    case Tenant
         |> Ash.Query.filter(expr(id == ^tenant_id))
         |> Ash.read_one(actor: Alternera.SystemActor.new()) do
      {:ok, nil} -> {:error, :tenant_not_found}
      {:ok, tenant} -> {:ok, tenant}
      {:error, error} -> {:error, error}
    end
  end

  defp check_cleanup_interval(_tenant, true = _is_manual), do: :ok

  defp check_cleanup_interval(tenant, false = _is_manual) do
    # Cleanup-cadence tuning is the licensed `:advanced_retention` feature, as
    # in `PartitionCleanupWorker`: without it the cadence is the default (1h),
    # whatever the tenant has stored.
    interval_hours =
      if Alternera.Licensing.feature_enabled?(:advanced_retention) do
        tenant.cleanup_interval_hours || Defaults.cleanup_interval_hours()
      else
        Defaults.cleanup_interval_hours()
      end

    # Get the most recent successful cleanup for this tenant
    case get_last_successful_cleanup(tenant.id) do
      nil ->
        # No previous cleanup, proceed
        :ok

      last_cleanup_at ->
        hours_since_cleanup = DateTime.diff(DateTime.utc_now(), last_cleanup_at, :hour)

        if hours_since_cleanup >= interval_hours do
          :ok
        else
          {:skipped,
           "last cleanup was #{hours_since_cleanup}h ago, interval is #{interval_hours}h"}
        end
    end
  end

  defp get_last_successful_cleanup(tenant_id) do
    # tenant_id filter is auto-injected by Ash multitenancy via the `tenant:` opt
    CleanupStats
    |> Ash.Query.filter(expr(status == :success))
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: Alternera.SystemActor.new(), tenant: tenant_id)
    |> case do
      [%{inserted_at: inserted_at}] -> inserted_at
      [] -> nil
    end
  end

  # A manual run applies retention now; the scheduled one leaves partitions to
  # PartitionCleanupWorker's own cadence.
  defp run_cleanup(tenant, true = _is_manual) do
    partitions = PartitionCleanupWorker.cleanup_tenant(tenant)

    with {:ok, stats} <- cleanup_tenant_data(tenant) do
      {:ok,
       Map.merge(stats, %{
         partitions_dropped: partitions.dropped,
         partitions_failed: partitions.failed,
         partitions_with_file_failures: partitions.files_failed
       })}
    end
  end

  defp run_cleanup(tenant, false = _is_manual), do: cleanup_tenant_data(tenant)

  defp broadcast_manual_result(tenant_id, result) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           manual_cleanup_topic(tenant_id),
           {:manual_cleanup_finished, tenant_id, result}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to report manual cleanup of tenant #{tenant_id}: #{inspect(reason)}")
    end
  end

  defp cleanup_tenant_data(tenant) do
    stats = %{
      files_deleted: 0,
      storage_freed_mb: 0.0
    }

    # NOTE: All partitioned table cleanup (http_exchanges, websocket_sessions,
    # websocket_messages, pipeline_executions, test_executions, passthrough_stats,
    # certificate_errors, performance_metrics, inbound/outbound_connections)
    # is handled by PartitionCleanupWorker which drops entire partitions instantly.
    #
    # DataCleanupWorker only handles non-partitioned cleanup tasks.
    with {:ok, stats} <- cleanup_old_notifications(tenant, stats),
         {:ok, stats} <- prune_pipeline_metric_snapshots(tenant, stats),
         {:ok, stats} <- prune_scenario_executions(tenant, stats),
         {:ok, stats} <- expire_simulation_copies(tenant, stats),
         {:ok, stats} <- prune_compiled_versions(tenant, stats),
         {:ok, stats} <- recover_environment_compiles(tenant, stats),
         {:ok, stats} <- recover_git_writes(tenant, stats),
         {:ok, stats} <- prune_deleted_versions(tenant, stats) do
      remove_unreferenced_files(tenant, stats)
    end
  end

  # After the versions: a file only a pruned version referred to goes in
  # the same run. A failure is logged there and leaves the rest of the
  # run's work standing.
  defp remove_unreferenced_files(tenant, stats) do
    case PluginFileCleanup.run(tenant.id) do
      {:ok, %{removed: removed, bytes: bytes}} ->
        {:ok,
         stats
         |> Map.put(:plugin_files_deleted, removed)
         |> Map.update(:storage_freed_mb, 0.0, &(&1 + bytes / 1_048_576))}

      {:error, _logged} ->
        {:ok, Map.put(stats, :plugin_files_deleted, 0)}
    end
  end

  # `pipeline_metric_snapshots` is a plain table, so the partition worker
  # cannot drop it with the tenant's performance metrics: its rows go by the
  # same retention, counted in the same periods (`Partition.Period`), here.
  # Addressed by the time-ordered UUIDv7 id, as the range reads are.
  defp prune_pipeline_metric_snapshots(tenant, stats) do
    case Tenant.effective_retention(tenant, :performance_metrics_retention) do
      0 ->
        {:ok, Map.put(stats, :pipeline_metric_snapshots_deleted, 0)}

      retention ->
        interval = Tenant.effective_partition_interval(tenant)
        cutoff_at = Period.retention_cutoff_at(retention, interval)
        cutoff_id = UUIDv7.from_datetime(cutoff_at)

        deleted =
          delete_in_batches(
            PipelineMetricSnapshot,
            expr(id < ^cutoff_id),
            tenant.id,
            "pipeline metric snapshots"
          )

        {:ok, Map.put(stats, :pipeline_metric_snapshots_deleted, deleted)}
    end
  end

  # `scenario_executions` is a plain table too, and its step results hold
  # recorded requests and responses: its rows go by the retention of the
  # test executions they belong with. The ids are random, so by time.
  # A retention of 0 keeps them.
  defp prune_scenario_executions(tenant, stats) do
    case Tenant.effective_retention(tenant, :test_executions_retention) do
      0 ->
        {:ok, Map.put(stats, :scenario_executions_deleted, 0)}

      retention ->
        interval = Tenant.effective_partition_interval(tenant)
        cutoff_at = Period.retention_cutoff_at(retention, interval)

        deleted =
          delete_in_batches(
            ScenarioExecution,
            expr(inserted_at < ^cutoff_at),
            tenant.id,
            "scenario executions"
          )

        {:ok, Map.put(stats, :scenario_executions_deleted, deleted)}
    end
  end

  # The recorded windows simulations keep are copies of HTTP exchanges, so
  # they go when those do: with the partition the window ended in. A
  # retention of 0 keeps both, and so does a disabled tenant.
  defp expire_simulation_copies(%{disabled: true}, stats),
    do: {:ok, Map.put(stats, :simulation_copies_deleted, 0)}

  defp expire_simulation_copies(tenant, stats) do
    case Tenant.effective_retention(tenant, :http_exchanges_retention) do
      0 ->
        {:ok, Map.put(stats, :simulation_copies_deleted, 0)}

      retention ->
        interval = Tenant.effective_partition_interval(tenant)
        retained_from = Period.retention_cutoff_at(retention, interval)
        # A partition is dropped once it ends on or before the cutoff, so the
        # first one kept is the cutoff's own.
        cutoff_at = Period.from_datetime(interval, retained_from).start_at

        {:ok, Map.put(stats, :simulation_copies_deleted, Recording.expire(tenant.id, cutoff_at))}
    end
  end

  # Generic batched deletion helper
  defp delete_in_batches(resource, filter_expr, tenant_id, resource_name, total_deleted \\ 0) do
    batch_size = 1000

    batch =
      resource
      |> Ash.Query.filter(^filter_expr)
      |> Ash.Query.limit(batch_size)
      |> Ash.read!(actor: Alternera.SystemActor.new(), tenant: tenant_id)

    if batch == [] do
      total_deleted
    else
      batch_count = length(batch)

      case Ash.bulk_destroy(batch, :destroy, %{},
             actor: Alternera.SystemActor.new(),
             return_errors?: true,
             tenant: tenant_id
           ) do
        %{errors: []} ->
          Logger.debug("Deleted batch of #{batch_count} #{resource_name} for tenant #{tenant_id}")

          delete_in_batches(
            resource,
            filter_expr,
            tenant_id,
            resource_name,
            total_deleted + batch_count
          )

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error(
            "Failed to delete #{length(errors)} #{resource_name} in batch: #{inspect(Enum.take(errors, 3))}"
          )

          # Stop recursing on errors — failing rows would match the filter again,
          # causing an infinite loop
          total_deleted + batch_count - length(errors)

        _ ->
          delete_in_batches(
            resource,
            filter_expr,
            tenant_id,
            resource_name,
            total_deleted + batch_count
          )
      end
    end
  end

  # Rows that are finished with: acknowledged, or recovered (kept as history
  # since feature 034 rather than deleted on recovery). A notification still
  # describing a live, unhandled condition is never swept, however old.
  defp cleanup_old_notifications(tenant, stats) do
    cutoff = DateTime.utc_now() |> DateTime.add(-30, :day)

    total_deleted =
      delete_in_batches(
        Alternera.Accounts.Notification,
        expr(
          tenant_id == ^tenant.id and
            ((acknowledged == true and acknowledged_at < ^cutoff) or
               (not is_nil(resolved_at) and resolved_at < ^cutoff))
        ),
        tenant.id,
        "acknowledged notifications"
      )

    {:ok, Map.put(stats, :notifications_deleted, total_deleted)}
  end

  # Old compiled pipeline/mock/spy module versions, bounded by the tenant's
  # `compiled_versions_to_keep`. The pruner never raises and never deletes the
  # active or a client-pinned version; see CompiledVersionPruner.
  defp prune_compiled_versions(tenant, stats) do
    {:ok, %{pipelines: pipelines, mock: mocks, spy: spies}} =
      CompiledVersionPruner.prune_tenant(tenant)

    {:ok, Map.put(stats, :compiled_versions_deleted, pipelines + mocks + spies)}
  end

  # After the prune: an environment whose version it deleted (a race with
  # a compile taking it) is built again in the same run, with every other
  # environment compile left undone (`Pipelines.EnvironmentCompiles`). A
  # failure is logged there and leaves the rest of the run's work standing.
  defp recover_environment_compiles(tenant, stats) do
    if EnvironmentCompiles.background?() do
      case EnvironmentCompiles.recover(tenant.id) do
        {:ok, count} -> {:ok, Map.put(stats, :environment_compiles_recovered, count)}
        {:error, _logged} -> {:ok, stats}
      end
    else
      {:ok, stats}
    end
  end

  # A release write to an environment's git branch whose job was lost
  # (`Pipelines.EnvironmentGit.recover/1`). A failure is logged there.
  defp recover_git_writes(tenant, stats) do
    case EnvironmentGit.recover(tenant.id) do
      {:ok, count} -> {:ok, Map.put(stats, :git_writes_recovered, count)}
      {:error, _logged} -> {:ok, stats}
    end
  end

  # The versions of deleted pipelines, mocks and spies, once every recording
  # that could name them has expired. The pruner logs its own failures and
  # never raises; see DeletedVersionPruner.
  defp prune_deleted_versions(tenant, stats) do
    {:ok, %{pipelines: pipelines, tests: tests}} = DeletedVersionPruner.prune_tenant(tenant)

    {:ok, Map.put(stats, :source_versions_deleted, pipelines + tests)}
  end

  defp record_cleanup_stats(tenant_id, stats, duration, status, error_details \\ nil) do
    result =
      CleanupStats
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        cleanup_date: Date.utc_today(),
        # Deprecated: these fields are always 0 — partitioned tables are cleaned by
        # PartitionCleanupWorker via partition drops, which does not record here.
        http_exchanges_deleted: 0,
        websocket_sessions_deleted: 0,
        websocket_messages_deleted: 0,
        pipeline_executions_deleted: 0,
        passthrough_stats_deleted: 0,
        certificate_errors_deleted: 0,
        test_executions_deleted: 0,
        notifications_deleted: Map.get(stats, :notifications_deleted, 0),
        files_deleted: Map.get(stats, :files_deleted, 0),
        compiled_versions_deleted: Map.get(stats, :compiled_versions_deleted, 0),
        source_versions_deleted: Map.get(stats, :source_versions_deleted, 0),
        storage_freed_mb: Map.get(stats, :storage_freed_mb, 0.0),
        duration_seconds: duration,
        status: status,
        error_details: error_details
      })
      |> Ash.create(actor: Alternera.SystemActor.new(), tenant: tenant_id)

    case result do
      {:ok, cleanup_stat} ->
        {:ok, cleanup_stat}

      {:error, error} ->
        Logger.error("Failed to record cleanup stats for tenant #{tenant_id}: #{inspect(error)}")

        {:error, error}
    end
  end
end
