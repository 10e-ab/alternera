defmodule AlterneraProxy.Contract.VariablesApi.ListTest do
  @moduledoc """
  Contract tests for GET /api/tenants/:tenant_id/variables

  Verifies the API contract from specs/015-add-environments-and/contracts/variables-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "GET /api/tenants/:tenant_id/variables" do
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

    test "returns empty list when no variables exist", %{conn: conn, tenant_id: tenant_id} do
      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables")

      assert json = json_response(conn, 200)
      assert json["data"] == []
    end

    test "returns list of variables", %{conn: conn, tenant_id: tenant_id} do
      {:ok, _var1} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://api.example.com", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var2} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_KEY", value: "secret-key", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 2

      keys = Enum.map(json["data"], & &1["attributes"]["key"])
      assert "BASE_URL" in keys
      assert "API_KEY" in keys
    end

    test "masks secret values in response", %{conn: conn, tenant_id: tenant_id} do
      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "SECRET_KEY", value: "super-secret-value", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables")

      assert json = json_response(conn, 200)
      assert [var] = json["data"]
      assert var["attributes"]["key"] == "SECRET_KEY"
      assert var["attributes"]["display_value"] == "••••••••"
      assert var["attributes"]["is_secret"] == true
    end

    test "shows actual value for non-secret variables", %{conn: conn, tenant_id: tenant_id} do
      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "PUBLIC_URL", value: "https://example.com", is_secret: false, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables")

      assert json = json_response(conn, 200)
      assert [var] = json["data"]
      assert var["attributes"]["display_value"] == "https://example.com"
      assert var["attributes"]["is_secret"] == false
    end

    test "filters by is_global query parameter", %{conn: conn, tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Development"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _global_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "GLOBAL_VAR", value: "global", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _env_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "ENV_VAR", value: "env", is_global: false, environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables?filter[is_global]=true")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
      assert hd(json["data"])["attributes"]["key"] == "GLOBAL_VAR"
    end

    test "filters by environment_id query parameter", %{conn: conn, tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _global_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "GLOBAL_VAR", value: "global", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _env_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "ENV_VAR", value: "env", is_global: false, environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables?filter[environment_id]=#{env.id}")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
      assert hd(json["data"])["attributes"]["key"] == "ENV_VAR"
    end

    test "only returns variables for the specified tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, _my_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "MY_VAR", value: "mine", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _other_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "OTHER_VAR", value: "other", is_global: true},
          tenant: other_tenant.id
        )
        |> Ash.create(tenant: other_tenant.id, authorize?: false)

      conn =
        conn
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/tenants/#{tenant_id}/variables")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
      assert hd(json["data"])["attributes"]["key"] == "MY_VAR"
    end
  end
end
