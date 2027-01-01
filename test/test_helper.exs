# :integration marks the slow in-process listener tests (secure ingress,
# reverse proxy); they are hermetic, just slow, and CI runs them as a separate
# step: mix test --only integration (see test/integration/README.md).
# :network tests reach the public internet; nothing runs them by default.
# For end-to-end tests against a live proxy, use the system suite:
#   ./system_test/run_system_test.sh system_test/proxy_flow_test.exs
#
# assert_receive_timeout also governs Phoenix.LiveViewTest's assert_patch/1 and
# assert_redirect/1, which read it rather than carrying their own default. All
# ~90 of those call sites in this suite use the bare one-arg form, so ExUnit's
# stock 100ms applied to every one of them. Since the suite went broadly async
# (c8215f0d, ~30 modules), that budget is regularly missed under scheduling
# pressure, and a patch that simply arrived late reads as one that never came.
# The timeout is an upper bound rather than a delay — the assertion still
# returns the moment the message lands — so a longer one costs nothing on a
# healthy run. `render_async/1` reads it too, and raises when the view's
# async work outlasts it: 500 ms was missed by a preview call's database
# writes with four partitions running at a load average of 22.
ExUnit.configure(
  exclude: [:integration, :network, :assistant_eval, :elasticmq, :rabbitmq, :bench],
  assert_receive_timeout: 2_000
)

# Install the experimental plugins (Alternera.Plugins, @experimental: the
# Map and External plugins) so their tests keep running. Set here rather than in
# config/test.exs because no build ships them: compile-time readers, such as
# the generated reference-plugins page, never see them, and only the runtime
# registry (all/0, fetch/1, available/0) does.
Application.put_env(:alternera, :experimental_plugins, true)

# The boot installed the host suffixes before the flag was on, so an
# experimental plugin's claim (Camel's `.camel.internal`, Command's
# `.command.internal`) is not in the table; install them again as a build
# with the flag would at boot.
Alternera.ReservedUpstreams.install(Alternera.Pipelines.PluginRegistry.all())

ExUnit.start()

# The viewer-modal refusals (spec 066, `ViewerModalParam.refused/4`) are
# asserted on from several async files. The suite logs at :none, and a
# per-test `put_module_level`/`delete_module_level` pair races between those
# files: one file's on_exit lowered the level while another's LiveView was
# logging, so its warning never reached `capture_log`. Set once, never reset.
Logger.put_module_level(AlterneraWeb.Live.Shared.ViewerModalParam, :warning)

# A module asserted on from more than one async file raises its level with
# `LogLevelHelpers.raise_module_level/2`, which keeps it raised until the
# last of those tests exits.
Alternera.LogLevelHelpers.start()

# Only set sandbox mode if the Repos are started (not for --no-start)
if Process.whereis(Alternera.Repo) do
  # Pre-create shared fixtures that require DDL (committed immediately in auto-commit mode)
  # before the sandbox is switched to :manual mode.
  # This allows connection_recorder_test.exs to run with async: true — no need for
  # setup_all to change the global sandbox mode.
  #
  # If the tenant already exists from a previous run (e.g., after_suite cleanup didn't run),
  # look it up rather than failing with a duplicate name constraint.
  import Ecto.Query, only: [from: 2]

  if Process.whereis(Alternera.TrafficRepo) do
    conn_rec_tenant_id =
      case Alternera.Repo.one(
             from t in "tenants",
               where: t.name == ^"ConnRecorder Test Shared",
               select: type(t.id, :string)
           ) do
        nil ->
          tenant = Alternera.TestHelpers.create_tenant(%{name: "ConnRecorder Test Shared"})
          tenant.id

        existing_id ->
          existing_id
      end

    # Drop tenant partitions orphaned by previous runs (after_suite cleanup
    # only deletes rows, and aborted runs skip it entirely). Thousands of
    # stale partitions accumulate over time and inflate the Postgres
    # planner's work on EVERY partitioned-table query to >1s — which
    # starves the shared sandbox connection and flakes any test that
    # polls for an async write (seen as DBConnection queue drops in
    # connection_recorder_test.exs).
    # Batched (100 per transaction): dropping thousands in one DO block
    # exhausts max_locks_per_transaction.
    drop_orphaned_partitions = fn drop_orphaned_partitions ->
      %{rows: rows} =
        Alternera.TrafficRepo.query!(
          """
          SELECT c.relname
          FROM pg_inherits i
          JOIN pg_class c ON c.oid = i.inhrelid
          WHERE i.inhparent IN ('inbound_connections'::regclass, 'outbound_connections'::regclass)
            AND c.relname ~ '_tenant_[0-9a-f]{8}$'
            AND substring(c.relname from '_tenant_([0-9a-f]{8})$')
                NOT IN (SELECT left(id::text, 8) FROM tenants)
          LIMIT 100
          """,
          [],
          timeout: 60_000
        )

      if rows != [] do
        drops =
          Enum.map_join(rows, " ", fn [name] ->
            ~s(EXECUTE 'DROP TABLE IF EXISTS "#{name}" CASCADE';)
          end)

        Alternera.TrafficRepo.query!("DO $$ BEGIN #{drops} END $$;", [], timeout: 60_000)
        drop_orphaned_partitions.(drop_orphaned_partitions)
      end
    end

    drop_orphaned_partitions.(drop_orphaned_partitions)

    # Purge orphan rows (tenant no longer exists) from every table type's
    # top-level default partition. They come from ExchangeBuffer retaining
    # TrafficRepo writes that hit DBConnection.OwnershipError (classified
    # retriable) until after_suite flips the sandbox to :auto, at which point
    # they commit with their tenant already rolled back — about one row per
    # run. Left alone they accrete forever and break every test that asserts
    # an exact moved-count against the default partition. Sandboxed rows are
    # rolled back and the shared committed tenants are live, so an orphan-only
    # delete cannot remove a legitimate row.
    for table_type <- Alternera.Partition.Naming.table_types() do
      default = Alternera.Partition.Naming.default_partition(table_type)

      case Alternera.TrafficRepo.query(
             "DELETE FROM #{default} WHERE tenant_id NOT IN (SELECT id FROM tenants)",
             [],
             timeout: 60_000
           ) do
        {:ok, _} ->
          :ok

        # Default partition not created yet on this DB — nothing to purge.
        {:error, %Postgrex.Error{postgres: %{code: :undefined_table}}} ->
          :ok

        {:error, reason} ->
          IO.warn("test_helper: failed to purge orphan rows from #{default}: #{inspect(reason)}")
      end
    end

    # Partition tables use IF NOT EXISTS, so this is safe to call on every run.
    for table_type <- [:inbound_connections, :outbound_connections] do
      Alternera.Partition.Manager.create_tenant_partition(table_type, conn_rec_tenant_id)
      Alternera.Partition.Manager.create_default_partition(table_type, conn_rec_tenant_id)
      Alternera.Partition.Manager.ensure_future_partitions(table_type, conn_rec_tenant_id, 1)
    end

    Application.put_env(:alternera, :connection_recorder_test_tenant_id, conn_rec_tenant_id)

    # Clean up the shared connection recorder tenant after the entire suite finishes.
    ExUnit.after_suite(fn _results ->
      if tenant_id = Application.get_env(:alternera, :connection_recorder_test_tenant_id) do
        # Drop whatever the recording buffers still hold BEFORE the sandbox
        # goes :auto. Rows recorded by tests without a TrafficRepo checkout
        # failed with DBConnection.OwnershipError, which RecordingRetry keeps
        # as :retriable; once :auto the next flush tick would commit them for
        # real — with their tenant already rolled back, so they can only land
        # as orphans in a default partition (the boot-time purge above is the
        # belt to this suspender). Every retained row belongs to a rolled-back
        # test tenant, so nothing legitimate is lost.
        for module <- [
              Alternera.Proxy.ExchangeBuffer,
              Alternera.Proxy.ConnectionBuffer,
              Alternera.Proxy.WebSocketMessageBuffer,
              Alternera.Proxy.WebSocketSessionBuffer,
              Alternera.Testing.TestExecutionBuffer
            ],
            {table, _opts} <- module.ets_table_specs(),
            :ets.whereis(table) != :undefined do
          :ets.delete_all_objects(table)
        end

        # Stop the metrics aggregator BEFORE the sandbox goes :auto, for the
        # same reason the buffers are drained above: its periodic flush writes
        # a `system_metric_snapshots` row on a 60s timer, and one landing after
        # this line commits for real. A committed row outlives the run and then
        # sits in the table for every future run — where a test reading "the
        # system row" can pick it instead of its own (Postgres returns heap
        # order, and rolled-back rows free slots that later inserts reuse, so
        # the newest row is NOT reliably last). It is restarted at once: the
        # fresh process arms its first flush a full interval out, long after
        # the VM is gone, and `--repeat-until-failure` runs the next repeat's
        # metrics tests against it.
        #
        # Through the supervisor, never `GenServer.stop/3`: a stopped
        # permanent child is restarted, and that restart counts against
        # RecordingAndCleanupSupervisor's intensity (30 in 10 s).
        # `--repeat-until-failure` runs this hook after every repeat, so ~31
        # fast repeats exhausted it; the island then exited and
        # Proxy.Supervisor, :rest_for_one, restarted every later child —
        # H1PoolRegistry among them, failing the next H1 test with "unknown
        # registry". terminate_child/restart_child leave the budget alone.
        island = Alternera.Proxy.RecordingAndCleanupSupervisor
        metrics = Alternera.Telemetry.PerformanceMetrics

        case Supervisor.terminate_child(island, metrics) do
          :ok -> {:ok, _} = Supervisor.restart_child(island, metrics)
          # Not in the tree: a build without the metrics feature.
          {:error, :not_found} -> :ok
        end

        Ecto.Adapters.SQL.Sandbox.mode(Alternera.Repo, :auto)
        Ecto.Adapters.SQL.Sandbox.mode(Alternera.TrafficRepo, :auto)

        dumped_id = Ecto.UUID.dump!(tenant_id)

        Alternera.TrafficRepo.query!(
          "DELETE FROM inbound_connections WHERE tenant_id = $1",
          [dumped_id]
        )

        Alternera.TrafficRepo.query!(
          "DELETE FROM outbound_connections WHERE tenant_id = $1",
          [dumped_id]
        )

        case Alternera.Accounts.Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
          {:ok, tenant} ->
            try do
              # Tenant deletion refuses enabled tenants (TenantDeletable); the
              # cascade drops this tenant's partitions, which the next run's
              # boot recreates.
              tenant
              |> Ash.update!(%{disabled: true}, action: :update, authorize?: false)
              |> Ash.destroy!(authorize?: false)
            rescue
              e ->
                IO.warn(
                  "after_suite: failed to destroy ConnRecorder tenant #{tenant_id}: #{inspect(e)}"
                )
            end

          # Already gone — a test running in shared/auto sandbox mode can commit a
          # tenant destroy that outlives its transaction, and a prior aborted run
          # may have removed it too. The connection rows were deleted above and
          # stale partitions are dropped at the next run's start, so there is
          # nothing left to clean up. Absence is the desired end state, not a
          # failure — don't warn.
          {:error, _not_found} ->
            :ok
        end
      end

      # `mix test --repeat-until-failure N` runs this after every run, not
      # once, and the next run starts in the same VM. Left in `:auto`, a
      # process that finds its test's connection through `$callers` (the
      # HTTP/2 codec's decision task, any `Task`) is handed a connection of
      # its own instead, outside the test's transaction: it reads committed
      # data only, sees none of the test's rows and fails the second run
      # (found in `h2_response_cache_streaming_test.exs`, where the door
      # cached an empty pipeline list and stored nothing). The shared
      # recorder tenant is still gone in a later run, so the tests that use
      # it fail there.
      Ecto.Adapters.SQL.Sandbox.mode(Alternera.Repo, :manual)
      Ecto.Adapters.SQL.Sandbox.mode(Alternera.TrafficRepo, :manual)
    end)

    Ecto.Adapters.SQL.Sandbox.mode(Alternera.TrafficRepo, :manual)
  end

  Ecto.Adapters.SQL.Sandbox.mode(Alternera.Repo, :manual)
end

if Process.whereis(Alternera.ObanRepo) do
  Ecto.Adapters.SQL.Sandbox.mode(Alternera.ObanRepo, :manual)
end

# SearchRepo was the one repo left in `:auto`, and `:auto` does not refuse an
# unowned caller — the ownership manager mints a proxy for it on demand. So a
# direct `SearchRepo.…` call from application code did not raise: it quietly
# read COMMITTED data outside the test's transaction (never the rows the test
# had just written) and drew on a pool of 2 shared by every concurrent test.
#
# That is how `ProxyMonitor.Shared.ScanCap` shipped a cap query that could not
# see its own fixtures, and 540 dropped checkouts across 12 short runs went
# unnoticed behind its `rescue`. `:manual` makes the next one an
# `OwnershipError` on its first run instead.
#
# `:search_repo` and `:traffic_repo` point application code at the sandboxed
# `Repo` in this env, so nothing should need SearchRepo directly. A test that
# genuinely does — `HealthCheck` pings all four repos by design — opts in with
# `@moduletag :use_search_repo`.
if Process.whereis(Alternera.SearchRepo) do
  Ecto.Adapters.SQL.Sandbox.mode(Alternera.SearchRepo, :manual)
end

Alternera.Test.MemoHashProvider.start()

# Start from an empty body store (config/test.exs gives each test BEAM its
# own). Only a folder named as the test config names it is emptied, never one
# BODY_STORAGE_DIR points somewhere else.
body_root = Alternera.BodyStorage.storage_root()

if String.starts_with?(Path.basename(body_root), "test_body_storage") do
  File.rm_rf!(body_root)
end
