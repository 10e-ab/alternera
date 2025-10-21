defmodule ReactiveProxy.Contract.RoutingRulesApi.UpdateRuleTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  describe "PATCH /api/tenants/:tenant_id/routing-rules/:rule_id" do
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
          name: "Original Rule",
          host_pattern: "original.com",
          priority: 50,
          enabled: true
        })

      {:ok, tenant_id: tenant.id, rule: rule, conn: conn, admin_user: admin_user}
    end

    test "updates an existing routing rule", %{conn: conn, tenant_id: tenant_id, rule: rule} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "name" => "Updated Rule",
            "host_pattern" => "updated.com",
            "priority" => 25,
            "enabled" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{rule.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "Updated Rule"
      assert json["data"]["attributes"]["host_pattern"] == "updated.com"
      assert json["data"]["attributes"]["priority"] == 25
      assert json["data"]["attributes"]["enabled"] == false
    end

    test "partial update preserves other fields", %{conn: conn, tenant_id: tenant_id, rule: rule} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "priority" => 10
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{rule.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["priority"] == 10
      assert json["data"]["attributes"]["name"] == "Original Rule"
      assert json["data"]["attributes"]["host_pattern"] == "original.com"
    end

    test "validates unique name within tenant", %{conn: conn, tenant_id: tenant_id, rule: rule} do
      insert_routing_rule(%{tenant_id: tenant_id, name: "Another Rule"})

      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "name" => "Another Rule"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{rule.id}", params)

      assert json = json_response(conn, 500)
      assert json["errors"]
    end

    test "returns 404 for non-existent rule", %{conn: conn, tenant_id: tenant_id} do
      fake_id = Ecto.UUID.generate()

      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "name" => "Update"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{fake_id}", params)

      assert json_response(conn, 404)
    end

    test "returns 404 when updating rule from different tenant", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      other_tenant = Ecto.UUID.generate()
      other_rule = insert_routing_rule(%{tenant_id: other_tenant, name: "Other Tenant Rule"})

      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "name" => "Update"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{other_rule.id}", params)

      assert json_response(conn, 404)
    end

    test "successful update returns updated data", %{conn: conn, tenant_id: tenant_id, rule: rule} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "enabled" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/routing-rules/#{rule.id}", params)

      json = json_response(conn, 200)

      assert json["data"]["attributes"]["enabled"] == false
      assert json["data"]["attributes"]["name"] == "Original Rule"
    end
  end
end
