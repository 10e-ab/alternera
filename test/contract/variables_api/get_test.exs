defmodule AlterneraProxy.Contract.VariablesApi.GetTest do
  @moduledoc """
  Contract tests for GET /api/tenants/:tenant_id/variables/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/variables-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "GET /api/tenants/:tenant_id/variables/:id" do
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

    test "returns variable by id", %{conn: conn, tenant_id: tenant_id} do
      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{
            key: "BASE_URL",
            value: "https://api.example.com",
            description: "Base URL",
            is_global: true
          },
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables/#{var.id}")

      assert json = json_response(conn, 200)
      assert json["data"]["id"] == var.id
      assert json["data"]["attributes"]["key"] == "BASE_URL"
      assert json["data"]["attributes"]["display_value"] == "https://api.example.com"
      assert json["data"]["attributes"]["description"] == "Base URL"
      assert json["data"]["attributes"]["is_global"] == true
      assert json["data"]["attributes"]["is_secret"] == false
    end

    test "masks secret value in response", %{conn: conn, tenant_id: tenant_id} do
      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_KEY", value: "super-secret", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables/#{var.id}")

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["display_value"] == "••••••••"
      assert json["data"]["attributes"]["is_secret"] == true
    end

    test "returns 404 for non-existent variable", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables/#{non_existent_id}")

      assert json_response(conn, 404)
    end

    test "returns 404 for variable from different tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, other_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "OTHER", value: "other", is_global: true},
          tenant: other_tenant.id
        )
        |> Ash.create(tenant: other_tenant.id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables/#{other_var.id}")

      assert json_response(conn, 404)
    end

    test "includes environment relationship for environment variables", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "PROD_URL", value: "https://prod.com", environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables/#{var.id}")

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["environment_id"] == env.id
      assert json["data"]["attributes"]["is_global"] == false
    end
  end
end
