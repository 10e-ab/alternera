defmodule AlterneraProxy.Contract.EnvironmentsApi.DeleteTest do
  @moduledoc """
  Contract tests for DELETE /api/tenants/:tenant_id/environments/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "DELETE /api/tenants/:tenant_id/environments/:id" do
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

    test "deletes an environment", %{conn: conn, tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "To Delete"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/environments/#{env.id}")

      # AshJsonApi returns 200 with the deleted resource
      assert json = json_response(conn, 200)
      assert json["data"]["id"] == env.id

      # Verify it's deleted
      assert {:error, _} =
               AlterneraProxy.Testing.Environment
               |> Ash.get(env.id, tenant: tenant_id)
    end

    test "returns 404 for non-existent environment", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/environments/#{non_existent_id}")

      assert json_response(conn, 404)
    end

    test "cannot delete environment from different tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, other_env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Other"}, tenant: other_tenant.id)
        |> Ash.create(authorize?: false, tenant: other_tenant.id)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/environments/#{other_env.id}")

      assert json_response(conn, 404)
    end

    test "deletes associated variables when environment is deleted", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "With Variables"}, tenant: tenant_id)
        |> Ash.create(authorize?: false, tenant: tenant_id)

      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "TEST_VAR", value: "test", environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(authorize?: false, tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/environments/#{env.id}")

      # AshJsonApi returns 200 with the deleted resource
      assert json = json_response(conn, 200)
      assert json["data"]["id"] == env.id

      # Variables should be deleted too (cascade delete)
      require Ash.Query
      env_id = env.id

      {:ok, vars} =
        AlterneraProxy.Testing.Variable
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(environment_id == ^env_id)
        |> Ash.read(tenant: tenant_id, authorize?: false)

      assert vars == []
    end
  end
end
