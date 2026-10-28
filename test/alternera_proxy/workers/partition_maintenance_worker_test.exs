defmodule AlterneraProxy.Workers.PartitionMaintenanceWorkerTest do
  @moduledoc """
  Regression test for the partition maintenance worker.

  Reproduces the disaster where the worker silently failed every run for ~7 weeks
  with `DBConnection.EncodeError: Postgrex expected a binary of 16 bytes, got
  "019df048-dc00-7000-8000-000000000000"` — the UUIDv7 partition bounds were
  passed as strings instead of 16-byte UUID binaries, so Postgrex rejected them
  before any rows could be moved out of the default partition.
  """

  use AlterneraProxy.DataCase, async: false

  setup do
    # The test env disables logging (`level: :none`); enable warnings so the
    # stranded-row diagnostics can be asserted with capture_log. This module
    # is async: false.
    # Module-scoped, not `Logger.configure/1`: the primary level is global, so
    # raising it there unmutes every other test and background worker running at
    # the same time, filling the suite output with unrelated lines.
    Logger.put_module_level(AlterneraProxy.Workers.PartitionMaintenanceWorker, :warning)

    on_exit(fn ->
      Logger.delete_module_level(AlterneraProxy.Workers.PartitionMaintenanceWorker)
    end)

    :ok
  end

  import AlterneraProxy.PartitionTestHelpers, only: [clear_default_partition!: 1]

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Repo
  alias AlterneraProxy.UUIDv7TestHelper
  alias AlterneraProxy.Workers.DataCleanupWorker
  alias AlterneraProxy.Workers.PartitionCleanupWorker
  alias AlterneraProxy.Workers.PartitionMaintenanceWorker
  alias Ash.Resource.Info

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
      # Pins the `rows: []` early return of the DISTINCT tenant/date query.
      # (The bound-parameter UUID encoding only runs once rows exist — that is
      # covered by the `moved >= 1` test above.)
      #
      # The default partition is not guaranteed empty on a developer DB (see
      # PartitionTestHelpers); establish the precondition inside the sandbox.
      clear_default_partition!(:http_exchanges)

      assert {:ok, 0} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)
    end

    test "handles performance_metrics rows with UUIDv4 ids (uuid_extract_timestamp returns NULL)" do
      # Disaster #3: performance_metric_snapshots historically got UUIDv4 ids
      # from Ash's uuid_primary_key. uuid_extract_timestamp(uuidv4_id) returns
      # NULL, and before the first fix the worker called
      # Period.from_date(:week, nil) and crashed every run, blocking
      # maintenance for all other tables too. Such rows are unplaceable in the
      # id-ranged partitions (the id IS the partition key), so the worker must
      # skip them WITHOUT crashing — and must say so loudly (next test).
      tenant = create_tenant!()
      insert_perf_metrics_row!(tenant.id)

      assert {:ok, _} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:performance_metrics)
    end

    test "warns loudly about stranded non-UUIDv7 rows instead of skipping them silently" do
      # A silently-skipped v4 row is a permanent, invisible maintenance stall:
      # it can never be moved out of the default partition and blocks
      # create_time_partition with check_violation for any overlapping id
      # range. The worker must surface it every run.
      tenant = create_tenant!()
      insert_perf_metrics_row!(tenant.id)

      # The warning fires from the run-level sweep (once per table per run),
      # not from move_misrouted_rows_for_table/1 — the check_violation retry
      # calls the latter and must not re-scan/re-warn.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} = PartitionMaintenanceWorker.move_misrouted_rows()
        end)

      assert log =~ "non-UUIDv7 ids"
      assert log =~ tenant.id
    end

    test "groups misrouted rows by id-derived date, not snapshot_at (id is the partition key)" do
      # Regression: a previous revision grouped performance_metrics rows by
      # snapshot_at::date but moved them by an id range derived from that
      # period. A row whose snapshot_at period differs from its id period
      # (e.g. an aggregate written days after the interval it represents) was
      # discovered under the snapshot_at period, excluded by that period's
      # id-range sweep, counted as "0 rows to move", and stuck in the default
      # partition forever. Grouping by the id-derived date makes discovery,
      # move filter, and physical partition key agree.
      tenant = create_tenant!()

      # v7 id minted NOW, but snapshot_at 10 days in the past — under
      # snapshot_at grouping this row was unmovable.
      id = UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
      {:ok, id_bin} = Ecto.UUID.dump(id)
      {:ok, tenant_bin} = Ecto.UUID.dump(tenant.id)

      {:ok, _} =
        Repo.query(
          """
          INSERT INTO performance_metric_snapshots (id, tenant_id, snapshot_at, interval_seconds)
          VALUES ($1, $2, (now() AT TIME ZONE 'utc') - interval '10 days', 60)
          """,
          [id_bin, tenant_bin]
        )

      assert {:ok, moved} =
               PartitionMaintenanceWorker.move_misrouted_rows_for_table(:performance_metrics)

      assert moved >= 1

      {:ok, %{rows: [[partition]]}} =
        Repo.query(
          "SELECT tableoid::regclass::text FROM performance_metric_snapshots WHERE id = $1",
          [id_bin]
        )

      refute partition == Naming.default_partition(:performance_metrics),
             "row with divergent snapshot_at must still be evacuated by its id period, got #{partition}"
    end
  end

  describe "staging table round trip" do
    test "keeps the staging table, rows and all, when the insert back fails" do
      # Regression: the staging table was dropped in an `after` whatever
      # happened, so an insert back that failed destroyed every row the run
      # had moved out of the default partition. A trigger on the parent stands
      # in for any failure of that insert (a constraint, a timeout, a column
      # change); it is created after the row is in the default partition and
      # is not copied to the staging table, so only the insert back hits it.
      tenant = create_tenant!()
      row_id = insert_row_in_default!(tenant.id)

      {:ok, _} =
        Repo.query("""
        CREATE FUNCTION pmw_test_refuse_insert() RETURNS trigger AS $$
        BEGIN
          RAISE EXCEPTION 'insert back refused by test';
        END
        $$ LANGUAGE plpgsql
        """)

      {:ok, _} =
        Repo.query("""
        CREATE TRIGGER pmw_test_refuse_insert BEFORE INSERT ON http_exchanges
        FOR EACH ROW EXECUTE FUNCTION pmw_test_refuse_insert()
        """)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          # The failure is per period and logged; the table-level count is 0.
          assert {:ok, 0} =
                   PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)
        end)

      assert [staging_table] = staging_tables()
      assert staging_table =~ ~r/\Apartition_staging_http_exchanges_\d+\z/
      assert log =~ "Kept staging table #{staging_table} with 1 row(s)"
      assert row_ids_in(staging_table) == [row_id]

      # The next run re-inserts the kept rows and drops the table.
      {:ok, _} = Repo.query("DROP TRIGGER pmw_test_refuse_insert ON http_exchanges")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = PartitionMaintenanceWorker.recover_staging_tables()
        end)

      assert log =~ "Recovered 1 row(s) from #{staging_table} into http_exchanges"
      assert staging_tables() == []

      assert String.starts_with?(
               partition_of(row_id),
               Naming.tenant_partition_name(:http_exchanges, tenant.id)
             )
    end

    test "inserts back by column name when the parent's columns changed since staging" do
      # A positional `SELECT *` misaligns or fails as soon as the parent
      # gains or loses a column while rows sit in staging. Here staging lacks
      # `forwarded_host` (a column the parent gained) and has `gone_from_parent`
      # (a column the parent dropped).
      tenant = create_tenant!()
      staging_table = "partition_staging_http_exchanges_#{System.unique_integer([:positive])}"

      {:ok, _} =
        Repo.query(
          "CREATE TABLE #{staging_table} (LIKE http_exchanges_default_partition INCLUDING ALL)"
        )

      {:ok, _} = Repo.query("ALTER TABLE #{staging_table} DROP COLUMN forwarded_host")
      {:ok, _} = Repo.query("ALTER TABLE #{staging_table} ADD COLUMN gone_from_parent text")

      id = UUIDv7TestHelper.uuid7_from_datetime(DateTime.utc_now())
      {:ok, id_bin} = Ecto.UUID.dump(id)
      {:ok, tenant_bin} = Ecto.UUID.dump(tenant.id)

      {:ok, _} =
        Repo.query(
          """
          INSERT INTO #{staging_table} (id, tenant_id, method, url, client_ip, gone_from_parent)
          VALUES ($1, $2, 'GET', 'https://example.test/staged', '192.0.2.1', 'lost')
          """,
          [id_bin, tenant_bin]
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = PartitionMaintenanceWorker.recover_staging_tables()
        end)

      assert log =~ "Leaving out column(s) gone_from_parent"
      assert staging_tables() == []

      assert {:ok, %{rows: [["GET", "https://example.test/staged", "192.0.2.1", nil]]}} =
               Repo.query(
                 "SELECT method, url, client_ip, forwarded_host FROM http_exchanges WHERE id = $1",
                 [id_bin]
               )
    end
  end

  describe "partitioned resources mint UUIDv7 primary keys" do
    # The physical partition key for every traffic table is RANGE (id) with
    # UUIDv7-derived bounds. A v4 id is unplaceable: it lands in the default
    # partition and permanently blocks partition creation for overlapping id
    # ranges. Every Ash resource backing a partitioned table must therefore
    # generate v7 ids — this pins that invariant so nobody switches one back
    # to plain `uuid_primary_key` (v4) without hearing about it.
    @partitioned_resources [
      AlterneraProxy.Proxy.HttpExchange,
      AlterneraProxy.Proxy.WebSocketSession,
      AlterneraProxy.Proxy.WebSocketMessage,
      AlterneraProxy.Pipelines.PipelineExecution,
      AlterneraProxy.Testing.TestExecution,
      AlterneraProxy.Proxy.PassthroughStats,
      AlterneraProxy.Proxy.CertificateError,
      AlterneraProxy.Telemetry.PerformanceMetricSnapshot,
      AlterneraProxy.Proxy.InboundConnection,
      AlterneraProxy.Proxy.OutboundConnection
    ]

    test "every partitioned resource's :id default generates a version-7 UUID" do
      for resource <- @partitioned_resources do
        attribute = Info.attribute(resource, :id)

        assert is_function(attribute.default, 0),
               "#{inspect(resource)} :id has no generator default"

        generated = attribute.default.()
        {:ok, <<_::48, version::4, _::76>>} = Ecto.UUID.dump(generated)

        assert version == 7,
               "#{inspect(resource)} :id default generated a UUIDv#{version} — " <>
                 "partitioned tables require UUIDv7 (use uuid_v7_primary_key)"
      end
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

    # The inserts go to oban_jobs through ObanRepo, sandboxed only under this tag.
    @describetag :use_oban_repo

    test "PartitionMaintenanceWorker insert is not blocked by an existing DataCleanupWorker job" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, dc} = DataCleanupWorker.new(%{}) |> Oban.insert()
        refute dc.conflict?, "data cleanup baseline insert should not conflict"

        {:ok, mw} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()

        refute mw.conflict?,
               "maintenance worker should be enqueued as a new job — its unique config must scope by :worker"

        assert mw.worker == "AlterneraProxy.Workers.PartitionMaintenanceWorker"
      end)
    end

    test "PartitionCleanupWorker insert is not blocked by PartitionMaintenanceWorker in same queue" do
      Oban.Testing.with_testing_mode(:manual, fn ->
        {:ok, mw} = PartitionMaintenanceWorker.new(%{}) |> Oban.insert()
        refute mw.conflict?

        {:ok, cw} = PartitionCleanupWorker.new(%{}) |> Oban.insert()

        refute cw.conflict?,
               "cleanup worker should be enqueued as a new job — its unique config must scope by :worker"

        assert cw.worker == "AlterneraProxy.Workers.PartitionCleanupWorker"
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

  defp create_tenant! do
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

  defp staging_tables do
    {:ok, %{rows: rows}} =
      Repo.query("""
      SELECT relname FROM pg_class
      WHERE relkind = 'r' AND relname LIKE 'partition\\_staging\\_%'
      ORDER BY relname
      """)

    List.flatten(rows)
  end

  defp row_ids_in(table) do
    {:ok, %{rows: rows}} = Repo.query("SELECT id FROM #{table}")
    Enum.map(rows, fn [id] -> Ecto.UUID.cast!(id) end)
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
