defmodule ReactiveProxy.Integration.PartitionMaintenanceWorkerTest do
  @moduledoc """
  Regression tests for PartitionMaintenanceWorker's handling of rows that
  cannot be assigned to a time period.

  A row whose `id` is not a UUIDv7 (so `uuid_extract_timestamp(id)` returns
  NULL), or whose period column is NULL, yields a nil date. Previously such a
  "poison pill" row sitting in a default partition made
  `Period.from_date(:week, nil)` raise `FunctionClauseError`, which aborted the
  *entire* maintenance run — including future-partition creation. With creation
  blocked, all new traffic piled into the default partitions (which retention
  never cleans), eventually filling the disk. See the `WHERE ... IS NOT NULL`
  filter and `warn_stranded_rows/2` in `move_misrouted_rows_for_table/1`.
  """
  use ReactiveProxy.DataCase, async: false

  import ExUnit.CaptureLog

  @moduletag :integration

  import ReactiveProxy.PartitionTestHelpers, only: [clear_default_partition!: 1]

  alias ReactiveProxy.Partition.Manager
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxy.Workers.PartitionMaintenanceWorker

  setup do
    # The test env disables logging (`level: :none`); enable warnings so we can
    # assert the skip path emits its diagnostic. This module is async: false.
    # Module-scoped, not `Logger.configure/1`: the primary level is global, so
    # raising it there unmutes every other test and background worker running at
    # the same time, filling the suite output with unrelated lines.
    Logger.put_module_level(ReactiveProxy.Workers.PartitionMaintenanceWorker, :warning)

    on_exit(fn ->
      Logger.delete_module_level(ReactiveProxy.Workers.PartitionMaintenanceWorker)
    end)

    :ok
  end

  describe "move_misrouted_rows_for_table/1 with an undatable row" do
    test "skips a non-UUIDv7 row instead of crashing the maintenance run" do
      default = Naming.default_partition(:http_exchanges)
      # `moved == 0` below needs the poison row to be the ONLY row in the
      # default partition; a developer DB may hold committed leftovers.
      clear_default_partition!(:http_exchanges)

      # v4 UUID => uuid_extract_timestamp(id) is NULL => derived date is nil.
      # A real but unpartitioned tenant makes the row land in the top-level
      # default partition (the one move_misrouted_rows_for_table/1 reads). The
      # tenant must EXIST: rows of deleted tenants are purged, not stranded.
      poison_id = Ecto.UUID.generate()
      tenant = TestHelpers.create_tenant()

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(poison_id), "GET", "https://example.com/poison", uuid_bin(tenant.id)]
        )

      log =
        capture_log(fn ->
          # Before the fix this raised FunctionClauseError in Period.from_date/2.
          assert {:ok, moved} =
                   PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)

          # The undatable row cannot be assigned to a period, so nothing moves.
          assert moved == 0

          # The stranded-row warning fires once per table per run, from the
          # run-level sweep (not from move_misrouted_rows_for_table/1, which
          # the check_violation retry also calls).
          assert {:ok, _} = PartitionMaintenanceWorker.move_misrouted_rows()
        end)

      assert log =~ "non-UUIDv7 ids"

      # The row is left in place (skipped), not silently lost.
      assert {:ok, %{rows: [[1]]}} =
               Repo.query("SELECT COUNT(*) FROM #{default} WHERE id = $1", [uuid_bin(poison_id)])
    end
  end

  describe "move_misrouted_rows_for_table/1 with a datable row" do
    test "relocates a valid UUIDv7 row out of the default partition" do
      default = Naming.default_partition(:http_exchanges)
      # `moved == 1` below needs this row to be the ONLY row in the default
      # partition; a developer DB may hold committed leftovers.
      clear_default_partition!(:http_exchanges)

      # Valid UUIDv7 id (has an extractable timestamp) for a real tenant with
      # no partition yet, so it sits in the top-level default and the move path
      # must create the partition and relocate it. Exercises the bound-param
      # UUID encoding (regression: string UUID passed where binary was required).
      # A row of a NONEXISTENT tenant would be purged instead — see the
      # "deleted tenant" test below.
      good_id = ReactiveProxy.UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
      tenant = TestHelpers.create_tenant()

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(good_id), "GET", "https://example.com/ok", uuid_bin(tenant.id)]
        )

      capture_log(fn ->
        assert {:ok, moved} =
                 PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)

        assert moved == 1
      end)

      # Row no longer in the default partition — it was routed to a real partition.
      assert {:ok, %{rows: [[0]]}} =
               Repo.query("SELECT COUNT(*) FROM #{default} WHERE id = $1", [uuid_bin(good_id)])
    end
  end

  describe "run_maintenance/0 resilience" do
    test "completes (creating partitions) even when a poison row is present" do
      default = Naming.default_partition(:http_exchanges)
      poison_id = Ecto.UUID.generate()
      orphan_tenant = Ecto.UUID.generate()

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(poison_id), "GET", "https://example.com/poison", uuid_bin(orphan_tenant)]
        )

      # Must not raise; the SQL-level NULL-date filter keeps the poison row
      # out of the move phase so the run proceeds to partition creation.
      capture_log(fn ->
        assert :ok = PartitionMaintenanceWorker.run_maintenance()
      end)
    end
  end

  describe "move_misrouted_rows_for_table/1 with a deleted tenant" do
    test "purges the rows instead of re-homing them, and never recreates the partition" do
      default = Naming.default_partition(:http_exchanges)
      clear_default_partition!(:http_exchanges)

      # A row of a tenant that no longer exists: re-homing it would recreate
      # the deleted tenant's partition subtree, which nothing would ever drop.
      good_id = ReactiveProxy.UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
      deleted_tenant = Ecto.UUID.generate()
      partition = Naming.tenant_partition_name(:http_exchanges, deleted_tenant)

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(good_id), "GET", "https://example.com/gone", uuid_bin(deleted_tenant)]
        )

      log =
        capture_log(fn ->
          assert {:ok, 0} =
                   PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)
        end)

      assert log =~ "tenants that no longer exist"

      assert {:ok, %{rows: [[0]]}} =
               Repo.query("SELECT COUNT(*) FROM #{default} WHERE id = $1", [uuid_bin(good_id)])

      refute relation_exists?(partition)
    end

    test "create_tenant_partition_for_live_tenant/2 refuses a tenant that is gone" do
      deleted_tenant = Ecto.UUID.generate()
      partition = Naming.tenant_partition_name(:http_exchanges, deleted_tenant)

      assert {:error, :tenant_not_found} =
               Manager.create_tenant_partition_for_live_tenant(:http_exchanges, deleted_tenant)

      refute relation_exists?(partition)

      # A live tenant still gets its partition.
      tenant = TestHelpers.create_tenant()

      assert :ok = Manager.create_tenant_partition_for_live_tenant(:http_exchanges, tenant.id)
      assert relation_exists?(Naming.tenant_partition_name(:http_exchanges, tenant.id))
    end
  end

  defp relation_exists?(name) do
    %{rows: [[exists]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)", [name])

    exists
  end

  defp uuid_bin(uuid) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    bin
  end
end
