defmodule ReactiveProxy.Mcp.TenantCertificateToolsTest do
  @moduledoc """
  Regression guard (audit finding 8) for the MCP `activate_tenant_certificate`
  tool: it used to call `Ash.update(cert, %{}, action: :activate)` directly,
  which raised on the tenant's partial unique index
  (`unique_active_per_tenant`) the moment a second certificate for the same
  tenant was activated — the tool could never switch a tenant's active CA.

  `:activate` now handles exclusivity, disk materialization, and the settings
  cache refresh itself (`ReactiveProxy.SSL.Changes.ActivateTenantCertificateExclusively`),
  so the MCP tool inherits the fix for free. This pins that the tool succeeds
  when another certificate is already active, and that both the resource's
  own "active" pointer and the (synchronously-refreshed) settings cache agree
  on the new certificate afterwards.
  """
  use ReactiveProxy.DataCase, async: true
  # The active-certificate lookup used to assert the settings-cache refresh is
  # a DB read performed inside SettingsCache itself (see
  # `test/unit/ssl/certificate_manager_test.exs`).
  @moduletag :settings_cache_db

  alias ReactiveProxy.Mcp.CertificateTools
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxy.TestHelpers

  defp system, do: ReactiveProxy.SystemActor.new()
  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run(action, args, tenant, role \\ :tenant_admin) do
    CertificateTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(role), tenant: tenant.id)
    |> Ash.run_action()
  end

  # Bare row (no ca_cert_pem/ca_key_pem_encrypted) — exercises the "skip disk
  # materialization" path in the activate change, same as
  # `test/contract/settings_cache_active_certificate_test.exs`.
  defp create_cert!(tenant, name) do
    {:ok, cert} =
      TenantCertificate.create(
        %{tenant_id: tenant.id, name: name, cert_type: :generated},
        actor: system(),
        tenant: tenant.id
      )

    cert
  end

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant}
  end

  describe "activate_tenant_certificate" do
    test "switches the active certificate when another is already active", %{tenant: tenant} do
      cert_a = create_cert!(tenant, "CA A")
      cert_b = create_cert!(tenant, "CA B")

      assert {:ok, %{active: true, id: id_a}} =
               run(:activate_tenant_certificate, %{certificate_id: cert_a.id}, tenant)

      assert id_a == cert_a.id

      # This used to raise the unique-index violation instead of switching.
      assert {:ok, %{active: true, id: id_b}} =
               run(:activate_tenant_certificate, %{certificate_id: cert_b.id}, tenant)

      assert id_b == cert_b.id

      assert {:ok, active} =
               TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
                 actor: system(),
                 tenant: tenant.id
               )

      assert active.id == cert_b.id

      # The settings cache refresh triggered by the activate change is an
      # async cast; force it synchronous before asserting.
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      assert Settings.get_active_certificate_id(tenant.id) == cert_b.id
    end

    test "unknown certificate id → error", %{tenant: tenant} do
      assert {:error, _} =
               run(:activate_tenant_certificate, %{certificate_id: Ash.UUID.generate()}, tenant)
    end

    test "denied for non-admin roles", %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant, role)
      end
    end
  end
end
