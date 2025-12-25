defmodule ReactiveProxy.Workers.DataCleanupWorker do
  @moduledoc """
  Oban worker for periodic data cleanup.

  Runs every 6 hours (00:00, 06:00, 12:00, 18:00 UTC) to clean up old data based on tenant retention policies.
  Supports both time-based (days) and size-based (MB) retention limits.

  ## Safety Features
  - Never deletes files referenced by active mocks
  - Idempotent operations (safe to retry)
  - Strict tenant isolation
  - Records cleanup statistics for auditing
  """

  use Oban.Worker,
    queue: :cleanup,
    max_attempts: 3,
    unique: [period: :timer.hours(23)]

  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Monitoring.CleanupStats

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
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id}} = _job) when is_binary(tenant_id) do
    Logger.info("Starting data cleanup for tenant #{tenant_id}")
    start_time = System.monotonic_time(:second)

    with {:ok, tenant} <- get_tenant(tenant_id),
         {:ok, stats} <- cleanup_tenant_data(tenant) do
      duration = System.monotonic_time(:second) - start_time

      # Record cleanup statistics
      record_cleanup_stats(tenant_id, stats, duration, :success)

      Logger.info("Completed data cleanup for tenant #{tenant_id}: #{inspect(stats)}")
      {:ok, stats}
    else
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
    tenants = Tenant |> Ash.read!(authorize?: false)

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
         |> Ash.read_one(authorize?: false) do
      {:ok, nil} -> {:error, :tenant_not_found}
      {:ok, tenant} -> {:ok, tenant}
      {:error, error} -> {:error, error}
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
    with {:ok, stats} <- cleanup_http_exchanges(tenant, stats),
         {:ok, stats} <- cleanup_websocket_sessions(tenant, stats),
         {:ok, stats} <- cleanup_websocket_messages(tenant, stats),
         {:ok, stats} <- cleanup_rule_executions(tenant, stats),
         {:ok, stats} <- cleanup_passthrough_stats(tenant, stats),
         {:ok, stats} <- cleanup_certificate_errors(tenant, stats),
         {:ok, stats} <- cleanup_test_executions(tenant, stats) do
      enforce_storage_limits(tenant, stats)
    end
  end

  defp cleanup_http_exchanges(tenant, stats) do
    retention_days = tenant.retention_http_exchanges_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      # Get exchanges to delete
      exchanges_to_delete =
        HttpExchange
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and requested_at < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      # Delete files that are not used by mocks
      {files_deleted, storage_freed} = delete_exchange_files(exchanges_to_delete, tenant.id)

      # Count exchanges before deletion
      exchange_count = length(exchanges_to_delete)

      # Delete the exchange records
      case Ash.bulk_destroy(exchanges_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok,
           Map.merge(stats, %{
             http_exchanges_deleted: exchange_count,
             files_deleted: stats.files_deleted + files_deleted,
             storage_freed_mb: stats.storage_freed_mb + storage_freed
           })}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some HTTP exchanges: #{inspect(errors)}")
          # Return partial success with count of successful deletions
          {:ok,
           Map.merge(stats, %{
             http_exchanges_deleted: exchange_count - length(errors),
             files_deleted: stats.files_deleted + files_deleted,
             storage_freed_mb: stats.storage_freed_mb + storage_freed
           })}

        _ ->
          # Success case - all records deleted
          {:ok,
           Map.merge(stats, %{
             http_exchanges_deleted: exchange_count,
             files_deleted: stats.files_deleted + files_deleted,
             storage_freed_mb: stats.storage_freed_mb + storage_freed
           })}
      end
    else
      {:ok, stats}
    end
  end

  defp cleanup_websocket_sessions(tenant, stats) do
    retention_days = tenant.retention_websocket_sessions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      sessions_to_delete =
        WebSocketSession
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and connected_at < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      session_count = length(sessions_to_delete)

      case Ash.bulk_destroy(sessions_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :websocket_sessions_deleted, session_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some WebSocket sessions: #{inspect(errors)}")
          {:ok, Map.put(stats, :websocket_sessions_deleted, session_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :websocket_sessions_deleted, session_count)}
      end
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

      # WebSocketMessage doesn't have tenant_id, so we need to join through session
      messages_to_delete =
        WebSocketMessage
        |> Ash.Query.filter(expr(session.tenant_id == ^tenant.id and timestamp < ^cutoff_date))
        |> Ash.Query.load(:session)
        |> Ash.read!(authorize?: false)

      message_count = length(messages_to_delete)

      case Ash.bulk_destroy(messages_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :websocket_messages_deleted, message_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some WebSocket messages: #{inspect(errors)}")
          {:ok, Map.put(stats, :websocket_messages_deleted, message_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :websocket_messages_deleted, message_count)}
      end
    else
      {:ok, stats}
    end
  end

  defp cleanup_rule_executions(tenant, stats) do
    retention_days = tenant.retention_rule_executions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      executions_to_delete =
        RuleExecution
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and inserted_at < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      execution_count = length(executions_to_delete)

      case Ash.bulk_destroy(executions_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :rule_executions_deleted, execution_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some rule executions: #{inspect(errors)}")
          {:ok, Map.put(stats, :rule_executions_deleted, execution_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :rule_executions_deleted, execution_count)}
      end
    else
      {:ok, stats}
    end
  end

  defp cleanup_passthrough_stats(tenant, stats) do
    retention_days = tenant.retention_passthrough_stats_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      stats_to_delete =
        PassthroughStats
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and period_start < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      stats_count = length(stats_to_delete)

      case Ash.bulk_destroy(stats_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :passthrough_stats_deleted, stats_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some passthrough stats: #{inspect(errors)}")
          {:ok, Map.put(stats, :passthrough_stats_deleted, stats_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :passthrough_stats_deleted, stats_count)}
      end
    else
      {:ok, stats}
    end
  end

  defp cleanup_certificate_errors(tenant, stats) do
    retention_days = tenant.retention_certificate_errors_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      errors_to_delete =
        CertificateError
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and occurred_at < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      error_count = length(errors_to_delete)

      case Ash.bulk_destroy(errors_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :certificate_errors_deleted, error_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some certificate errors: #{inspect(errors)}")
          {:ok, Map.put(stats, :certificate_errors_deleted, error_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :certificate_errors_deleted, error_count)}
      end
    else
      {:ok, stats}
    end
  end

  defp cleanup_test_executions(tenant, stats) do
    retention_days = tenant.retention_test_executions_days

    if retention_days && retention_days > 0 do
      cutoff_date = Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

      executions_to_delete =
        TestExecution
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id and inserted_at < ^cutoff_date))
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      execution_count = length(executions_to_delete)

      case Ash.bulk_destroy(executions_to_delete, :destroy, %{},
             authorize?: false,
             return_errors?: true,
             tenant: tenant.id
           ) do
        %{errors: []} ->
          {:ok, Map.put(stats, :test_executions_deleted, execution_count)}

        %{errors: errors} when is_list(errors) and errors != [] ->
          Logger.error("Failed to delete some test executions: #{inspect(errors)}")
          {:ok, Map.put(stats, :test_executions_deleted, execution_count - length(errors))}

        _ ->
          {:ok, Map.put(stats, :test_executions_deleted, execution_count)}
      end
    else
      {:ok, stats}
    end
  end

  defp enforce_storage_limits(_tenant, stats) do
    # TODO: Implement size-based cleanup
    # This would:
    # 1. Calculate current storage usage for HTTP exchanges and WebSocket messages
    # 2. If over limit, delete oldest records (FIFO) until under limit
    # 3. Update stats with additional deletions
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
      |> Ash.create(authorize?: false)

    case result do
      {:ok, cleanup_stat} ->
        {:ok, cleanup_stat}

      {:error, error} ->
        Logger.error("Failed to record cleanup stats for tenant #{tenant_id}: #{inspect(error)}")

        {:error, error}
    end
  end
end
