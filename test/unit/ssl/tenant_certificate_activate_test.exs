defmodule AlterneraProxy.SSL.TenantCertificateActivateTest do
  @moduledoc """
  Regression guard for the defect where `TenantCertificate.activate/2` only
  flipped the `active` flag: activating a second certificate for a tenant
  that already had one active raised on the partial unique index
  (`unique_active_per_tenant, where: active == true`) instead of switching
  CAs.

  `:activate` now deactivates the tenant's other active certificate itself
  (`AlterneraProxy.SSL.Changes.ActivateTenantCertificateExclusively`), so this
  pins: switching between two certificates never raises, and re-activating
  the already-active certificate is idempotent.

  Certificates here are bare rows (no `ca_cert_pem`/`ca_key_pem_encrypted`),
  so the change's disk-materialization step takes its "nothing to write yet"
  skip path — no files land under `priv/ssl`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SSL.TenantCertificate

  defp system, do: AlterneraProxy.SystemActor.new()

  setup do
    tenant = AlterneraProxy.Fixtures.create_test_tenant()

    {:ok, cert_a} =
      TenantCertificate.create(
        %{tenant_id: tenant.id, name: "CA A", cert_type: :generated},
        actor: system(),
        tenant: tenant.id
      )

    {:ok, cert_b} =
      TenantCertificate.create(
        %{tenant_id: tenant.id, name: "CA B", cert_type: :generated},
        actor: system(),
        tenant: tenant.id
      )

    %{tenant: tenant, cert_a: cert_a, cert_b: cert_b}
  end

  defp reload(cert, tenant) do
    {:ok, reloaded} =
      TenantCertificate.get_by_id(%{id: cert.id}, actor: system(), tenant: tenant.id)

    reloaded
  end

  test "activating a second certificate deactivates the first, without raising", %{
    tenant: tenant,
    cert_a: cert_a,
    cert_b: cert_b
  } do
    assert {:ok, activated_a} =
             TenantCertificate.activate(cert_a, actor: system(), tenant: tenant.id)

    assert activated_a.active

    assert {:ok, activated_b} =
             TenantCertificate.activate(cert_b, actor: system(), tenant: tenant.id)

    assert activated_b.active

    refute reload(cert_a, tenant).active
    assert reload(cert_b, tenant).active

    assert {:ok, active} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
               actor: system(),
               tenant: tenant.id
             )

    assert active.id == cert_b.id
  end

  test "re-activating the already-active certificate is idempotent", %{
    tenant: tenant,
    cert_a: cert_a,
    cert_b: cert_b
  } do
    assert {:ok, _} = TenantCertificate.activate(cert_a, actor: system(), tenant: tenant.id)
    assert {:ok, _} = TenantCertificate.activate(cert_b, actor: system(), tenant: tenant.id)

    # Third activation of the same (already active) certificate — must not
    # raise on the unique index and must leave the state unchanged.
    assert {:ok, reactivated} =
             TenantCertificate.activate(reload(cert_b, tenant),
               actor: system(),
               tenant: tenant.id
             )

    assert reactivated.active
    refute reload(cert_a, tenant).active

    assert {:ok, active} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
               actor: system(),
               tenant: tenant.id
             )

    assert active.id == cert_b.id
  end
end
