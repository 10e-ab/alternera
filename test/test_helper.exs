# Exclude integration tests by default
# Run with: mix test --include integration
# For integration tests, use the standalone script: elixir scripts/run_integration_tests.exs
# :network tests make real network calls and are slow
ExUnit.configure(exclude: [:integration, :network])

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

        try do
          {:ok, tenant} =
            ReactiveProxy.Accounts.Tenant.get_by_id(%{id: tenant_id}, authorize?: false)

          Ash.destroy!(tenant, authorize?: false)
        rescue
          e ->
            IO.warn(
              "after_suite: failed to destroy ConnRecorder tenant #{tenant_id}: #{inspect(e)}"
            )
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
