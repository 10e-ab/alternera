defmodule AlterneraProxy.Accounts.TenantDeletionUnlicensedDestroyTest do
  @moduledoc """
  End-to-end: a disabled tenant holding a reverse site, a server
  certificate, a variable, an environment, and an auth profile can have
  every one of those rows destroyed — and the tenant itself deleted — while
  `:reverse_proxy`, `:variables`, and `:auth_profiles` are all unlicensed.

  Deleting a gated row is a move toward the free-tier default and must
  never be blocked by a licence gate; otherwise a tenant whose licence
  lapsed while holding one of these rows could never be removed (see
  `AlterneraProxy.Accounts.TenantDeletion`'s `@blockers`, which lists
  `reverse_sites`, `server_certificates`, `variables`, `environments`, and
  `auth_profiles`).
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Accounts.TenantDeletion
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.SSL.ServerCertificate
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.Variable

  test "every blocker row can be destroyed unlicensed, then the tenant itself deleted" do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{is_super_admin: true})

    # Everything is licensed while the rows are created (`pro: true` in
    # test config means every feature defaults on absent an override).
    {:ok, cert} =
      ServerCertificate
      |> Ash.Changeset.for_create(:create, cert_attrs(), actor: admin, tenant: tenant.id)
      |> Ash.create(tenant: tenant.id, actor: admin)

    {:ok, site} =
      ReverseSite
      |> Ash.Changeset.for_create(:create, site_attrs(cert.id), actor: admin, tenant: tenant.id)
      |> Ash.create(tenant: tenant.id, actor: admin)

    {:ok, env} =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "E2E environment"},
        actor: admin,
        tenant: tenant.id
      )
      |> Ash.create()

    {:ok, var} =
      Variable
      |> Ash.Changeset.for_create(:create, %{key: "E2E_VAR", value: "v", is_global: true},
        actor: admin,
        tenant: tenant.id
      )
      |> Ash.create()

    {:ok, profile} =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "E2E profile",
          host_pattern: "e2e-#{System.unique_integer([:positive])}.example.com",
          grant_type: :static_token,
          static_token: "tok"
        },
        actor: admin,
        tenant: tenant.id
      )
      |> Ash.create()

    # The tenant must also be disabled to be deletable at all.
    tenant = Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)

    before_destroy_blockers = TenantDeletion.blockers(tenant, actor: admin)

    for kind <- [:reverse_sites, :server_certificates, :variables, :environments, :auth_profiles] do
      assert Enum.any?(before_destroy_blockers, &(&1.kind == kind)),
             "expected #{kind} to block deletion before any row is removed"
    end

    # Now the licence lapses.
    AlterneraProxy.Licensing.put_test_override(:features, %{
      reverse_proxy: false,
      variables: false,
      auth_profiles: false
    })

    # Every destroy still succeeds unlicensed.
    assert :ok = Ash.destroy(site, action: :destroy, actor: admin, tenant: tenant.id)
    assert :ok = Ash.destroy(cert, action: :destroy, actor: admin, tenant: tenant.id)
    assert :ok = Ash.destroy(var, action: :destroy, actor: admin, tenant: tenant.id)
    assert :ok = Ash.destroy(env, action: :destroy, actor: admin, tenant: tenant.id)
    assert :ok = Ash.destroy(profile, action: :destroy, actor: admin, tenant: tenant.id)

    assert TenantDeletion.blockers(tenant, actor: admin) == []

    # And the tenant itself is deletable unlicensed.
    assert :ok = Ash.destroy(tenant, action: :destroy, actor: admin, tenant: tenant.id)
    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  defp cert_attrs do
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
      name: "E2E cert",
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
    }
  end

  defp site_attrs(cert_id) do
    %{
      name: "E2E site",
      hostnames: ["site-#{System.unique_integer([:positive])}.example.com"],
      upstream_scheme: :http,
      upstream_host: "origin.example",
      upstream_port: 8080,
      server_certificate_id: cert_id
    }
  end
end
