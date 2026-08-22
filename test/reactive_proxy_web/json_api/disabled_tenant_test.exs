defmodule ReactiveProxyWeb.JsonApi.DisabledTenantTest do
  @moduledoc """
  A disabled tenant refuses every tenant-scoped JSON:API operation with 403 —
  except managing the tenant record itself, which must stay reachable because
  `PATCH /tenants/:id/basic` is how a tenant gets re-enabled over the API
  (`AshJsonApiRouter.validate_tenant_enabled/2`).
  """
  use ReactiveProxyWeb.ConnCase, async: true

  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, tenant: tenant, tenant_id: tenant.id, admin: admin}
  end

  defp disable!(tenant) do
    Ash.update!(tenant, %{disabled: true}, action: :update, authorize?: false)
  end

  defp sub_resource_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/proxy-users"

  describe "tenant-scoped sub-resources" do
    test "are served while the tenant is enabled, refused once it is disabled", ctx do
      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 200

      disable!(ctx.tenant)

      conn = get(ctx.conn, sub_resource_path(ctx.tenant_id))
      assert conn.status == 403
      assert %{"errors" => [%{"detail" => "This tenant is disabled"}]} = json_response(conn, 403)
    end

    test "other tenants of the same user are unaffected", ctx do
      disable!(ctx.tenant)

      other = TestHelpers.create_tenant()
      TestHelpers.create_membership(ctx.admin, other)

      assert get(ctx.conn, sub_resource_path(other.id)).status == 200
      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 403
    end
  end

  describe "tenant management routes" do
    test "the tenant record itself stays readable while disabled", ctx do
      disable!(ctx.tenant)

      conn = get(ctx.conn, "/api/json/tenants/#{ctx.tenant_id}")
      assert conn.status == 200
      assert json_response(conn, 200)["data"]["attributes"]["disabled"] == true
    end

    test "PATCH /:id/basic can re-enable a disabled tenant, restoring sub-resource access",
         ctx do
      disable!(ctx.tenant)
      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 403

      body = %{
        "data" => %{"type" => "tenant", "attributes" => %{"disabled" => false}}
      }

      conn = patch(ctx.conn, "/api/json/tenants/#{ctx.tenant_id}/basic", body)
      assert conn.status == 200
      assert json_response(conn, 200)["data"]["attributes"]["disabled"] == false

      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 200
    end
  end

  describe "a tenant that cannot be read" do
    test "an unknown id answers 404, not \"this tenant is disabled\"", ctx do
      # A super admin skips the membership check in validate_tenant_access/2,
      # so a deleted or mistyped id reaches the enabled/disabled check with
      # nothing to read. Refusing it as \"disabled\" sent the operator looking
      # for a tenant that never existed.
      super_admin = TestHelpers.create_user(%{is_super_admin: true})

      conn =
        ctx.conn
        |> recycle()
        |> put_req_header("authorization", "Bearer #{mint_api_key(super_admin, :super_admin)}")
        |> put_req_header("content-type", "application/vnd.api+json")
        |> get(sub_resource_path(Ecto.UUID.generate()))

      assert conn.status == 404
      assert %{"errors" => [%{"detail" => "Tenant not found"}]} = json_response(conn, 404)
    end

    test "a disabled tenant still answers 403 with the disabled message", ctx do
      disable!(ctx.tenant)

      conn = get(ctx.conn, sub_resource_path(ctx.tenant_id))
      assert conn.status == 403
      assert %{"errors" => [%{"detail" => "This tenant is disabled"}]} = json_response(conn, 403)
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────

  defp mint_api_key(user, role) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end
end
