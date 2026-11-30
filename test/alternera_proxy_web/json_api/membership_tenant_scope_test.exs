defmodule AlterneraProxyWeb.JsonApi.MembershipTenantScopeTest do
  @moduledoc """
  `GET` and `PATCH /api/tenants/:tenant_id/memberships/:id` through the real
  router with a real API key. `UserTenantMembership` is not multitenant, so
  the path's tenant has to reach the query some other way: a membership of
  another tenant must not be readable or changeable through this tenant's
  path, even for a caller who administers both.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup do
    AlterneraProxy.Licensing.put_test_override(:features, %{multi_tenant: true})

    tenant_a = TestHelpers.create_tenant()
    tenant_b = TestHelpers.create_tenant()

    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant_a, "tenant_admin")
    TestHelpers.create_membership(admin, tenant_b, "tenant_admin")

    other = TestHelpers.create_user(%{})
    in_a = TestHelpers.create_membership(other, tenant_a, "log_viewer")
    in_b = TestHelpers.create_membership(other, tenant_b, "log_viewer")

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          tenant_id: tenant_a.id,
          name: "membership-scope-#{System.unique_integer([:positive])}",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    %{
      tenant_a: tenant_a,
      in_a: in_a,
      in_b: in_b,
      key: api_key.__metadata__[:plaintext_api_key]
    }
  end

  defp bearer(conn, key) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp patch_body(id) do
    %{"data" => %{"type" => "membership", "id" => id, "attributes" => %{"role" => "test_admin"}}}
  end

  test "a membership of the path's tenant is readable", ctx do
    conn =
      ctx.conn
      |> bearer(ctx.key)
      |> get("/api/tenants/#{ctx.tenant_a.id}/memberships/#{ctx.in_a.id}")

    assert %{"data" => %{"id" => id}} = json_response(conn, 200)
    assert id == ctx.in_a.id
  end

  test "a membership of another tenant is not readable through this tenant's path", ctx do
    conn =
      ctx.conn
      |> bearer(ctx.key)
      |> get("/api/tenants/#{ctx.tenant_a.id}/memberships/#{ctx.in_b.id}")

    assert conn.status in [403, 404]
  end

  test "a membership of another tenant is not changeable through this tenant's path", ctx do
    conn =
      ctx.conn
      |> bearer(ctx.key)
      |> patch(
        "/api/tenants/#{ctx.tenant_a.id}/memberships/#{ctx.in_b.id}",
        Jason.encode!(patch_body(ctx.in_b.id))
      )

    assert conn.status in [403, 404]

    assert Ash.get!(AlterneraProxy.Accounts.UserTenantMembership, ctx.in_b.id, authorize?: false).role ==
             :log_viewer
  end
end
