defmodule AlterneraProxy.SSL.TenantCaProvisionerTest do
  @moduledoc """
  Verifies that `TenantCaProvisioner` gives a tenant its own active,
  generated CA — the invariant behind auto-provisioning on tenant create — and
  that it is idempotent.

  The provisioner is exercised DIRECTLY here; the tenant-create hook
  (`GenerateTenantCa`) is intentionally skipped under the SQL sandbox, so the
  factory-inserted tenant starts with no CA.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SSL.TenantCaProvisioner
  alias AlterneraProxy.SSL.TenantCertificate

  defp system, do: AlterneraProxy.SystemActor.new()

  setup do
    # Uses the Ash :create action; the GenerateTenantCa hook is sandbox-skipped,
    # so this tenant starts with no CA.
    tenant = AlterneraProxy.Fixtures.create_test_tenant()

    # The best-effort disk-materialization step writes real files under
    # priv/ssl/tenants/<id>/; clean them up regardless of whether it ran.
    on_exit(fn -> File.rm_rf(Path.join("priv/ssl/tenants", tenant.id)) end)

    %{tenant: tenant}
  end

  test "provisions an active generated CA for a tenant that has none", %{tenant: tenant} do
    assert {:ok, cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)

    assert cert.active
    assert cert.cert_type == :generated
    assert is_binary(cert.ca_cert_pem)
    assert cert.ca_cert_pem =~ "BEGIN CERTIFICATE"
    # Private key is stored encrypted, never in plaintext.
    assert is_binary(cert.ca_key_pem_encrypted)

    # The invariant the signing path relies on: an active cert id resolves.
    assert {:ok, active} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
               actor: system(),
               tenant: tenant.id
             )

    assert active.id == cert.id
  end

  test "is idempotent when the tenant already has an active cert", %{tenant: tenant} do
    assert {:ok, _cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)

    # Second call must NOT create/activate a second cert (single-active-per-tenant
    # unique index) — it short-circuits.
    assert {:ok, :already_active} =
             TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
  end
end
