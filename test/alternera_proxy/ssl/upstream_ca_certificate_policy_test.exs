defmodule AlterneraProxy.SSL.UpstreamCaCertificatePolicyTest do
  @moduledoc """
  Who may write an upstream CA certificate, on the membership policy alone.

  The super-admin bypass is switched off for every test here, so a pass
  proves the tenant_admin rule and not the shortcut. The write policy used
  to name the roles `owner` and `admin`, which no membership can hold, so the
  SSL Verification tab's upload, extract-and-save and delete were refused for
  every tenant admin without the bypass.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SSL.UpstreamCaCertificate

  setup do
    Licensing.put_test_override(:pro, false)
    Licensing.put_test_override(:features, %{super_admin_bypass: false})
    %{tenant: create_tenant()}
  end

  defp member(tenant, role) do
    user = create_user()

    {:ok, _} =
      UserTenantMembership.create(
        %{user_id: user.id, tenant_id: tenant.id, role: role},
        authorize?: false
      )

    user
  end

  # The shape the SSL Verification tab sends after parsing an upload.
  defp attrs(tenant) do
    unique = System.unique_integer([:positive])
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %{
      tenant_id: tenant.id,
      name: "Corp Root #{unique}",
      description: "policy test",
      cert_pem: "-----BEGIN CERTIFICATE-----\nMIIBtest\n-----END CERTIFICATE-----\n",
      subject: "CN=Corp Root #{unique}",
      issuer: "CN=Corp Root #{unique}",
      valid_from: now,
      valid_until: DateTime.add(now, 365, :day),
      fingerprint_sha256: Base.encode16(:crypto.hash(:sha256, "cert-#{unique}"), case: :lower),
      serial_number: Integer.to_string(unique),
      key_type: "RSA",
      key_size: 2048
    }
  end

  defp seeded(tenant),
    do: UpstreamCaCertificate.create!(attrs(tenant), authorize?: false, tenant: tenant.id)

  describe "a tenant admin without the super-admin bypass" do
    test "can create and destroy", %{tenant: tenant} do
      admin = member(tenant, :tenant_admin)

      assert {:ok, cert} =
               UpstreamCaCertificate.create(attrs(tenant), actor: admin, tenant: tenant.id)

      assert cert.tenant_id == tenant.id
      assert :ok = UpstreamCaCertificate.destroy(cert, actor: admin)
    end
  end

  describe "the other roles" do
    test "a test admin is refused", %{tenant: tenant} do
      user = member(tenant, :test_admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamCaCertificate.create(attrs(tenant), actor: user, tenant: tenant.id)

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamCaCertificate.destroy(seeded(tenant), actor: user)
    end

    test "a log viewer is refused", %{tenant: tenant} do
      user = member(tenant, :log_viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamCaCertificate.create(attrs(tenant), actor: user, tenant: tenant.id)

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamCaCertificate.destroy(seeded(tenant), actor: user)
    end

    test "a tenant admin of another tenant is refused", %{tenant: tenant} do
      other = member(create_tenant(), :tenant_admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamCaCertificate.create(attrs(tenant), actor: other, tenant: tenant.id)
    end
  end
end
