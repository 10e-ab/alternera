defmodule ReactiveProxy.Integration.DataCleanupTest do
  @moduledoc """
  Integration tests for the DataCleanupWorker.

  Tests the complete cleanup workflow including:
  - Worker job processing
  - Statistics recording
  - Error handling
  """

  use ReactiveProxy.DataCase

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Monitoring.CleanupStats
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Telemetry.SystemMetricSnapshot
  alias ReactiveProxy.UUIDv7TestHelper
  alias ReactiveProxy.Workers.DataCleanupWorker

  describe "perform/1 with tenant_id" do
    setup do
      # Create a test tenant with retention policies
      # Note: all retention settings now use *_retention format
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Test Tenant",
          http_exchanges_retention: 4,
          websocket_sessions_retention: 4,
          pipeline_executions_retention: 4,
          passthrough_stats_retention: 4,
          certificate_errors_retention: 4
        })
        |> Ash.create!(authorize?: false)

      %{tenant: tenant}
    end

    test "records cleanup statistics on success", %{tenant: tenant} do
      # Run cleanup
      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Verify stats structure
      # Note: All partitioned table cleanup is handled by PartitionCleanupWorker
      # DataCleanupWorker only handles notifications and compiled versions
      assert is_integer(stats.notifications_deleted)
      assert is_integer(stats.files_deleted)
      assert is_float(stats.storage_freed_mb)

      # Verify cleanup stats recorded in database
      cleanup_stats =
        CleanupStats
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert length(cleanup_stats) == 1
      cleanup_stat = hd(cleanup_stats)

      assert cleanup_stat.tenant_id == tenant.id
      assert cleanup_stat.cleanup_date == Date.utc_today()
      assert cleanup_stat.status == :success
      assert is_integer(cleanup_stat.duration_seconds)
      assert cleanup_stat.duration_seconds >= 0
    end

    test "handles tenant with no old data to clean up", %{tenant: tenant} do
      # Note: With partition-based cleanup, retention cannot be disabled (min 1 week).
      # This test verifies cleanup runs successfully when there's no old data to delete.

      # Run cleanup on a newly created tenant with no old data
      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Verify stats show zero deletions since tenant has no old data
      # All partitioned table cleanup is handled by PartitionCleanupWorker
      assert stats.notifications_deleted == 0
      assert stats.files_deleted == 0
      assert stats.storage_freed_mb == 0.0
    end

    test "records error details on failure" do
      # Use non-existent tenant
      fake_tenant_id = Ash.UUID.generate()

      assert {:error, :tenant_not_found} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => fake_tenant_id}})
    end
  end

  describe "manual_job/1" do
    # A manual cleanup takes a fraction of a second. Oban's default uniqueness
    # also counts COMPLETED jobs, so a click a few seconds after a finished
    # cleanup was refused for the rest of the minute. Only a cleanup still
    # waiting or running may block the next one.
    test "is unique only among jobs still waiting or running" do
      unique =
        "88db662f-f514-439a-b1cc-11c0c67085bb"
        |> DataCleanupWorker.manual_job()
        |> Ecto.Changeset.get_change(:unique)

      assert Enum.sort(unique.states) == Enum.sort(Oban.Job.unique_states(:incomplete))
      refute :completed in unique.states
      assert unique.period == :infinity
    end

    test "carries manual_trigger" do
      changeset = DataCleanupWorker.manual_job("88db662f-f514-439a-b1cc-11c0c67085bb")

      assert Ecto.Changeset.get_change(changeset, :args) == %{
               tenant_id: "88db662f-f514-439a-b1cc-11c0c67085bb",
               manual_trigger: true
             }
    end
  end

  describe "cleanup interval checking" do
    setup do
      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Interval Test Tenant",
          http_exchanges_retention: 4,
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
          http_exchanges_retention: 4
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
      # CleanupStats is multitenant; read per-tenant and verify each has at least one record.
      tenant1_stats = CleanupStats |> Ash.read!(authorize?: false, tenant: tenant1.id)
      tenant2_stats = CleanupStats |> Ash.read!(authorize?: false, tenant: tenant2.id)

      assert tenant1_stats != [],
             "Expected tenant1 (#{tenant1.id}) to have cleanup stats after cron run"

      assert tenant2_stats != [],
             "Expected tenant2 (#{tenant2.id}) to have cleanup stats after cron run"
    end

    test "prunes system_metric_snapshots past the installation retention default" do
      # Feature 033: this table is installation-global and UNPARTITIONED, so
      # PartitionCleanupWorker (which prunes by dropping per-tenant partitions)
      # cannot reach it. Without this path the table would grow forever — one
      # row per node per minute.
      weeks = Defaults.performance_metrics_retention_default()

      stale =
        system_snapshot_at!(DateTime.add(DateTime.utc_now(), -(weeks * 7 + 2) * 86_400, :second))

      fresh = system_snapshot_at!(DateTime.utc_now())

      assert :ok = DataCleanupWorker.perform(%Oban.Job{args: %{}})

      ids = SystemMetricSnapshot |> Ash.read!(authorize?: false) |> Enum.map(& &1.id)

      refute stale in ids, "a snapshot older than the retention window must be pruned"
      assert fresh in ids, "a snapshot inside the retention window must survive"
    end

    # Rows are pruned by their UUIDv7 id (time-ordered), so the id — not
    # `snapshot_at` — is what has to be backdated.
    defp system_snapshot_at!(datetime) do
      snapshot =
        SystemMetricSnapshot
        |> Ash.Changeset.for_create(:create, %{
          node: "test@127.0.0.1",
          snapshot_at: datetime,
          interval_seconds: 60
        })
        |> Ash.Changeset.force_change_attribute(
          :id,
          UUIDv7TestHelper.uuid7_from_datetime(datetime)
        )
        |> Ash.create!(authorize?: false)

      snapshot.id
    end
  end
end
