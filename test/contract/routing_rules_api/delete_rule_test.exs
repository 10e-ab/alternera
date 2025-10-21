defmodule ReactiveProxy.Contract.RoutingRulesApi.DeleteRuleTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  describe "DELETE /api/tenants/:tenant_id/routing-rules/:rule_id" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = ReactiveProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization
      admin_user =
        ReactiveProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      # Create API key for authentication
      {:ok, api_key} =
        ReactiveProxy.Accounts.ApiKey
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

      # Add API key to request headers (Authorization header with Bearer prefix)
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      rule =
        insert_routing_rule(%{
          tenant_id: tenant.id,
          name: "Rule to Delete"
        })

      {:ok, tenant_id: tenant.id, rule: rule, conn: conn, admin_user: admin_user}
    end

    test "deletes an existing routing rule", %{conn: conn, tenant_id: tenant_id, rule: rule} do
      conn = delete(conn, "/api/tenants/#{tenant_id}/routing-rules/#{rule.id}")
      assert json_response(conn, 200)

      # Verify rule is deleted
      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules/#{rule.id}")
      assert json_response(conn, 404)
    end

    test "returns 404 for non-existent rule", %{conn: conn, tenant_id: tenant_id} do
      fake_id = Ecto.UUID.generate()
      conn = delete(conn, "/api/tenants/#{tenant_id}/routing-rules/#{fake_id}")
      assert json_response(conn, 404)
    end

    test "returns 404 when deleting rule from different tenant", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      other_tenant = Ecto.UUID.generate()
      other_rule = insert_routing_rule(%{tenant_id: other_tenant, name: "Other Tenant Rule"})

      conn = delete(conn, "/api/tenants/#{tenant_id}/routing-rules/#{other_rule.id}")
      assert json_response(conn, 404)
    end
  end
end
