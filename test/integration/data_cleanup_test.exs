defmodule ReactiveProxy.Integration.DataCleanupTest do
  @moduledoc """
  Integration tests for the DataCleanupWorker.

  Tests the complete cleanup workflow including:
  - Worker job processing
  - Statistics recording
  - Error handling
  """

  use ReactiveProxy.DataCase

  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Monitoring.CleanupStats
  alias ReactiveProxy.Workers.DataCleanupWorker

  describe "perform/1 with tenant_id" do
    setup do
      # Create a test tenant with retention policies
      # Note: http_exchanges uses http_exchanges_retention_weeks (partition-based cleanup)
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Test Tenant",
          http_exchanges_retention_weeks: 4,
          retention_websocket_sessions_days: 30,
          retention_rule_executions_days: 30,
          retention_passthrough_stats_days: 30,
          retention_certificate_errors_days: 30
        })
        |> Ash.create!(authorize?: false)

      %{tenant: tenant}
    end

    test "records cleanup statistics on success", %{tenant: tenant} do
      # Run cleanup
      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Verify stats structure
      # Note: http_exchanges cleanup is now handled by PartitionCleanupWorker
      assert is_integer(stats.websocket_sessions_deleted)
      assert is_integer(stats.rule_executions_deleted)
      assert is_integer(stats.passthrough_stats_deleted)
      assert is_integer(stats.certificate_errors_deleted)
      assert is_integer(stats.files_deleted)
      assert is_float(stats.storage_freed_mb)

      # Verify cleanup stats recorded in database
      cleanup_stats =
        CleanupStats
        |> Ash.Query.filter(expr(tenant_id == ^tenant.id))
        |> Ash.read!(authorize?: false)

      assert length(cleanup_stats) == 1
      cleanup_stat = hd(cleanup_stats)

      assert cleanup_stat.tenant_id == tenant.id
      assert cleanup_stat.cleanup_date == Date.utc_today()
      assert cleanup_stat.status == :success
      assert is_integer(cleanup_stat.duration_seconds)
      assert cleanup_stat.duration_seconds >= 0
    end

    test "handles tenant with no retention policies (cleanup disabled)", %{tenant: tenant} do
      # Update tenant to disable all cleanup
      # Note: http_exchanges_retention_weeks cannot be nil, only the *_days fields can be nil
      tenant =
        tenant
        |> Ash.Changeset.for_update(:update, %{
          retention_websocket_sessions_days: nil,
          retention_rule_executions_days: nil,
          retention_passthrough_stats_days: nil,
          retention_certificate_errors_days: nil
        })
        |> Ash.update!(authorize?: false)

      # Run cleanup
      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Verify stats show zero deletions
      # Note: http_exchanges cleanup is now handled by PartitionCleanupWorker
      assert stats.websocket_sessions_deleted == 0
      assert stats.rule_executions_deleted == 0
      assert stats.passthrough_stats_deleted == 0
      assert stats.certificate_errors_deleted == 0
    end

    test "records error details on failure" do
      # Use non-existent tenant
      fake_tenant_id = Ash.UUID.generate()

      assert {:error, :tenant_not_found} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => fake_tenant_id}})
    end
  end

  describe "cleanup interval checking" do
    setup do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Interval Test Tenant",
          http_exchanges_retention_weeks: 4,
          cleanup_interval_hours: 6
        })
        |> Ash.create!(authorize?: false)

      %{tenant: tenant}
    end

    test "skips cleanup when interval hasn't passed", %{tenant: tenant} do
      # Run cleanup first time - should succeed
      {:ok, _stats} =
        DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Run cleanup again immediately - should be skipped
      result = DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert result == :ok
    end

    test "allows manual trigger to bypass interval check", %{tenant: tenant} do
      # Run cleanup first time
      {:ok, _stats} =
        DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Manual trigger should still run even though interval hasn't passed
      {:ok, stats} =
        DataCleanupWorker.perform(%Oban.Job{
          args: %{"tenant_id" => tenant.id, "manual_trigger" => true}
        })

      assert is_map(stats)
    end

    test "runs cleanup when no previous cleanup exists", %{tenant: tenant} do
      # First cleanup should run immediately
      {:ok, stats} =
        DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert is_map(stats)
    end

    test "uses default interval when tenant has no interval configured" do
      # Create tenant without cleanup_interval_hours
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "No Interval Tenant",
          http_exchanges_retention_weeks: 4
        })
        |> Ash.create!(authorize?: false)

      # First cleanup should succeed
      {:ok, _stats} =
        DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Second cleanup should be skipped (default 1 hour interval)
      result = DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})
      assert result == :ok
    end
  end

  describe "perform/1 with empty args (cron trigger)" do
    test "queues cleanup jobs for all tenants" do
      # Create multiple tenants
      tenant1 =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Tenant 1"})
        |> Ash.create!(authorize?: false)

      tenant2 =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Tenant 2"})
        |> Ash.create!(authorize?: false)

      # Run cron job
      assert :ok = DataCleanupWorker.perform(%Oban.Job{args: %{}})

      # Verify jobs were queued (in test mode they execute immediately)
      # We can check by looking for CleanupStats records
      stats = CleanupStats |> Ash.read!(authorize?: false)

      tenant_ids = Enum.map(stats, & &1.tenant_id) |> MapSet.new()
      expected_ids = MapSet.new([tenant1.id, tenant2.id])

      # Verify our test tenants have cleanup stats (there may be other tenants from other tests)
      assert MapSet.subset?(expected_ids, tenant_ids),
             "Expected tenant IDs #{inspect(expected_ids)} to be a subset of #{inspect(tenant_ids)}"
    end
  end
end
