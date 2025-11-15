defmodule ReactiveProxy.Contract.RoutingRulesApi.CreateRuleTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  describe "POST /api/tenants/:tenant_id/routing-rules" do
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

    test "creates a new routing rule", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "New Rule",
            "description" => "Test rule creation",
            "host_pattern" => "api.example.com",
            "priority" => 50,
            "enabled" => true,
            "conditions" => [
              %{"type" => "method", "value" => "GET"}
            ],
            "request_transformations" => [
              %{
                "type" => "headers",
                "add" => %{"X-Custom" => "value"}
              }
            ]
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "New Rule"
      assert json["data"]["attributes"]["host_pattern"] == "api.example.com"
      assert json["data"]["attributes"]["priority"] == 50
      assert json["data"]["attributes"]["tenant_id"] == tenant_id
      assert json["data"]["id"]
    end

    test "validates required fields", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "description" => "Missing required fields"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/name"))

      assert Enum.any?(
               json["errors"],
               &(&1["source"]["pointer"] == "/data/attributes/host_pattern")
             )
    end

    test "validates unique name per tenant", %{conn: conn, tenant_id: tenant_id} do
      insert_routing_rule(%{tenant_id: tenant_id, name: "Duplicate Name"})

      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Duplicate Name",
            "host_pattern" => "test.com"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 500)
      assert json["errors"]
    end

    test "allows same name in different tenants", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = Ecto.UUID.generate()
      insert_routing_rule(%{tenant_id: other_tenant, name: "Shared Name"})

      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Shared Name",
            "host_pattern" => "test.com"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json_response(conn, 201)
    end

    test "accepts valid host pattern format", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Valid Pattern",
            "host_pattern" => "api.example.com"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "Valid Pattern"
      assert json["data"]["attributes"]["host_pattern"] == "api.example.com"
    end

    test "sets default values", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Default Values",
            "host_pattern" => "default.com"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["priority"] == 100
      assert json["data"]["attributes"]["enabled"] == true
      assert json["data"]["attributes"]["conditions"] == []
      assert json["data"]["attributes"]["request_transformations"] == []
    end

    test "validates priority range", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Invalid Priority",
            "host_pattern" => "test.com",
            "priority" => -1
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/priority"))
    end

    test "accepts complex transformations", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "routing_rule",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Complex Rule",
            "host_pattern" => "*.example.com",
            "conditions" => [
              %{
                "type" => "path",
                "pattern" => "^/api/.*",
                "match_type" => "regex"
              },
              %{
                "type" => "header",
                "name" => "X-API-Version",
                "value" => "v2"
              }
            ],
            "request_transformations" => [
              %{
                "type" => "rewrite_host",
                "target_host" => "backend.internal:9000"
              },
              %{
                "type" => "headers",
                "add" => %{
                  "X-Forwarded-For" => "${client_ip}",
                  "X-Request-ID" => "${request_id}"
                },
                "remove" => ["Cookie", "Authorization"],
                "modify" => %{
                  "Host" => "backend.internal"
                }
              }
            ],
            "response_transformations" => [
              %{
                "type" => "headers",
                "add" => %{
                  "X-Proxy-Version" => "1.0"
                }
              }
            ]
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/routing-rules", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "Complex Rule"
      assert json["data"]["attributes"]["host_pattern"] == "*.example.com"

      # Check conditions array format
      assert [path_condition, header_condition] = json["data"]["attributes"]["conditions"]
      assert path_condition["type"] == "path"
      assert path_condition["pattern"] == "^/api/.*"
      assert header_condition["type"] == "header"
      assert header_condition["name"] == "X-API-Version"

      # Check transformations array format
      assert [rewrite_transform, headers_transform] =
               json["data"]["attributes"]["request_transformations"]

      assert rewrite_transform["type"] == "rewrite_host"
      assert rewrite_transform["target_host"] == "backend.internal:9000"
      assert headers_transform["type"] == "headers"
      assert "Cookie" in headers_transform["remove"]
    end
  end
end
