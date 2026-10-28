defmodule AlterneraProxy.Contract.TenantsApi.DeleteTest do
  @moduledoc "DELETE /api/json/tenants/:id — same rules as the UI and MCP."
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures

  alias AlterneraProxy.Accounts.Tenant

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    admin = create_user(%{is_super_admin: true})

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          name: "Super Admin Key",
          role: :super_admin,
          expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/vnd.api+json")

    %{conn: conn}
  end

  test "refuses with 409 tenant_has_dependents and a structured blocker list", %{conn: conn} do
    tenant = create_tenant()
    seed_blocker!(:environments, tenant.id)

    conn = delete(conn, "/api/json/tenants/#{tenant.id}")
    assert %{"errors" => [error]} = json_response(conn, 409)
    assert error["code"] == "tenant_has_dependents"
    assert error["detail"] =~ "still enabled"
    assert error["detail"] =~ "1 environment"

    assert error["meta"]["blockers"] == [
             %{"kind" => "not_disabled", "count" => 1},
             %{"kind" => "environments", "count" => 1}
           ]

    assert {:ok, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "deletes a disabled, emptied tenant", %{conn: conn} do
    tenant = create_tenant() |> disable!()

    conn = delete(conn, "/api/json/tenants/#{tenant.id}")
    assert %{"data" => %{"id" => id}} = json_response(conn, 200)
    assert id == tenant.id
    assert {:error, _} = Ash.get(Tenant, tenant.id, authorize?: false)
  end

  test "the /api prefix routes to the same action", %{conn: conn} do
    tenant = create_tenant()
    conn = delete(conn, "/api/tenants/#{tenant.id}")
    assert %{"errors" => [%{"code" => "tenant_has_dependents"}]} = json_response(conn, 409)
  end
end
