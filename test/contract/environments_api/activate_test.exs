defmodule AlterneraProxy.Contract.EnvironmentsApi.ActivateTest do
  @moduledoc """
  Contract tests for POST /api/tenants/:tenant_id/environments/:id/activate

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "POST /api/tenants/:tenant_id/environments/:id/activate" do
    setup %{conn: conn} do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      admin_user =
        AlterneraProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      {:ok, api_key} =
        AlterneraProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: admin_user.id,
            name: "Test API Key",
            role: :super_admin,
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      {:ok, tenant_id: tenant.id, conn: conn}
    end

    test "activates an environment", %{conn: conn, tenant_id: tenant_id} do
      # First environment is automatically set as active
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments/#{env.id}/activate")

      # Generic action routes return 201 with raw JSON (not JSON:API format)
      assert json = json_response(conn, 201)
      assert json["is_active"] == true
      assert json["id"] == env.id
    end

    test "deactivates other environments when one is activated", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # First environment is automatically set as active
      {:ok, env1} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Development"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      # Second environment is automatically inactive
      {:ok, env2} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments/#{env2.id}/activate")

      # Generic action routes return 201 with raw JSON
      assert json = json_response(conn, 201)
      assert json["is_active"] == true

      # env1 should now be inactive
      {:ok, updated_env1} =
        AlterneraProxy.Testing.Environment
        |> Ash.get(env1.id, tenant: tenant_id, authorize?: false)

      assert updated_env1.is_active == false
    end

    test "returns 404 for non-existent environment", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments/#{non_existent_id}/activate")

      assert json_response(conn, 404)
    end

    test "cannot activate environment from different tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, other_env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Other"}, tenant: other_tenant.id)
        |> Ash.create(authorize?: false, tenant: other_tenant.id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments/#{other_env.id}/activate")

      assert json_response(conn, 404)
    end

    test "already active environment remains active", %{conn: conn, tenant_id: tenant_id} do
      # First environment is automatically set as active
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Active"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments/#{env.id}/activate")

      # Generic action routes return 201 with raw JSON
      assert json = json_response(conn, 201)
      assert json["is_active"] == true
      assert json["id"] == env.id
    end
  end
end
