defmodule AlterneraProxy.Contract.PipelinesApi.DeletePipelineTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import AlterneraProxy.PipelineFactory

  describe "DELETE /api/tenants/:tenant_id/pipelines/:pipeline_id" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization
      admin_user =
        AlterneraProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      # Create API key for authentication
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

      # Get the plaintext API key from metadata
      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      # Add API key to request headers (Authorization header with Bearer prefix)
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      pipeline =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Pipeline to Delete"
        })

      {:ok, tenant_id: tenant.id, pipeline: pipeline, conn: conn, admin_user: admin_user}
    end

    test "deletes an existing pipeline", %{conn: conn, tenant_id: tenant_id, pipeline: pipeline} do
      conn = delete(conn, "/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}")
      assert json_response(conn, 200)

      # Verify pipeline is deleted
      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}")
      assert json_response(conn, 404)
    end

    test "returns 404 for non-existent pipeline", %{conn: conn, tenant_id: tenant_id} do
      fake_id = Ecto.UUID.generate()
      conn = delete(conn, "/api/tenants/#{tenant_id}/pipelines/#{fake_id}")
      assert json_response(conn, 404)
    end

    test "returns 404 when deleting pipeline from different tenant", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant().id
      other_pipeline = insert_pipeline(%{tenant_id: other_tenant, name: "Other Tenant Pipeline"})

      conn = delete(conn, "/api/tenants/#{tenant_id}/pipelines/#{other_pipeline.id}")
      assert json_response(conn, 404)
    end
  end
end
