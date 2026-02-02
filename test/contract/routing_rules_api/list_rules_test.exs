defmodule ReactiveProxy.Contract.RoutingRulesApi.ListRulesTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  describe "GET /api/tenants/:tenant_id/routing-rules" do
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

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user, api_key: api_key}
    end

    test "returns empty list when no rules exist", %{conn: conn, tenant_id: tenant_id} do
      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules")

      assert json = json_response(conn, 200)
      assert json["data"] == []
    end

    test "returns list of routing rules for tenant", %{conn: conn, tenant_id: tenant_id} do
      # Create test rules
      _rule1 = insert_routing_rule(%{tenant_id: tenant_id, name: "Rule 1", priority: 10})
      _rule2 = insert_routing_rule(%{tenant_id: tenant_id, name: "Rule 2", priority: 20})

      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 2

      # Should be sorted by priority
      assert [first, second] = json["data"]
      assert first["attributes"]["name"] == "Rule 1"
      assert first["attributes"]["priority"] == 10
      assert second["attributes"]["name"] == "Rule 2"
      assert second["attributes"]["priority"] == 20
    end

    test "returns all rules regardless of enabled status", %{conn: conn, tenant_id: tenant_id} do
      insert_routing_rule(%{tenant_id: tenant_id, name: "Enabled", enabled: true})
      insert_routing_rule(%{tenant_id: tenant_id, name: "Disabled", enabled: false})

      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 2
    end

    test "returns all results without pagination", %{conn: conn, tenant_id: tenant_id} do
      # Create 5 rules (enough to verify no pagination limit)
      for i <- 1..5 do
        insert_routing_rule(%{tenant_id: tenant_id, name: "Rule #{i}", priority: i})
      end

      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 5
    end

    test "does not return rules from other tenants", %{conn: conn, tenant_id: tenant_id} do
      other_tenant_id = Ecto.UUID.generate()

      insert_routing_rule(%{tenant_id: tenant_id, name: "My Rule"})
      insert_routing_rule(%{tenant_id: other_tenant_id, name: "Other Tenant Rule"})

      conn = get(conn, "/api/tenants/#{tenant_id}/routing-rules")

      assert json = json_response(conn, 200)
      assert length(json["data"]) == 1
      assert hd(json["data"])["attributes"]["name"] == "My Rule"
    end

    test "returns 400 for invalid tenant ID", %{conn: conn} do
      conn = get(conn, "/api/tenants/invalid-uuid/routing-rules")
      assert json_response(conn, 400)
    end
  end
end
