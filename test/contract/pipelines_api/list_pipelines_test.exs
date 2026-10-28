defmodule AlterneraProxy.Contract.PipelinesApi.ListPipelinesTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import AlterneraProxy.PipelineFactory

  describe "GET /api/tenants/:tenant_id/pipelines" do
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

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user, api_key: api_key}
    end

    test "returns empty list when no pipelines exist", %{conn: conn, tenant_id: tenant_id} do
      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines")

      assert json = json_response(conn, 200)
      assert json["data"] == []
    end

    test "returns list of pipelines for tenant", %{conn: conn, tenant_id: tenant_id} do
      # Create test pipelines
      _pipeline1 = insert_pipeline(%{tenant_id: tenant_id, name: "Pipeline 1", priority: 10})
      _pipeline2 = insert_pipeline(%{tenant_id: tenant_id, name: "Pipeline 2", priority: 20})

      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 2

      # Should be sorted by priority
      assert [first, second] = json["data"]
      assert first["attributes"]["name"] == "Pipeline 1"
      assert first["attributes"]["priority"] == 10
      assert second["attributes"]["name"] == "Pipeline 2"
      assert second["attributes"]["priority"] == 20
    end

    test "returns all pipelines regardless of enabled status", %{conn: conn, tenant_id: tenant_id} do
      insert_pipeline(%{tenant_id: tenant_id, name: "Enabled", enabled: true})
      insert_pipeline(%{tenant_id: tenant_id, name: "Disabled", enabled: false})

      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 2
    end

    test "does not return pipelines from other tenants", %{conn: conn, tenant_id: tenant_id} do
      other_tenant_id = AlterneraProxy.TestHelpers.create_tenant().id

      insert_pipeline(%{tenant_id: tenant_id, name: "My Pipeline"})
      insert_pipeline(%{tenant_id: other_tenant_id, name: "Other Tenant Pipeline"})

      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
      assert hd(json["data"])["attributes"]["name"] == "My Pipeline"
    end

    test "returns 400 for invalid tenant ID", %{conn: conn} do
      conn = get(conn, "/api/tenants/invalid-uuid/pipelines")
      assert json_response(conn, 400)
    end
  end
end
