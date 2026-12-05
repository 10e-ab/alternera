defmodule Alternera.Resources.SeparateDatabaseTest do
  @moduledoc """
  Resource data on a database of its own (spec 069, FR-008, FR-009, T025a):
  `alternera_resources_test`, created here when missing. A named
  instance of `Alternera.Resource.Repo` runs on it outside the sandbox,
  and the test process points the repo at it with `put_dynamic_repo/1`, so
  the records commit there while the tenants live in the sandboxed main
  database. The migrator, a create, the tenant cleanup and the sweeper all
  run across the two.
  """

  # async: false — a named repo on a second database runs outside the sandbox.
  use Alternera.DataCase, async: false

  @moduletag :separate_resource_db
  @moduletag :use_oban_repo

  import Alternera.LogLevelHelpers
  import Alternera.TestHelpers
  import Alternera.TenantDeletionFixtures
  import ExUnit.CaptureLog

  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resources.Finance.Currency
  alias Alternera.Resources.Migrator
  alias Alternera.Resources.TenantSweeper
  alias Ecto.Adapters.Postgres

  @name :alternera_resources_separate_test

  setup_all do
    database = "alternera_resources_test#{System.get_env("MIX_TEST_PARTITION")}"

    config =
      Alternera.Repo.config()
      |> Keyword.take([:username, :password, :hostname, :port])
      |> Keyword.merge(
        database: database,
        name: @name,
        pool_size: 2,
        pool: DBConnection.ConnectionPool
      )

    case Postgres.storage_up(config) do
      :ok -> :ok
      {:error, :already_up} -> :ok
    end

    {:ok, pid} = ResourceRepo.start_link(config)
    ResourceRepo.put_dynamic_repo(@name)
    Migrator.migrate_all(log: false)

    on_exit(fn -> Process.exit(pid, :normal) end)

    %{database: database}
  end

  # The rows commit on the resource database, while each test's tenants roll
  # back with its sandbox: clear them after each test.
  setup do
    ResourceRepo.put_dynamic_repo(@name)

    on_exit(fn ->
      ResourceRepo.put_dynamic_repo(@name)
      ResourceRepo.query!("DELETE FROM resources_finance.currencies")
      ResourceRepo.query!("DELETE FROM resources_finance.currencies_versions")
    end)

    enable_super_admin_bypass!()
    %{admin: create_user(%{is_super_admin: true})}
  end

  test "the records live on the resource database, apart from the main one", %{
    database: database
  } do
    tenant = create_tenant()
    create_currency!(tenant)

    assert %{rows: [[^database]]} = ResourceRepo.query!("SELECT current_database()")
    assert count(tenant) == 2

    # The main database, which the test alias migrated the package into too,
    # has none of them.
    %{rows: [[0]]} =
      Alternera.Repo.query!(
        "SELECT count(*) FROM resources_finance.currencies WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant.id)]
      )
  end

  test "destroying the tenant deletes its records on the resource database", %{admin: admin} do
    tenant = create_tenant()
    create_currency!(tenant)

    assert :ok = tenant |> disable!() |> Ash.destroy(actor: admin)
    assert count(tenant) == 0
  end

  test "the sweeper removes the records of a tenant the main database no longer has" do
    tenant = create_tenant()
    create_currency!(tenant)
    # The tenant row goes without its destroy; its Saved environment first.
    Alternera.Repo.query!("DELETE FROM environments WHERE tenant_id = $1", [
      Ecto.UUID.dump!(tenant.id)
    ])

    Alternera.Repo.query!("DELETE FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant.id)])

    raise_module_level(TenantSweeper, :warning)

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, %{"resources_finance.currencies" => 1}} = TenantSweeper.sweep()
      end)

    assert log =~ tenant.id
    assert count(tenant) == 0
  end

  defp create_currency!(tenant) do
    Currency
    |> Ash.Changeset.for_create(:create, %{code: "SEK", name: "Krona"},
      tenant: tenant.id,
      actor: %{system: true}
    )
    |> Ash.create!()
  end

  # The currency row and its version.
  defp count(tenant) do
    for table <- ~w(currencies currencies_versions), reduce: 0 do
      sum ->
        %{rows: [[n]]} =
          ResourceRepo.query!(
            "SELECT count(*) FROM resources_finance.#{table} WHERE tenant_id = $1",
            [Ecto.UUID.dump!(tenant.id)]
          )

        sum + n
    end
  end
end
