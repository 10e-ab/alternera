defmodule Alternera.Contract.EnvironmentsApi.ListTest do
  @moduledoc """
  Contract tests for GET /api/tenants/:tenant_id/environments

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use AlterneraWeb.ConnCase, async: true

  describe "GET /api/tenants/:tenant_id/environments" do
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

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user}
    end

    test "a new tenant lists its built-in Saved environment alone", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments")

      assert json = json_response(conn, 200)
      assert [saved] = json["data"]
      assert saved["attributes"]["name"] == "Saved"
      assert saved["attributes"]["builtin"] == true
      assert saved["attributes"]["source"] == "saves"
      assert saved["attributes"]["position"] == 1
    end

    test "returns list of environments", %{conn: conn, tenant_id: tenant_id} do
      # Create environments for the tenant
      # First environment is automatically set as active
      {:ok, _env1} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Development"},
          tenant: tenant_id
        )
        |> Ash.create(authorize?: false, tenant: tenant_id)

      # Second environment is automatically inactive
      {:ok, _env2} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Production"},
          tenant: tenant_id
        )
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments")

      assert json = json_response(conn, 200)
      names = Enum.map(json["data"], & &1["attributes"]["name"])
      assert names == ["Saved", "Development", "Production"]
    end

    test "includes required fields in response", %{conn: conn, tenant_id: tenant_id} do
      # First environment is automatically set as active
      {:ok, _env} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Test", description: "Test environment", color: "#FF0000"},
          tenant: tenant_id
        )
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments")

      assert json = json_response(conn, 200)
      assert [_saved, env] = json["data"]

      # Required fields per contract
      assert env["id"]
      assert env["attributes"]["name"] == "Test"
      assert env["attributes"]["position"] == 2
      assert env["attributes"]["builtin"] == false

      # Optional fields
      assert env["attributes"]["description"] == "Test environment"
      assert env["attributes"]["color"] == "#FF0000"
      assert env["attributes"]["inserted_at"]
      assert env["attributes"]["updated_at"]
    end

    test "only returns environments for the specified tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = Alternera.TestHelpers.create_tenant()

      {:ok, _my_env} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "My Env"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      {:ok, _other_env} =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Other Env"}, tenant: other_tenant.id)
        |> Ash.create(authorize?: false, tenant: other_tenant.id)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/environments")

      assert json = json_response(conn, 200)
      assert Enum.map(json["data"], & &1["attributes"]["name"]) == ["Saved", "My Env"]
    end
  end
end
