defmodule ReactiveProxy.Accounts.Changes.CreateTenantPartitions do
  @moduledoc """
  Ash change that creates database partitions for a newly created tenant.

  This ensures partitions exist before any traffic is recorded, preventing
  rows from landing in the default partition.

  Creates:
  - Tenant partitions for all partitioned table types
  - Week partitions for the current week and 4 weeks ahead
  """

  use Ash.Resource.Change

  require Logger

  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Period

  # All partitioned table types that need tenant partitions
  @table_types [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :rule_executions,
    :test_executions,
    :passthrough_stats,
    :certificate_errors,
    :performance_metrics,
    :inbound_connections,
    :outbound_connections
  ]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, tenant ->
      tenant_id = tenant.id
      interval = tenant.partition_interval || :week

      # Skip async partition creation in test environment (sandbox mode)
      # Tests use pre-existing tenant fixtures with partitions already created
      # Spawned tasks don't inherit the sandbox connection, causing ownership errors
      unless using_sandbox_pool?() do
        # Run partition creation asynchronously to not block tenant creation
        # but log any errors that occur
        Task.start(fn ->
          create_partitions_for_tenant(tenant_id, interval)
        end)
      end

      {:ok, tenant}
    end)
  end

  defp using_sandbox_pool? do
    repo_config = Application.get_env(:reactive_proxy, ReactiveProxy.Repo, [])
    Keyword.get(repo_config, :pool) == Ecto.Adapters.SQL.Sandbox
  end

  defp create_partitions_for_tenant(tenant_id, interval) do
    Logger.info(
      "[CreateTenantPartitions] Creating partitions for new tenant #{tenant_id} (interval: #{interval})"
    )

    periods_ahead = Period.default_periods_ahead(interval)

    results =
      for table_type <- @table_types do
        if Manager.parent_table_exists?(table_type) do
          create_partitions_for_table(table_type, tenant_id, interval, periods_ahead)
        else
          :ok
        end
      end

    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [] do
      Logger.info(
        "[CreateTenantPartitions] Successfully created partitions for tenant #{tenant_id}"
      )
    else
      Logger.error(
        "[CreateTenantPartitions] Some partitions failed to create for tenant #{tenant_id}: #{inspect(errors)}"
      )
    end
  end

  defp create_partitions_for_table(table_type, tenant_id, interval, periods_ahead) do
    with :ok <- Manager.create_tenant_partition(table_type, tenant_id),
         :ok <- Manager.create_default_partition(table_type, tenant_id),
         :ok <-
           Manager.ensure_future_periods(table_type, tenant_id, interval, periods_ahead) do
      Logger.debug(
        "[CreateTenantPartitions] Created #{table_type} partitions for tenant #{tenant_id}"
      )

      :ok
    else
      {:error, reason} = error ->
        Logger.error(
          "[CreateTenantPartitions] Failed to create #{table_type} partition for tenant #{tenant_id}: #{inspect(reason)}"
        )

        error
    end
  end
end
