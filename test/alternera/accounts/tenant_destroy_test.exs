defmodule Alternera.Accounts.TenantDestroyTest do
  @moduledoc "The Tenant :destroy action: refusal with a blocker list, and the cascade on success."
  use Alternera.DataCase, async: false

  @moduletag :use_oban_repo

  import Alternera.TestHelpers
  import Alternera.TenantDeletionFixtures

  alias Alternera.Accounts.Errors.TenantHasDependents
  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.TenantDeletion
  alias Alternera.Assistant.Paths
  alias Alternera.Partition.FileCleanup
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Repo

  setup do
    enable_super_admin_bypass!()
    %{admin: create_user(%{is_super_admin: true})}
  end

  test "refuses an enabled tenant with other members and content, listing every blocker", %{
    admin: admin
  } do
    tenant = create_tenant()
    create_membership(admin, tenant)
    create_membership(create_user(), tenant)
    seed_blocker!(:environments, tenant.id)
    seed_blocker!(:environments, tenant.id)

    assert {:error,
            %Ash.Error.Invalid{errors: [%TenantHasDependents{blockers: blockers} = error]}} =
             Ash.destroy(tenant, actor: admin)

    assert Enum.map(blockers, & &1.kind) == [:not_disabled, :members, :environments]
    assert blockers |> Enum.find(&(&1.kind == :environments)) |> Map.fetch!(:count) == 2

    message = Exception.message(error)
    assert message =~ "still enabled"
    assert message =~ "1 other member"
    assert message =~ "2 environments"

    assert {:ok, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "a non-super-admin is forbidden" do
    tenant = create_tenant() |> disable!()
    user = create_user()
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(tenant, actor: user)
  end

  test "deletes a disabled, emptied tenant and cascades everything that belongs to it", %{
    admin: admin
  } do
    tmp = Path.join(System.tmp_dir!(), "tenant_delete_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    original_paths = Application.get_env(:alternera, :storage_paths, [])

    Application.put_env(
      :alternera,
      :storage_paths,
      original_paths
      |> Keyword.put(:body_storage_dir, tmp)
      |> Keyword.put(:ca_cert_file, Path.join([tmp, "ssl", "ca-cert.pem"]))
    )

    on_exit(fn ->
      Application.put_env(:alternera, :storage_paths, original_paths)
      File.rm_rf(tmp)
    end)

    tenant = create_tenant() |> disable!()
    tenant_bin = Ecto.UUID.dump!(tenant.id)
    # The acting super admin's own membership must not block and goes with the tenant.
    create_membership(admin, tenant)
    # A used client goes with the tenant too.
    client = create_client(tenant)

    # Traffic: one row in the tenant's own partition, one parked in a global default partition.
    :ok = Manager.create_tenant_partition(:http_exchanges, tenant.id)
    :ok = Manager.create_default_partition(:http_exchanges, tenant.id)
    tenant_partition = Naming.tenant_partition_name(:http_exchanges, tenant.id)

    Repo.query!(
      "INSERT INTO http_exchanges (tenant_id, method, url, client_id) VALUES ($1, 'GET', 'http://x/', $2)",
      [tenant_bin, Ecto.UUID.dump!(client.id)]
    )

    Repo.query!(
      "INSERT INTO inbound_connections (tenant_id, connection_id, client_ip, client_port, connection_type, connected_at) VALUES ($1, 'c1', '127.0.0.1', 1, 'http', now())",
      [tenant_bin]
    )

    conn_default = Naming.default_partition(:inbound_connections)
    assert count(conn_default, tenant.id) == 1

    # Files in both body-storage layouts and leftover SSL material.
    body_new = Path.join([tmp, "tenants", tenant.id, "2026", "01", "01", "body.bin"])
    body_legacy = Path.join([tmp, tenant.id, "http", "2026w01", "body.bin"])
    ssl_file = Path.join([tmp, "ssl", "tenants", tenant.id, "active", "ca.pem"])

    for f <- [body_new, body_legacy, ssl_file],
        do:
          (
            File.mkdir_p!(Path.dirname(f))
            File.write!(f, "x")
          )

    assert FileCleanup.get_storage_dir() == tmp

    # A pending Oban job for this tenant.
    job =
      Alternera.ObanRepo.insert!(
        Oban.Job.new(%{tenant_id: tenant.id},
          worker: "Alternera.Workers.DataCleanupWorker",
          queue: :default,
          state: "scheduled",
          scheduled_at: DateTime.add(DateTime.utc_now(), 3600)
        )
      )

    assert count("tenants_versions", tenant.id, "version_source_id") >= 1

    assert :ok = Ash.destroy(tenant, actor: admin)

    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
    assert count("user_tenant_memberships", tenant.id) == 0
    assert count("clients", tenant.id) == 0
    assert count("tenants_versions", tenant.id, "version_source_id") == 0
    refute relation_exists?(tenant_partition)
    assert count(conn_default, tenant.id) == 0

    refute File.exists?(body_new)
    refute File.exists?(body_legacy)
    refute File.exists?(ssl_file)
    refute File.dir?(Path.join([tmp, "tenants", tenant.id]))

    assert Alternera.ObanRepo.get!(Oban.Job, job.id).state == "cancelled"
  end

  # The rows go with the purge; what the database does not know of is files.
  test "removes the assistant's files and the tenant's saved bodies", %{admin: admin} do
    tenant = create_tenant() |> disable!()

    conversation =
      Ash.Seed.seed!(Alternera.Assistant.Conversation, %{
        tenant_id: tenant.id,
        user_id: admin.id,
        backend: "anthropic_api"
      })

    history = Paths.history_dir(conversation.id)
    export = FileCleanup.mcp_export_dir(tenant.id)

    for dir <- [history, export] do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "x.json"), "kept")
      on_exit(fn -> File.rm_rf(dir) end)
    end

    assert :ok = Ash.destroy(tenant, actor: admin)
    refute File.exists?(history)
    refute File.exists?(export)
  end

  test "leaves no row in any purged table", %{admin: admin} do
    tenant = create_tenant() |> disable!()
    # Their parents are blockers, so a deletable tenant cannot have a row.
    tables = TenantDeletion.purged_tables() -- ~w(reverse_site_hostnames scenario_executions)
    for table <- tables, do: seed_purged!(table, tenant.id)

    assert :ok = Ash.destroy(tenant, actor: admin)

    assert Enum.reject(tables, &(count(&1, tenant.id) == 0)) == []
  end

  test "removes a version row written while the destroy runs", %{admin: admin} do
    tenant = create_tenant() |> disable!()

    # Stands in for an update of a child row that commits after the first
    # purge and before the cascade reaches that row.
    Repo.query!("""
    CREATE FUNCTION late_version() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO people_versions
        (tenant_id, version_action_type, version_action_name, version_source_id)
      VALUES (OLD.id, 'update', 'update', gen_random_uuid());
      RETURN OLD;
    END $$
    """)

    Repo.query!(
      "CREATE TRIGGER late_version BEFORE DELETE ON tenants FOR EACH ROW EXECUTE FUNCTION late_version()"
    )

    assert :ok = Ash.destroy(tenant, actor: admin)
    assert count("people_versions", tenant.id) == 0
  end
end
