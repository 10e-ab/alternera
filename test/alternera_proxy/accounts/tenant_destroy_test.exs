defmodule AlterneraProxy.Accounts.TenantDestroyTest do
  @moduledoc "The Tenant :destroy action: refusal with a blocker list, and the cascade on success."
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_oban_repo

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  alias AlterneraProxy.Accounts.Errors.TenantHasDependents
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Partition.FileCleanup
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Repo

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
    original_paths = Application.get_env(:alternera_proxy, :storage_paths, [])

    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      original_paths
      |> Keyword.put(:body_storage_dir, tmp)
      |> Keyword.put(:ca_cert_file, Path.join([tmp, "ssl", "ca-cert.pem"]))
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :storage_paths, original_paths)
      File.rm_rf(tmp)
    end)

    tenant = create_tenant() |> disable!()
    tenant_bin = Ecto.UUID.dump!(tenant.id)
    # The acting super admin's own membership must not block and goes with the tenant.
    create_membership(admin, tenant)
    # A used proxy user goes with the tenant too.
    proxy_user = create_proxy_user(tenant)

    # Traffic: one row in the tenant's own partition, one parked in a global default partition.
    :ok = Manager.create_tenant_partition(:http_exchanges, tenant.id)
    :ok = Manager.create_default_partition(:http_exchanges, tenant.id)
    tenant_partition = Naming.tenant_partition_name(:http_exchanges, tenant.id)

    Repo.query!(
      "INSERT INTO http_exchanges (tenant_id, method, url, proxy_user_id) VALUES ($1, 'GET', 'http://x/', $2)",
      [tenant_bin, Ecto.UUID.dump!(proxy_user.id)]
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
      AlterneraProxy.ObanRepo.insert!(
        Oban.Job.new(%{tenant_id: tenant.id},
          worker: "AlterneraProxy.Workers.DataCleanupWorker",
          queue: :default,
          state: "scheduled",
          scheduled_at: DateTime.add(DateTime.utc_now(), 3600)
        )
      )

    assert count("tenants_versions", tenant.id, "version_source_id") >= 1

    assert :ok = Ash.destroy(tenant, actor: admin)

    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
    assert count("user_tenant_memberships", tenant.id) == 0
    assert count("proxy_users", tenant.id) == 0
    assert count("tenants_versions", tenant.id, "version_source_id") == 0
    refute relation_exists?(tenant_partition)
    assert count(conn_default, tenant.id) == 0

    refute File.exists?(body_new)
    refute File.exists?(body_legacy)
    refute File.exists?(ssl_file)
    refute File.dir?(Path.join([tmp, "tenants", tenant.id]))

    assert AlterneraProxy.ObanRepo.get!(Oban.Job, job.id).state == "cancelled"
  end
end
