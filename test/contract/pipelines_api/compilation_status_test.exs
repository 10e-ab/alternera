defmodule AlterneraProxy.Contract.PipelinesApi.CompilationStatusTest do
  use AlterneraProxyWeb.ConnCase, async: true

  # Helper to extract the first compilation status from the array response
  defp get_compilation_status(json) do
    case json["data"] do
      [] -> nil
      [status | _] -> status
      _ -> nil
    end
  end

  describe "GET /api/tenants/:tenant_id/pipeline-compilation-status" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization
      admin_user =
        AlterneraProxy.TestHelpers.create_user(%{
          is_super_admin: false,
          role: :tenant_admin,
          current_tenant_id: tenant.id
        })

      # Create API key for authentication
      {:ok, api_key} =
        AlterneraProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            user_id: admin_user.id,
            name: "Test API Key",
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id)

      # Get the plaintext API key from metadata
      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      # Add API key to request headers
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user, api_key: api_key}
    end

    test "returns 'idle' status when no compilation has been run", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      conn = get(conn, "/api/tenants/#{tenant_id}/pipeline-compilation-status")

      assert json = json_response(conn, 200)
      # Response is an array, check if empty or has status
      status = get_compilation_status(json)

      assert json["data"] == [] ||
               (status && status["type"] == "pipeline_compilation_status" &&
                  status["attributes"]["status"] in ["idle", nil])
    end

    test "requires authentication", %{tenant_id: tenant_id} do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/vnd.api+json")

      conn = get(conn, "/api/tenants/#{tenant_id}/pipeline-compilation-status")

      assert response(conn, 401)
    end

    test "requires tenant access", %{conn: conn} do
      # Try to access status for a different tenant
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      conn = get(conn, "/api/tenants/#{other_tenant.id}/pipeline-compilation-status")

      # User is not a member of the other tenant, so authorization fails with 403
      assert json = json_response(conn, 403)
      assert [error] = json["errors"]
      assert error["status"] == "403"
      assert error["title"] == "Forbidden"
    end

    test "validates tenant exists", %{conn: conn} do
      non_existent_tenant_id = Ecto.UUID.generate()

      conn = get(conn, "/api/tenants/#{non_existent_tenant_id}/pipeline-compilation-status")

      # User is not a member of the non-existent tenant, so authorization fails with 403
      assert json = json_response(conn, 403)
      assert [error] = json["errors"]
      assert error["status"] == "403"
      assert error["title"] == "Forbidden"
    end
  end
end
