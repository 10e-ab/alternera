defmodule AlterneraProxyWeb.JsonApi.DisabledTenantTest do
  @moduledoc """
  A disabled tenant refuses every tenant-scoped JSON:API operation with 403 —
  except managing the tenant record itself, which must stay reachable because
  `PATCH /tenants/:id/basic` is how a tenant gets re-enabled over the API
  (`AshJsonApiRouter.validate_tenant_enabled/2`).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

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

    test "a super admin's PATCH /:id/basic re-enables a disabled tenant", ctx do
      AlterneraProxy.Licensing.put_test_override(:features, %{super_admin_bypass: true})
      disable!(ctx.tenant)
      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 403

      super_admin = TestHelpers.create_user(%{is_super_admin: true})

      conn =
        ctx.conn
        |> recycle()
        |> put_req_header("authorization", "Bearer #{mint_api_key(super_admin, :super_admin)}")
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/json/tenants/#{ctx.tenant_id}/basic", enable_body())

      assert conn.status == 200
      assert json_response(conn, 200)["data"]["attributes"]["disabled"] == false

      assert get(ctx.conn, sub_resource_path(ctx.tenant_id)).status == 200
    end

    # Disabling a tenant suspends it. A tenant admin could undo a super
    # admin's disable with this same PATCH.
    test "a tenant admin's PATCH cannot change it, in either direction", ctx do
      disable!(ctx.tenant)

      conn = patch(ctx.conn, "/api/json/tenants/#{ctx.tenant_id}/basic", enable_body())
      assert conn.status == 403
      assert Ash.get!(AlterneraProxy.Accounts.Tenant, ctx.tenant_id, authorize?: false).disabled

      other = TestHelpers.create_tenant()
      TestHelpers.create_membership(ctx.admin, other)

      body = %{"data" => %{"type" => "tenant", "attributes" => %{"disabled" => true}}}
      assert patch(ctx.conn, "/api/json/tenants/#{other.id}/basic", body).status == 403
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

  # The router reads the tenant out of the path itself. A spelling it did not
  # recognise left the request with no tenant at all, and every check above
  # was skipped while Ash still cast the id and served the route.
  describe "the tenant id's spelling" do
    test "an upper-case tenant id is held to the same checks", ctx do
      disable!(ctx.tenant)
      upper = String.upcase(ctx.tenant_id)

      conn = get(ctx.conn, sub_resource_path(upper))
      assert conn.status == 403
      assert %{"errors" => [%{"detail" => "This tenant is disabled"}]} = json_response(conn, 403)
    end

    test "an upper-case id of a tenant the key may not use is refused", ctx do
      other = TestHelpers.create_tenant()

      conn = get(ctx.conn, sub_resource_path(String.upcase(other.id)))
      assert conn.status == 403
    end

    test "an upper-case id of the caller's own tenant is served", ctx do
      assert get(ctx.conn, sub_resource_path(String.upcase(ctx.tenant_id))).status == 200
    end

    test "a tenant segment that is not a UUID is refused", ctx do
      conn = get(ctx.conn, "/api/json/tenants/not-a-uuid/proxy-users")
      assert conn.status == 400
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────

  defp enable_body,
    do: %{"data" => %{"type" => "tenant", "attributes" => %{"disabled" => false}}}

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
