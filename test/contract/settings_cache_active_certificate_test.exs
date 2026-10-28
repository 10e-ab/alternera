defmodule AlterneraProxy.SettingsCacheActiveCertificateTest do
  @moduledoc """
  Regression guard for the bug where `SettingsCache` resolved EVERY tenant's
  active certificate to `:no_active_cert` — because
  `TenantCertificate.get_active_for_tenant` was called without the required
  `tenant:` option (attribute multitenancy → `TenantRequired`), and that error
  was silently swallowed. The effect: every tenant's MITM leaves were signed by
  the shared system CA instead of the tenant's own active CA.

  This pins the contract the resolver depends on: the read REQUIRES `tenant:`
  and, given it, returns the tenant's active certificate.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SSL.TenantCertificate

  defp system, do: AlterneraProxy.SystemActor.new()

  setup do
    tenant = AlterneraProxy.Fixtures.create_test_tenant()

    {:ok, cert} =
      TenantCertificate.create(
        %{tenant_id: tenant.id, name: "Active CA", cert_type: :generated},
        actor: system(),
        tenant: tenant.id
      )

    {:ok, cert} = TenantCertificate.activate(cert, actor: system(), tenant: tenant.id)

    %{tenant: tenant, cert: cert}
  end

  test "returns the active certificate WHEN the tenant option is passed", %{
    tenant: tenant,
    cert: cert
  } do
    assert {:ok, active} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
               actor: system(),
               tenant: tenant.id
             )

    assert active.id == cert.id
    assert active.active
  end

  test "WITHOUT the tenant option the read fails — the mistake that hid this bug",
       %{tenant: tenant} do
    # This is why SettingsCache MUST pass tenant:. If this ever stops raising,
    # the resolver's `tenant:` argument may have become unnecessary — revisit.
    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id}, actor: system())

    assert Enum.any?(errors, &match?(%Ash.Error.Invalid.TenantRequired{}, &1))
  end

  test "a tenant with no active cert reads as {:ok, nil} (not a NotFound error)" do
    # not_found_error?: false keeps the resolver quiet for the common
    # no-active-cert case instead of logging it as an error.
    certless = AlterneraProxy.Fixtures.create_test_tenant()

    assert {:ok, nil} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: certless.id},
               actor: system(),
               tenant: certless.id,
               not_found_error?: false
             )
  end
end
