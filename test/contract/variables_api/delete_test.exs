defmodule AlterneraProxy.Contract.VariablesApi.DeleteTest do
  @moduledoc """
  Contract tests for DELETE /api/tenants/:tenant_id/variables/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/variables-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "DELETE /api/tenants/:tenant_id/variables/:id" do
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

    test "deletes a variable", %{conn: conn, tenant_id: tenant_id} do
      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "TO_DELETE", value: "delete me", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/variables/#{var.id}")

      # AshJsonApi returns 200 with the deleted resource
      assert json = json_response(conn, 200)
      assert json["data"]["id"] == var.id

      # Verify it's deleted
      assert {:error, _} =
               AlterneraProxy.Testing.Variable
               |> Ash.get(var.id, tenant: tenant_id)
    end

    test "returns 404 for non-existent variable", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/variables/#{non_existent_id}")

      assert json_response(conn, 404)
    end

    test "cannot delete variable from different tenant", %{conn: conn, tenant_id: tenant_id} do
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
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/variables/#{other_var.id}")

      assert json_response(conn, 404)
    end

    test "deleting secret variable clears encrypted data", %{conn: conn, tenant_id: tenant_id} do
      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "SECRET", value: "super-secret", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> delete("/api/tenants/#{tenant_id}/variables/#{var.id}")

      # AshJsonApi returns 200 with the deleted resource
      assert json = json_response(conn, 200)
      assert json["data"]["id"] == var.id

      # Variable should be completely deleted
      assert {:error, _} =
               AlterneraProxy.Testing.Variable
               |> Ash.get(var.id, tenant: tenant_id)
    end
  end
end
