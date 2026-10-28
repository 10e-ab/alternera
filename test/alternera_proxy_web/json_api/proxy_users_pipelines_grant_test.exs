defmodule AlterneraProxyWeb.JsonApi.ProxyUsersPipelinesGrantTest do
  @moduledoc """
  JSON:API contract for the `pipelines_may_act_as` grant on
  `/api/json/tenants/:tenant_id/proxy-users`: returned by default, settable
  by a tenant admin's key, refused to a test admin's.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    tester = TestHelpers.create_user(%{})
    TestHelpers.create_membership(tester, tenant, "test_admin")

    conn = put_req_header(conn, "content-type", "application/vnd.api+json")

    {:ok,
     conn: conn,
     tenant: tenant,
     admin_key: mint_api_key(admin, :tenant_admin),
     tester_key: mint_api_key(tester, :test_admin)}
  end

  defp as(conn, key), do: put_req_header(conn, "authorization", "Bearer #{key}")

  defp user_path(tenant, id), do: "/api/json/tenants/#{tenant.id}/proxy-users/#{id}"

  defp body(granted) do
    %{
      "data" => %{
        "type" => "proxy_user",
        "attributes" => %{"pipelines_may_act_as" => granted}
      }
    }
  end

  test "a proxy user is returned with the grant off", ctx do
    user = TestHelpers.create_proxy_user(ctx.tenant, %{})

    json =
      ctx.conn |> as(ctx.admin_key) |> get(user_path(ctx.tenant, user.id)) |> json_response(200)

    assert json["data"]["attributes"]["pipelines_may_act_as"] == false
  end

  test "a tenant admin's key grants and revokes it", ctx do
    user = TestHelpers.create_proxy_user(ctx.tenant, %{})

    conn = ctx.conn |> as(ctx.admin_key) |> patch(user_path(ctx.tenant, user.id), body(true))
    assert json_response(conn, 200)["data"]["attributes"]["pipelines_may_act_as"] == true

    conn = ctx.conn |> as(ctx.admin_key) |> patch(user_path(ctx.tenant, user.id), body(false))
    assert json_response(conn, 200)["data"]["attributes"]["pipelines_may_act_as"] == false
  end

  test "a test admin's key is refused", ctx do
    user = TestHelpers.create_proxy_user(ctx.tenant, %{})

    conn = ctx.conn |> as(ctx.tester_key) |> patch(user_path(ctx.tenant, user.id), body(true))
    assert conn.status in [401, 403]
  end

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
