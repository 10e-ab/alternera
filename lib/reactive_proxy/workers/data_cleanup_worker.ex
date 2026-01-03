defmodule ReactiveProxy.Workers.DataCleanupWorker do
  @moduledoc """
  Oban worker for periodic data cleanup.

  Runs every hour to clean up old data based on tenant retention policies.
  Uses batched deletion to handle large datasets efficiently.

  ## Safety Features
  - Never deletes files referenced by active mocks
  - Idempotent operations (safe to retry)
  - Strict tenant isolation
  - Records cleanup statistics for auditing
  - Batched deletion prevents memory issues with large datasets
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 3,
    unique: [period: :timer.minutes(50)]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Monitoring.CleanupStats
  alias ReactiveProxy.Settings.Defaults

  alias ReactiveProxy.Proxy.{
    CertificateError,
    HttpExchange,
    PassthroughStats,
    WebSocketMessage,
    WebSocketSession
  }

  alias ReactiveProxy.RoutingRules.RuleExecution
  alias ReactiveProxy.Testing.TestExecution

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
         {:ok, stats} <- cleanup_tenant_data(tenant) do
      duration = System.monotonic_time(:second) - start_time

      # Record cleanup statistics
      record_cleanup_stats(tenant_id, stats, duration, :success)

      Logger.info("Completed data cleanup for tenant #{tenant_id}: #{inspect(stats)}")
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

    # Queue individual cleanup jobs for each tenant
    tenants = Tenant |> Ash.read!(actor: ReactiveProxy.SystemActor.new())

    Enum.each(tenants, fn tenant ->
      %{tenant_id: tenant.id}
      |> __MODULE__.new()
      |> Oban.insert()
    end)

    :ok
  end

  # Private Functions

  defp get_tenant(tenant_id) do
    case Tenant
         |> Ash.Query.filter(expr(id == ^tenant_id))
         |> Ash.read_one(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, nil} -> {:error, :tenant_not_found}
      {:ok, tenant} -> {:ok, tenant}
      {:error, error} -> {:error, error}
    end
  end

  defp check_cleanup_interval(_tenant, true = _is_manual), do: :ok

  defp check_cleanup_interval(tenant, false = _is_manual) do
    # Get the tenant's cleanup interval (default to 1 hour if not set)
    interval_hours = tenant.cleanup_interval_hours || Defaults.cleanup_interval_hours()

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
    CleanupStats
    |> Ash.Query.filter(expr(tenant_id == ^tenant_id and status == :success))
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: ReactiveProxy.SystemActor.new())
    |> case do
      [%{inserted_at: inserted_at}] -> inserted_at
      [] -> nil
    end
  end

  defp cleanup_tenant_data(tenant) do
    stats = %{
      http_exchanges_deleted: 0,
      websocket_sessions_deleted: 0,
      websocket_messages_deleted: 0,
      rule_executions_deleted: 0,
      passthrough_stats_deleted: 0,
      certificate_errors_deleted: 0,
      test_executions_deleted: 0,
      files_deleted: 0,
      storage_freed_mb: 0.0
    }

    # Run each cleanup operation, accumulating stats
    # Note: rule_executions and test_executions are cleaned up BEFORE http_exchanges
    # because they have cascade deletes from http_exchanges. Cleaning them first
    # ensures we don't try to delete already-cascade-deleted records.
    with {:ok, stats} <- cleanup_rule_executions(tenant, stats),
         {:ok, stats} <- cleanup_test_executions(tenant, stats),
         {:ok, stats} <- cleanup_http_exchanges(tenant, stats),
         {:ok, stats} <- cleanup_websocket_sessions(tenant, stats),
         {:ok, stats} <- cleanup_websocket_messages(tenant, stats),
         {:ok, stats} <- cleanup_passthrough_stats(tenant, stats),
         {:ok, stats} <- cleanup_certificate_errors(tenant, stats) do
      enforce_storage_limits(tenant, stats)
    end
  end

  defp cleanup_http_exchanges(tenant, stats) do
    retention_days = tenant.retention_http_exchanges_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      # Delete in batches to avoid memory issues with large datasets
      batch_size = 1000

      {total_deleted, files_deleted, storage_freed} =
        delete_exchanges_in_batches(tenant.id, cutoff_date, batch_size)

      {:ok,
       Map.merge(stats, %{
         http_exchanges_deleted: total_deleted,
         files_deleted: stats.files_deleted + files_deleted,
         storage_freed_mb: stats.storage_freed_mb + storage_freed
       })}
    else
      {:ok, stats}
    end
  end

  defp delete_exchanges_in_batches(tenant_id, cutoff_date, batch_size) do
    delete_exchanges_in_batches(tenant_id, cutoff_date, batch_size, {0, 0, 0.0})
  end

  defp delete_exchanges_in_batches(
         tenant_id,
         cutoff_date,
         batch_size,
         {total_deleted, total_files, total_storage}
       ) do
    # Get a batch of exchanges to delete (IDs only for efficiency)
    batch =
      HttpExchange
      |> Ash.Query.filter(expr(tenant_id == ^tenant_id and requested_at < ^cutoff_date))
      |> Ash.Query.limit(batch_size)
      |> Ash.read!(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

    if batch == [] do
      {total_deleted, total_files, total_storage}
    else
      # Delete files for this batch
      {files_deleted, storage_freed} = delete_exchange_files(batch, tenant_id)

      batch_count = length(batch)

      # Delete the batch
      case Ash.bulk_destroy(batch, :destroy, %{},
             actor: ReactiveProxy.SystemActor.new(),
             return_errors?: true,
             tenant: tenant_id
           ) do
        %{errors: []} ->
          Logger.debug("Deleted batch of #{batch_count} exchanges for tenant #{tenant_id}")
          # Continue with next batch
          delete_exchanges_in_batches(
            tenant_id,
            cutoff_date,
            batch_size,
            {total_deleted + batch_count, total_files + files_deleted,
             total_storage + storage_freed}
          )

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error(
            "Failed to delete #{length(errors)} exchanges in batch: #{inspect(Enum.take(errors, 3))}"
          )

          # Continue anyway with partial count
          delete_exchanges_in_batches(
            tenant_id,
            cutoff_date,
            batch_size,
            {total_deleted + batch_count - length(errors), total_files + files_deleted,
             total_storage + storage_freed}
          )

        _ ->
          # Success
          delete_exchanges_in_batches(
            tenant_id,
            cutoff_date,
            batch_size,
            {total_deleted + batch_count, total_files + files_deleted,
             total_storage + storage_freed}
          )
      end
    end
  end

  defp cleanup_websocket_sessions(tenant, stats) do
    retention_days = tenant.retention_websocket_sessions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      total_deleted =
        delete_in_batches(
          WebSocketSession,
          expr(tenant_id == ^tenant.id and connected_at < ^cutoff_date),
          tenant.id,
          "WebSocket sessions"
        )

      {:ok, Map.put(stats, :websocket_sessions_deleted, total_deleted)}
    else
      {:ok, stats}
    end
  end

  defp cleanup_websocket_messages(tenant, stats) do
    # Use same retention as sessions (messages are typically cleaned with sessions via CASCADE)
    # But also clean orphaned messages older than retention period
    retention_days = tenant.retention_websocket_sessions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      # First get session IDs for this tenant
      session_ids =
        WebSocketSession
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id))
        |> Ash.Query.select([:id])
        |> Ash.read!(actor: ReactiveProxy.SystemActor.new(), tenant: tenant.id)
        |> Enum.map(& &1.id)

      {total_deleted, files_deleted, storage_freed} =
        if session_ids == [] do
          {0, 0, 0.0}
        else
          delete_messages_in_batches(session_ids, cutoff_date)
        end

      {:ok,
       Map.merge(stats, %{
         websocket_messages_deleted: total_deleted,
         files_deleted: stats.files_deleted + files_deleted,
         storage_freed_mb: stats.storage_freed_mb + storage_freed
       })}
    else
      {:ok, stats}
    end
  end

  defp delete_messages_in_batches(session_ids, cutoff_date, acc \\ {0, 0, 0.0}) do
    {total_deleted, total_files, total_storage} = acc
    batch_size = 1000

    batch =
      WebSocketMessage
      |> Ash.Query.filter(expr(session_id in ^session_ids and timestamp < ^cutoff_date))
      |> Ash.Query.limit(batch_size)
      |> Ash.read!(actor: ReactiveProxy.SystemActor.new())

    if batch == [] do
      {total_deleted, total_files, total_storage}
    else
      batch_count = length(batch)

      # Delete any files associated with these messages before deleting the records
      {files_deleted, storage_freed} = delete_websocket_message_files(batch)

      case Ash.bulk_destroy(batch, :destroy, %{},
             actor: ReactiveProxy.SystemActor.new(),
             return_errors?: true
           ) do
        %{errors: []} ->
          Logger.debug(
            "Deleted batch of #{batch_count} WebSocket messages (#{files_deleted} files)"
          )

          delete_messages_in_batches(
            session_ids,
            cutoff_date,
            {total_deleted + batch_count, total_files + files_deleted,
             total_storage + storage_freed}
          )

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error(
            "Failed to delete #{length(errors)} WebSocket messages in batch: #{inspect(Enum.take(errors, 3))}"
          )

          delete_messages_in_batches(
            session_ids,
            cutoff_date,
            {total_deleted + batch_count - length(errors), total_files + files_deleted,
             total_storage + storage_freed}
          )

        _ ->
          delete_messages_in_batches(
            session_ids,
            cutoff_date,
            {total_deleted + batch_count, total_files + files_deleted,
             total_storage + storage_freed}
          )
      end
    end
  end

  # Delete files associated with WebSocket messages that have payload_file_path set
  defp delete_websocket_message_files(messages) do
    Enum.reduce(messages, {0, 0.0}, fn message, {files, storage} ->
      if message.payload_file_path && message.payload_file_path != "" do
        case delete_file_and_get_size(message.payload_file_path) do
          {:ok, size_mb} -> {files + 1, storage + size_mb}
          {:error, _} -> {files, storage}
        end
      else
        {files, storage}
      end
    end)
  end

  defp cleanup_rule_executions(tenant, stats) do
    retention_days = tenant.retention_rule_executions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      total_deleted =
        delete_in_batches(
          RuleExecution,
          expr(tenant_id == ^tenant.id and inserted_at < ^cutoff_date),
          tenant.id,
          "rule executions"
        )

      {:ok, Map.put(stats, :rule_executions_deleted, total_deleted)}
    else
      {:ok, stats}
    end
  end

  defp cleanup_passthrough_stats(tenant, stats) do
    retention_days = tenant.retention_passthrough_stats_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      total_deleted =
        delete_in_batches(
          PassthroughStats,
          expr(tenant_id == ^tenant.id and period_start < ^cutoff_date),
          tenant.id,
          "passthrough stats"
        )

      {:ok, Map.put(stats, :passthrough_stats_deleted, total_deleted)}
    else
      {:ok, stats}
    end
  end

  defp cleanup_certificate_errors(tenant, stats) do
    retention_days = tenant.retention_certificate_errors_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      total_deleted =
        delete_in_batches(
          CertificateError,
          expr(tenant_id == ^tenant.id and occurred_at < ^cutoff_date),
          tenant.id,
          "certificate errors"
        )

      {:ok, Map.put(stats, :certificate_errors_deleted, total_deleted)}
    else
      {:ok, stats}
    end
  end

  defp cleanup_test_executions(tenant, stats) do
    retention_days = tenant.retention_test_executions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      total_deleted =
        delete_in_batches(
          TestExecution,
          expr(tenant_id == ^tenant.id and inserted_at < ^cutoff_date),
          tenant.id,
          "test executions"
        )

      {:ok, Map.put(stats, :test_executions_deleted, total_deleted)}
    else
      {:ok, stats}
    end
  end

  # Generic batched deletion helper
  defp delete_in_batches(resource, filter_expr, tenant_id, resource_name, total_deleted \\ 0) do
    batch_size = 1000

    batch =
      resource
      |> Ash.Query.filter(^filter_expr)
      |> Ash.Query.limit(batch_size)
      |> Ash.read!(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

    if batch == [] do
      total_deleted
    else
      batch_count = length(batch)

      case Ash.bulk_destroy(batch, :destroy, %{},
             actor: ReactiveProxy.SystemActor.new(),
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

          delete_in_batches(
            resource,
            filter_expr,
            tenant_id,
            resource_name,
            total_deleted + batch_count - length(errors)
          )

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

  defp enforce_storage_limits(_tenant, stats) do
    # Size-based cleanup not yet implemented - see TODO.md "Maybe/Future Ideas"
    {:ok, stats}
  end

  defp delete_exchange_files(exchanges, tenant_id) do
    # Get all file paths used by mocks for this tenant
    mock_file_paths = get_mock_file_paths(tenant_id)

    files_deleted = 0
    storage_freed_mb = 0.0

    # For each exchange, check if files should be deleted
    {files_deleted, storage_freed_mb} =
      Enum.reduce(exchanges, {files_deleted, storage_freed_mb}, fn exchange, {files, storage} ->
        {new_files, new_storage} = delete_exchange_file_if_safe(exchange, mock_file_paths)
        {files + new_files, storage + new_storage}
      end)

    {files_deleted, storage_freed_mb}
  end

  # Mock resource has been removed, so no mock file paths to protect
  defp get_mock_file_paths(_tenant_id) do
    MapSet.new()
  end

  defp delete_exchange_file_if_safe(exchange, mock_file_paths) do
    files_deleted = 0
    storage_freed = 0.0

    # Check request body file
    {files_deleted, storage_freed} =
      if exchange.request_body_file_path &&
           !MapSet.member?(mock_file_paths, exchange.request_body_file_path) do
        case delete_file_and_get_size(exchange.request_body_file_path) do
          {:ok, size_mb} -> {files_deleted + 1, storage_freed + size_mb}
          {:error, _} -> {files_deleted, storage_freed}
        end
      else
        {files_deleted, storage_freed}
      end

    # Check response body file
    {files_deleted, storage_freed} =
      if exchange.response_body_file_path &&
           !MapSet.member?(mock_file_paths, exchange.response_body_file_path) do
        case delete_file_and_get_size(exchange.response_body_file_path) do
          {:ok, size_mb} -> {files_deleted + 1, storage_freed + size_mb}
          {:error, _} -> {files_deleted, storage_freed}
        end
      else
        {files_deleted, storage_freed}
      end

    {files_deleted, storage_freed}
  end

  defp delete_file_and_get_size(file_path) do
    case File.stat(file_path) do
      {:ok, %{size: size}} ->
        case File.rm(file_path) do
          :ok ->
            size_mb = size / (1024 * 1024)
            {:ok, size_mb}

          {:error, reason} ->
            Logger.error("Failed to delete file #{file_path}: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, :enoent} ->
        # File doesn't exist, that's fine
        {:ok, 0.0}

      {:error, reason} ->
        Logger.error("Failed to stat file #{file_path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp record_cleanup_stats(tenant_id, stats, duration, status, error_details \\ nil) do
    result =
      CleanupStats
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        cleanup_date: Date.utc_today(),
        http_exchanges_deleted: Map.get(stats, :http_exchanges_deleted, 0),
        websocket_sessions_deleted: Map.get(stats, :websocket_sessions_deleted, 0),
        websocket_messages_deleted: Map.get(stats, :websocket_messages_deleted, 0),
        rule_executions_deleted: Map.get(stats, :rule_executions_deleted, 0),
        passthrough_stats_deleted: Map.get(stats, :passthrough_stats_deleted, 0),
        certificate_errors_deleted: Map.get(stats, :certificate_errors_deleted, 0),
        test_executions_deleted: Map.get(stats, :test_executions_deleted, 0),
        files_deleted: Map.get(stats, :files_deleted, 0),
        storage_freed_mb: Map.get(stats, :storage_freed_mb, 0.0),
        duration_seconds: duration,
        status: status,
        error_details: error_details
      })
      |> Ash.create(actor: ReactiveProxy.SystemActor.new())

    case result do
      {:ok, cleanup_stat} ->
        {:ok, cleanup_stat}

      {:error, error} ->
        Logger.error("Failed to record cleanup stats for tenant #{tenant_id}: #{inspect(error)}")

        {:error, error}
    end
  end
end
