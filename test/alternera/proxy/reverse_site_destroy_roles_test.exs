defmodule Alternera.Proxy.ReverseSiteDestroyRolesTest do
  @moduledoc """
  Deleting a reverse site or a server certificate needs the tenant_admin
  role: a tenant_admin may, a test_admin may not.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Proxy.ReverseSite
  alias Alternera.SSL.ServerCertificate
  alias Alternera.TestHelpers

  setup do
    {:ok, tenant: TestHelpers.create_tenant()}
  end

  test "a tenant_admin may delete a reverse site", %{tenant: tenant} do
    admin = actor_in_tenant(tenant, "tenant_admin")
    site = create!(ReverseSite, reverse_site_attrs(), tenant)

    assert :ok = Ash.destroy(site, action: :destroy, actor: admin, tenant: tenant.id)
  end

  test "a test_admin may not delete a reverse site", %{tenant: tenant} do
    user = actor_in_tenant(tenant, "test_admin")
    site = create!(ReverseSite, reverse_site_attrs(), tenant)

    assert {:error, %Ash.Error.Forbidden{}} =
             site
             |> Ash.Changeset.for_destroy(:destroy, %{}, actor: user, tenant: tenant.id)
             |> Ash.destroy(actor: user, tenant: tenant.id)
  end

  test "a tenant_admin may delete a server certificate", %{tenant: tenant} do
    admin = actor_in_tenant(tenant, "tenant_admin")
    cert = create!(ServerCertificate, server_certificate_attrs(), tenant)

    assert :ok = Ash.destroy(cert, action: :destroy, actor: admin, tenant: tenant.id)
  end

  test "a test_admin may not delete a server certificate", %{tenant: tenant} do
    user = actor_in_tenant(tenant, "test_admin")
    cert = create!(ServerCertificate, server_certificate_attrs(), tenant)

    assert {:error, %Ash.Error.Forbidden{}} =
             cert
             |> Ash.Changeset.for_destroy(:destroy, %{}, actor: user, tenant: tenant.id)
             |> Ash.destroy(actor: user, tenant: tenant.id)
  end

  defp create!(resource, attrs, tenant) do
    resource
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp actor_in_tenant(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, role)

    user
    |> Ash.Changeset.for_update(:set_current_tenant, %{current_tenant_id: tenant.id})
    |> Ash.update!(authorize?: false)
  end

  defp reverse_site_attrs do
    %{
      name: "Site #{System.unique_integer([:positive])}",
      hostnames: ["site-#{System.unique_integer([:positive])}.example.com"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080
    }
  end

  defp server_certificate_attrs do
    today = Date.utc_today()
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, 365))}
    hostname = "cert-#{System.unique_integer([:positive])}.example.com"

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [
          {:key, {:rsa, 2048, 65_537}},
          {:validity, validity},
          {:extensions,
           [{:Extension, {2, 5, 29, 17}, false, [{:dNSName, String.to_charlist(hostname)}]}]}
        ]
      })

    {key_type, key_der} = suite[:key]

    %{
      name: "Cert #{System.unique_integer([:positive])}",
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
    }
  end
end
