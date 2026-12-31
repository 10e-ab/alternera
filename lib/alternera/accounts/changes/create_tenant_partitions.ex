defmodule Alternera.Accounts.Changes.CreateTenantPartitions do
  @moduledoc """
  Ash change that creates database partitions for a newly created tenant.

  This ensures partitions exist before any traffic is recorded, preventing
  rows from landing in the default partition.

  Creates:
  - Tenant partitions for all partitioned table types
  - Time partitions for the current period and those ahead
    (`Period.default_periods_ahead/1`)

  Runs in an `after_transaction` hook, after the tenant row is committed. By
  default the DDL is spawned as a task so it does not block the request that
  created the tenant. The seeds set `provision_sync: true` in the changeset
  context to run it inline instead: `mix run priv/repo/seeds.exs` exits as
  soon as the script ends, and a queued task never ran, so the primary tenant
  of a fresh install had no partitions and its traffic landed in the catch-all
  default partition (see `GenerateTenantCa` for the same race on the CA).
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Partition.Period

  # All partitioned table types that need tenant partitions
  @table_types Alternera.Partition.Naming.table_types()

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn changeset, result ->
      with {:ok, tenant} <- result,
           :ok <- create_partitions(tenant, sync?(changeset)) do
        result
      end
    end)
  end

  # Inline, in the calling process: the seeds path. Under the SQL sandbox
  # the DDL runs on the owning connection, so a test can assert on it. A
  # failure becomes the action's result: the tenant row is committed, but the
  # caller sees a raise from `Ash.create!` instead of a silently bare tenant,
  # and the next seeds run repairs it.
  defp create_partitions(tenant, true) do
    case create_partitions_for_tenant(tenant.id, Tenant.effective_partition_interval(tenant)) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error, "could not create partitions for tenant #{tenant.id}: #{inspect(errors)}"}
    end
  end

  # Spawned, so the request that created the tenant is not held up by ~70
  # DDL statements (about 490 for an hourly tenant). Skipped under the sandbox: a spawned task does not inherit
  # the sandbox connection, and tenant fixtures come with partitions.
  defp create_partitions(tenant, false) do
    unless using_sandbox_pool?() do
      tenant_id = tenant.id
      interval = Tenant.effective_partition_interval(tenant)

      Task.start(fn ->
        create_partitions_for_tenant(tenant_id, interval)
      end)
    end

    :ok
  end

  defp sync?(changeset), do: Map.get(changeset.context, :provision_sync, false) == true

  defp using_sandbox_pool? do
    repo_config = Application.get_env(:alternera, Alternera.Repo, [])
    Keyword.get(repo_config, :pool) == Ecto.Adapters.SQL.Sandbox
  end

  defp create_partitions_for_tenant(tenant_id, interval) do
    Logger.info(
      "[CreateTenantPartitions] Creating partitions for new tenant #{tenant_id} (interval: #{interval})"
    )

    results =
      for table_type <- @table_types do
        if Manager.parent_table_exists?(table_type) do
          create_partitions_for_table(table_type, tenant_id, interval)
        else
          :ok
        end
      end

    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [] do
      Logger.info(
        "[CreateTenantPartitions] Successfully created partitions for tenant #{tenant_id}"
      )

      :ok
    else
      Logger.error(
        "[CreateTenantPartitions] Some partitions failed to create for tenant #{tenant_id}: #{inspect(errors)}"
      )

      {:error, errors}
    end
  end

  defp create_partitions_for_table(table_type, tenant_id, tenant_interval) do
    interval = Naming.table_interval(table_type, tenant_interval)
    periods_ahead = Period.default_periods_ahead(interval)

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
