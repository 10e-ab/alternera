defmodule ReactiveProxy.Workers.PartitionMaintenanceWorkerTest do
  @moduledoc """
  Regression test for the partition maintenance worker.

  Reproduces the disaster where the worker silently failed every run for ~7 weeks
  with `DBConnection.EncodeError: Postgrex expected a binary of 16 bytes, got
  "019df048-dc00-7000-8000-000000000000"` — the UUIDv7 partition bounds were
  passed as strings instead of 16-byte UUID binaries, so Postgrex rejected them
  before any rows could be moved out of the default partition.
  """

  use ReactiveProxy.DataCase, async: false

  @moduletag :integration

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo
  alias ReactiveProxy.UUIDv7TestHelper
  alias ReactiveProxy.Workers.DataCleanupWorker
  alias ReactiveProxy.Workers.PartitionCleanupWorker
  alias ReactiveProxy.Workers.PartitionMaintenanceWorker

  describe "move_misrouted_rows_for_table/1" do
    test "moves rows from the default partition into a fresh tenant partition without DBConnection.EncodeError" do
      tenant = create_tenant!()

      # Sandbox-mode tenant creation skips the CreateTenantPartitions hook,
      # so this tenant has no per-tenant partition. Inserting into the parent
      # routes the row to http_exchanges_default_partition — exactly the state
      # production was in after the 2026-03-21 repartition migration.
      row_id = insert_row_in_default!(tenant.id)
      assert partition_of(row_id) == "http_exchanges_default_partition"

      # Before the fix this call exploded with DBConnection.EncodeError because
      # uuid_start/uuid_end were UUIDv7 strings, not 16-byte binaries.
      assert {:ok, moved} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)

      assert moved >= 1

      # Row should now live in the tenant's partition, not the default catch-all.
      tenant_partition_prefix = Naming.tenant_partition_name(:http_exchanges, tenant.id)
      actual_partition = partition_of(row_id)

      assert String.starts_with?(actual_partition, tenant_partition_prefix),
             "expected row to land in a partition under #{tenant_partition_prefix}, got #{actual_partition}"

      refute actual_partition == "http_exchanges_default_partition"
    end

    test "returns {:ok, 0} when the default partition is empty" do
      # Empty default partition path also exercises the parameter binding —
      # the count query runs even when no rows match.
      assert {:ok, 0} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)
    end

    test "handles performance_metrics rows with UUIDv4 ids (uuid_extract_timestamp returns NULL)" do
      # Disaster #3: performance_metric_snapshots uses Ash's uuid_primary_key
      # which generates UUIDv4 ids. uuid_extract_timestamp(uuidv4_id) returns
      # NULL, and before this fix the worker called Period.from_date(:week, nil)
      # and crashed every run, blocking maintenance for all other tables too.
      tenant = create_tenant!()
      insert_perf_metrics_row!(tenant.id)

      assert {:ok, _} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:performance_metrics)
    end
  end

  describe "Oban unique scope (cron-tick regression)" do
    # Production disaster #2: when Oban.Plugins.Cron enqueued sibling workers
    # in the same :maintenance queue within one transaction, the previous
    # unique config (`fields: [:queue]` and `fields: [:args, :queue]` without
    # :worker) caused the second/third insert's uniqueness check to find the
    # first worker's row and silently mark it as a conflict. As a result,
    # PartitionCleanupWorker never enqueued via cron — for months — and
    # retention cleanup never ran.

    test "PartitionMaintenanceWorker insert is not blocked by an existing DataCleanupWorker job" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, dc} = DataCleanupWorker.new(%{}) |> Oban.insert()
        refute dc.conflict?, "data cleanup baseline insert should not conflict"

        {:ok, mw} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()

        refute mw.conflict?,
               "maintenance worker should be enqueued as a new job — its unique config must scope by :worker"

        assert mw.worker == "ReactiveProxy.Workers.PartitionMaintenanceWorker"
      end)
    end

    test "PartitionCleanupWorker insert is not blocked by PartitionMaintenanceWorker in same queue" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, mw} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()
        refute mw.conflict?

        {:ok, cw} = PartitionCleanupWorker.new(%{}) |> Oban.insert()

        refute cw.conflict?,
               "cleanup worker should be enqueued as a new job — its unique config must scope by :worker"

        assert cw.worker == "ReactiveProxy.Workers.PartitionCleanupWorker"
      end)
    end

    test "PartitionMaintenanceWorker still dedupes against its own duplicate insert" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, first} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()
        refute first.conflict?

        {:ok, second} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()

        assert second.conflict?,
               "intra-worker uniqueness must still hold — only one maintenance job per period"
      end)
    end
  end

  describe "perform/1 end-to-end" do
    test "runs to completion without crashing when rows exist in the default partition" do
      tenant = create_tenant!()
      _row_id = insert_row_in_default!(tenant.id)

      # This is the exact entry point Oban invokes. Pre-fix, it bubbled up the
      # encode error and Oban discarded the job after 3 attempts.
      assert :ok = PartitionMaintenanceWorker.perform(%Oban.Job{args: %{}})
    end
  end

  # --- Helpers ---

  defp create_tenant!() do
    Tenant
    |> Ash.Changeset.for_create(:create, %{
      name: "Partition Maintenance Test #{System.unique_integer([:positive])}"
    })
    |> Ash.create!(authorize?: false)
  end

  # Inserts a minimal http_exchanges row via raw SQL. Because no tenant
  # partition exists, the row routes to http_exchanges_default_partition.
  defp insert_row_in_default!(tenant_id) do
    id = UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
    {:ok, id_bin} = Ecto.UUID.dump(id)
    {:ok, tenant_bin} = Ecto.UUID.dump(tenant_id)

    {:ok, _} =
      Repo.query(
        """
        INSERT INTO http_exchanges (id, tenant_id, method, url)
        VALUES ($1, $2, 'GET', 'https://example.test/partition-maintenance')
        """,
        [id_bin, tenant_bin]
      )

    id
  end

  # Inserts a performance_metric_snapshots row with a UUIDv4 id, matching
  # what Ash's `uuid_primary_key` produces in production.
  defp insert_perf_metrics_row!(tenant_id) do
    {:ok, id_bin} = Ecto.UUID.dump(Ecto.UUID.generate())
    {:ok, tenant_bin} = Ecto.UUID.dump(tenant_id)

    {:ok, _} =
      Repo.query(
        """
        INSERT INTO performance_metric_snapshots (id, tenant_id, snapshot_at, interval_seconds)
        VALUES ($1, $2, now() AT TIME ZONE 'utc', 60)
        """,
        [id_bin, tenant_bin]
      )

    :ok
  end

  defp partition_of(row_id) do
    {:ok, id_bin} = Ecto.UUID.dump(row_id)

    {:ok, %{rows: [[partition]]}} =
      Repo.query(
        "SELECT tableoid::regclass::text FROM http_exchanges WHERE id = $1",
        [id_bin]
      )

    partition
  end
end
