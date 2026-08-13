# Exclude integration tests by default
# Run with: mix test --include integration
# For integration tests, use the standalone script: elixir scripts/run_integration_tests.exs
# :network tests make real network calls and are slow
#
# assert_receive_timeout also governs Phoenix.LiveViewTest's assert_patch/1 and
# assert_redirect/1, which read it rather than carrying their own default. All
# ~90 of those call sites in this suite use the bare one-arg form, so ExUnit's
# stock 100ms applied to every one of them. Since the suite went broadly async
# (c8215f0d, ~30 modules), that budget is regularly missed under scheduling
# pressure, and a patch that simply arrived late reads as one that never came.
# The timeout is an upper bound rather than a delay — the assertion still
# returns the moment the message lands — so a longer one costs nothing on a
# healthy run.
ExUnit.configure(exclude: [:integration, :network], assert_receive_timeout: 500)

ExUnit.start()

# Only set sandbox mode if the Repos are started (not for --no-start)
if Process.whereis(ReactiveProxy.Repo) do
  # Pre-create shared fixtures that require DDL (committed immediately in auto-commit mode)
  # before the sandbox is switched to :manual mode.
  # This allows connection_recorder_test.exs to run with async: true — no need for
  # setup_all to change the global sandbox mode.
  #
  # If the tenant already exists from a previous run (e.g., after_suite cleanup didn't run),
  # look it up rather than failing with a duplicate name constraint.
  import Ecto.Query, only: [from: 2]

  if Process.whereis(ReactiveProxy.TrafficRepo) do
    conn_rec_tenant_id =
      case ReactiveProxy.Repo.one(
             from t in "tenants",
               where: t.name == ^"ConnRecorder Test Shared",
               select: type(t.id, :string)
           ) do
        nil ->
          tenant = ReactiveProxy.TestHelpers.create_tenant(%{name: "ConnRecorder Test Shared"})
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
        ReactiveProxy.TrafficRepo.query!(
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

        ReactiveProxy.TrafficRepo.query!("DO $$ BEGIN #{drops} END $$;", [], timeout: 60_000)
        drop_orphaned_partitions.(drop_orphaned_partitions)
      end
    end

    drop_orphaned_partitions.(drop_orphaned_partitions)

    # Partition tables use IF NOT EXISTS, so this is safe to call on every run.
    for table_type <- [:inbound_connections, :outbound_connections] do
      ReactiveProxy.Partition.Manager.create_tenant_partition(table_type, conn_rec_tenant_id)
      ReactiveProxy.Partition.Manager.create_default_partition(table_type, conn_rec_tenant_id)
      ReactiveProxy.Partition.Manager.ensure_future_partitions(table_type, conn_rec_tenant_id, 1)
    end

    Application.put_env(:reactive_proxy, :connection_recorder_test_tenant_id, conn_rec_tenant_id)

    # Clean up the shared connection recorder tenant after the entire suite finishes.
    ExUnit.after_suite(fn _results ->
      if tenant_id = Application.get_env(:reactive_proxy, :connection_recorder_test_tenant_id) do
        Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :auto)
        Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.TrafficRepo, :auto)

        dumped_id = Ecto.UUID.dump!(tenant_id)

        ReactiveProxy.TrafficRepo.query!(
          "DELETE FROM inbound_connections WHERE tenant_id = $1",
          [dumped_id]
        )

        ReactiveProxy.TrafficRepo.query!(
          "DELETE FROM outbound_connections WHERE tenant_id = $1",
          [dumped_id]
        )

        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
          {:ok, tenant} ->
            try do
              Ash.destroy!(tenant, authorize?: false)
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
    end)

    Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.TrafficRepo, :manual)
  end

  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
end

if Process.whereis(ReactiveProxy.ObanRepo) do
  Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.ObanRepo, :manual)
end
