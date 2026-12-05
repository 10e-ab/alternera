defmodule Alternera.Contract.EnvironmentsApi.GetTest do
  @moduledoc """
  Contract tests for GET /api/tenants/:tenant_id/environments/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use AlterneraWeb.ConnCase, async: true

  describe "GET /api/tenants/:tenant_id/environments/:id" do
    setup %{conn: conn} do
      tenant = Alternera.TestHelpers.create_tenant()

      admin_user =
        Alternera.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      {:ok, api_key} =
        Alternera.Accounts.ApiKey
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

    test "returns environment by id", %{conn: conn, tenant_id: tenant_id} do
      # First environment is automatically set as active
      {:ok, env} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Development", description: "Dev env", color: "#22C55E"},
          tenant: tenant_id
        )
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments/#{env.id}")

      assert json = json_response(conn, 200)
      assert json["data"]["id"] == env.id
      assert json["data"]["attributes"]["name"] == "Development"
      assert json["data"]["attributes"]["description"] == "Dev env"
      assert json["data"]["attributes"]["color"] == "#22C55E"
      # After the tenant's built-in Saved environment
      assert json["data"]["attributes"]["position"] == 2
    end

    test "returns 404 for non-existent environment", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments/#{non_existent_id}")

      assert json_response(conn, 404)
    end

    test "returns 404 for environment from different tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = Alternera.TestHelpers.create_tenant()

      {:ok, other_env} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Other"}, tenant: other_tenant.id)
        |> Ash.create(authorize?: false, tenant: other_tenant.id)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments/#{other_env.id}")

      assert json_response(conn, 404)
    end
  end
end
