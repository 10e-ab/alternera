defmodule ReactiveProxy.Contract.RoutingRulesApi.CompileRulesTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  describe "POST /api/tenants/:tenant_id/routing-rules/compile" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = ReactiveProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization (only Tenant Admins can compile)
      admin_user =
        ReactiveProxy.TestHelpers.create_user(%{
          is_super_admin: false,
          role: :tenant_admin,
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
          authorize?: false
        )
        |> Ash.create()

      # Get the plaintext API key from metadata
      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      # Add API key to request headers (Authorization header with Bearer prefix)
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user, api_key: api_key}
    end

    test "starts compilation successfully with valid rules", %{conn: conn, tenant_id: tenant_id} do
      # Create some routing rules for the tenant
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule 1",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "method", "value" => "GET"}]
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule 2",
        host_pattern: "*.staging.com",
        enabled: true,
        priority: 20,
        conditions: [%{"type" => "path", "pattern" => "/api/*", "match_type" => "glob"}]
      })

      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 202)
      assert json["data"]["type"] == "compilation"
      assert json["data"]["attributes"]["status"] == "started"
      assert json["data"]["attributes"]["compilation_id"]
      assert json["data"]["attributes"]["started_at"]
      refute json["data"]["attributes"]["completed_at"]
      refute json["data"]["attributes"]["error"]
    end

    test "returns error when no rules exist", %{conn: conn, tenant_id: tenant_id} do
      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 400)
      assert json["errors"]

      assert Enum.any?(json["errors"], fn error ->
               String.contains?(error["detail"], "No routing rules found for compilation")
             end)
    end

    test "returns error when all rules are disabled", %{conn: conn, tenant_id: tenant_id} do
      # Create disabled routing rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Disabled Rule",
        host_pattern: "api.example.com",
        enabled: false,
        priority: 10
      })

      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 400)
      assert json["errors"]

      assert Enum.any?(json["errors"], fn error ->
               String.contains?(error["detail"], "No enabled routing rules found for compilation")
             end)
    end

    test "prevents compilation when another compilation is in progress", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create a routing rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule",
        host_pattern: "api.example.com",
        enabled: true
      })

      # Start first compilation
      conn1 = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")
      assert json_response(conn1, 202)

      # Try to start second compilation immediately
      conn2 = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn2, 409)
      assert json["errors"]

      assert Enum.any?(json["errors"], fn error ->
               String.contains?(error["detail"], "Compilation already in progress")
             end)
    end

    test "requires Tenant Admin role", %{tenant_id: tenant_id} do
      # Create regular user (not admin)
      regular_user =
        ReactiveProxy.TestHelpers.create_user(%{
          role: :member,
          current_tenant_id: tenant_id
        })

      # Create API key for regular user
      {:ok, api_key} =
        ReactiveProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            user_id: regular_user.id,
            name: "Regular User API Key",
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{plaintext_key}")
        |> put_req_header("content-type", "application/vnd.api+json")

      # Create a routing rule
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule",
        host_pattern: "api.example.com",
        enabled: true
      })

      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 403)
      assert json["errors"]

      assert Enum.any?(json["errors"], fn error ->
               String.contains?(error["detail"], "Insufficient permissions")
             end)
    end

    test "validates tenant exists", %{conn: conn} do
      non_existent_tenant_id = Ecto.UUID.generate()

      conn = post(conn, "/api/tenants/#{non_existent_tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 404)
      assert json["errors"]

      assert Enum.any?(json["errors"], fn error ->
               String.contains?(error["detail"], "Tenant not found")
             end)
    end

    test "returns compilation details with rule count and estimated duration", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create multiple routing rules with different complexities
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Simple Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: []
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Complex Rule",
        host_pattern: "*.staging.com",
        enabled: true,
        priority: 20,
        conditions: [
          %{"type" => "path", "pattern" => "/api/v[0-9]+/.*", "match_type" => "regex"},
          %{"type" => "headers", "name" => "X-API-Version", "value" => "2.0"}
        ],
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "backend.internal"},
          %{"type" => "headers", "add" => %{"X-Proxy" => "true"}}
        ]
      })

      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 202)
      assert json["data"]["attributes"]["rule_count"] == 2
      assert json["data"]["attributes"]["estimated_duration_seconds"]
      assert json["data"]["attributes"]["estimated_duration_seconds"] > 0
      assert json["data"]["attributes"]["compilation_id"]
    end

    test "handles rules with complex regex patterns", %{conn: conn, tenant_id: tenant_id} do
      # Create rule with complex regex that needs compilation
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Regex Rule",
        host_pattern: "api.example.com",
        enabled: true,
        priority: 10,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "^/api/v(?P<version>[0-9]+)/users/(?P<user_id>[a-f0-9-]{36})/posts$",
            "match_type" => "regex"
          },
          %{
            "type" => "headers",
            "name" => "User-Agent",
            "pattern" => "^Mobile|^Tablet",
            "match_type" => "regex"
          }
        ]
      })

      conn = post(conn, "/api/tenants/#{tenant_id}/routing-rules/compile")

      assert json = json_response(conn, 202)
      assert json["data"]["attributes"]["status"] == "started"
      assert json["data"]["attributes"]["rule_count"] == 1
      # Complex rules should have longer estimated duration
      assert json["data"]["attributes"]["estimated_duration_seconds"] >= 5
    end
  end
end
