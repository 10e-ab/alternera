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

  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Repo
  alias ReactiveProxy.Workers.PartitionMaintenanceWorker

  setup do
    # The test env disables logging (`level: :none`); enable warnings so we can
    # assert the skip path emits its diagnostic. This module is async: false.
    previous = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: previous) end)
    :ok
  end

  describe "move_misrouted_rows_for_table/1 with an undatable row" do
    test "skips a non-UUIDv7 row instead of crashing the maintenance run" do
      default = Naming.default_partition(:http_exchanges)
      # `moved == 0` below needs the poison row to be the ONLY row in the
      # default partition; a developer DB may hold committed leftovers.
      clear_default_partition!(:http_exchanges)

      # v4 UUID => uuid_extract_timestamp(id) is NULL => derived date is nil.
      # A random, unpartitioned tenant_id makes the row land in the top-level
      # default partition (the one move_misrouted_rows_for_table/1 reads).
      poison_id = Ecto.UUID.generate()
      orphan_tenant = Ecto.UUID.generate()

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(poison_id), "GET", "https://example.com/poison", uuid_bin(orphan_tenant)]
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

      # Valid UUIDv7 id (has an extractable timestamp) for an orphan tenant with
      # no partition yet, so it sits in the top-level default and the move path
      # must create the partition and relocate it. Exercises the bound-param
      # UUID encoding (regression: string UUID passed where binary was required).
      good_id = ReactiveProxy.UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
      orphan_tenant = Ecto.UUID.generate()

      {:ok, _} =
        Repo.query(
          "INSERT INTO #{default} (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
          [uuid_bin(good_id), "GET", "https://example.com/ok", uuid_bin(orphan_tenant)]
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

  defp uuid_bin(uuid) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    bin
  end
end
