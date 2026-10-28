defmodule AlterneraProxyWeb.JsonApi.ApiKeyRoleFloorTest do
  @moduledoc """
  Closes the gap where the JSON:API judged only the user's membership role
  for a write, never the API key's own role
  (`AlterneraProxy.Checks.ApiKeyInsufficientRole`, added to every
  role-restricted write policy — see `AlterneraProxy.Accounts.Tenant`'s
  `:update` policy and its siblings): a `log_viewer` key of a tenant_admin
  user could PATCH tenant settings and manage certificates through it.

  Also pins the two related closures over the SAME real API key, through
  the real router:

    * a demotion reaches an existing key immediately (no re-issue needed) —
      `AlterneraProxy.Accounts.EffectiveRole` reads the CURRENT membership on
      every request, not a role cached on the key.
    * a disabled membership behind a tenant-bound key is refused before the
      resource is even asked — `AlterneraProxyWeb.TenantAccess.reach/2`.

  Session (no key) actors are unaffected: judged purely by their membership
  role, exactly as before this fix.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.SSL.UpstreamCaCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    fx = MtlsFixtures.fixtures()
    {:ok, conn: conn, tenant: tenant, fx: fx}
  end

  defp bearer(conn, plaintext_key) do
    conn
    |> put_req_header("authorization", "Bearer #{plaintext_key}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp member_with_key(tenant, membership_role, key_role) do
    user = TestHelpers.create_user(%{})
    membership = TestHelpers.create_membership(user, tenant, membership_role)

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          name: "floor-test-#{System.unique_integer([:positive])}",
          role: key_role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    %{user: user, membership: membership, plaintext_key: api_key.__metadata__[:plaintext_api_key]}
  end

  defp create_ca_cert!(tenant_id, fx) do
    now = DateTime.utc_now(:second)

    UpstreamCaCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant_id,
        name: "ca-#{System.unique_integer([:positive])}",
        cert_pem: fx.client.root_pem,
        subject: "CN=Test Root CA",
        issuer: "CN=Test Root CA",
        valid_from: now,
        valid_until: DateTime.add(now, 365, :day),
        fingerprint_sha256:
          :crypto.hash(:sha256, fx.client.root_der) |> Base.encode16(case: :lower),
        serial_number: "01",
        key_type: "RSA",
        key_size: 2048
      },
      tenant: tenant_id,
      authorize?: false
    )
    |> Ash.create!()
  end

  defp masking_patch(tenant_id) do
    %{
      "data" => %{
        "type" => "tenant",
        "id" => tenant_id,
        "attributes" => %{"mask_headers" => ["x-secret"]}
      }
    }
  end

  defp cert_patch(cert) do
    %{
      "data" => %{
        "type" => "upstream_ca_certificate",
        "id" => cert.id,
        "attributes" => %{"name" => "renamed"}
      }
    }
  end

  test "a log_viewer key of a tenant_admin user is refused a settings write", %{
    conn: conn,
    tenant: tenant
  } do
    %{plaintext_key: key} = member_with_key(tenant, "tenant_admin", :log_viewer)

    conn =
      conn
      |> bearer(key)
      |> patch("/api/json/tenants/#{tenant.id}/masking", masking_patch(tenant.id))

    assert json_response(conn, 403)

    refute "x-secret" in Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false).mask_headers
  end

  test "a log_viewer key of a tenant_admin user is refused a certificate write", %{
    conn: conn,
    tenant: tenant,
    fx: fx
  } do
    %{plaintext_key: key} = member_with_key(tenant, "tenant_admin", :log_viewer)
    cert = create_ca_cert!(tenant.id, fx)

    conn =
      conn
      |> bearer(key)
      |> patch(
        "/api/json/tenants/#{tenant.id}/upstream-ca-certificates/#{cert.id}",
        cert_patch(cert)
      )

    assert json_response(conn, 403)
  end

  test "a tenant_admin key whose user was demoted to log_viewer is refused on JSON:API", %{
    conn: conn,
    tenant: tenant
  } do
    %{membership: membership, plaintext_key: key} =
      member_with_key(tenant, "tenant_admin", :tenant_admin)

    membership
    |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
    |> Ash.update!(authorize?: false)

    conn =
      conn
      |> bearer(key)
      |> patch("/api/json/tenants/#{tenant.id}/masking", masking_patch(tenant.id))

    assert json_response(conn, 403)
  end

  test "a tenant-bound key whose user's membership is disabled is refused at the router", %{
    conn: conn,
    tenant: tenant
  } do
    %{membership: membership, plaintext_key: key} =
      member_with_key(tenant, "tenant_admin", :tenant_admin)

    membership
    |> Ash.Changeset.for_update(:update, %{disabled: true})
    |> Ash.update!(authorize?: false)

    conn =
      conn
      |> bearer(key)
      |> patch("/api/json/tenants/#{tenant.id}/masking", masking_patch(tenant.id))

    # Refused by AlterneraProxyWeb.TenantAccess.reach/2 before the resource's
    # own policy is even asked — the router's tenant-access gate, not the
    # resource's 403.
    assert json_response(conn, 403)
  end

  test "session (no key) actors are unaffected: judged purely by membership role", %{
    tenant: tenant
  } do
    log_viewer = TestHelpers.create_user(%{})
    TestHelpers.create_membership(log_viewer, tenant, "log_viewer")

    tenant_admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(tenant_admin, tenant, "tenant_admin")

    assert {:error, %Ash.Error.Forbidden{}} =
             tenant
             |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-secret"]},
               actor: log_viewer,
               tenant: tenant.id
             )
             |> Ash.update(tenant: tenant.id)

    assert {:ok, updated} =
             tenant
             |> Ash.Changeset.for_update(:update_masking, %{mask_headers: ["x-secret"]},
               actor: tenant_admin,
               tenant: tenant.id
             )
             |> Ash.update(tenant: tenant.id)

    assert updated.mask_headers == ["x-secret"]
  end
end
