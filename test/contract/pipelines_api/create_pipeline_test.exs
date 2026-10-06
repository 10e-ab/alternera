defmodule ReactiveProxy.Contract.PipelinesApi.CreatePipelineTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.PipelineFactory

  describe "POST /api/tenants/:tenant_id/pipelines" do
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

      {:ok, tenant_id: tenant.id, conn: conn, admin_user: admin_user, api_key: api_key}
    end

    test "creates a new pipeline", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "New Pipeline",
            "description" => "Test pipeline creation",
            "host_pattern" => "api.example.com",
            "priority" => 50,
            "enabled" => true,
            "conditions" => [
              %{"type" => "method", "value" => "GET"}
            ],
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "direction" => "request",
                  "rewrites" => [%{"type" => "headers", "add" => %{"X-Custom" => "value"}}]
                }
              }
            ]
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "New Pipeline"
      assert json["data"]["attributes"]["host_pattern"] == "api.example.com"
      assert json["data"]["attributes"]["priority"] == 50
      assert json["data"]["attributes"]["tenant_id"] == tenant_id
      assert json["data"]["id"]
      # A step sent without a step id gets its default.
      assert [%{"id" => "rewrite-1", "plugin" => "rewrite"}] =
               json["data"]["attributes"]["steps"]
    end

    test "validates required fields", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "description" => "Missing required fields"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/name"))

      assert Enum.any?(
               json["errors"],
               &(&1["source"]["pointer"] == "/data/attributes/host_pattern")
             )
    end

    test "validates unique name per tenant", %{conn: conn, tenant_id: tenant_id} do
      insert_pipeline(%{tenant_id: tenant_id, name: "Duplicate Name"})

      params = %{
        "data" => %{
          "type" => "pipeline",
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
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 400)
      assert [%{"source" => %{"pointer" => "/data/attributes/name"}} | _] = json["errors"]
    end

    test "allows same name in different tenants", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = ReactiveProxy.TestHelpers.create_tenant().id
      insert_pipeline(%{tenant_id: other_tenant, name: "Shared Name"})

      params = %{
        "data" => %{
          "type" => "pipeline",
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
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json_response(conn, 201)
    end

    test "accepts valid host pattern format", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "pipeline",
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
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "Valid Pattern"
      assert json["data"]["attributes"]["host_pattern"] == "api.example.com"
    end

    test "sets default values", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "pipeline",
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
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["priority"] == 100
      assert json["data"]["attributes"]["enabled"] == true
      assert json["data"]["attributes"]["conditions"] == []
      assert json["data"]["attributes"]["steps"] == []
    end

    test "validates priority range", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "pipeline",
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
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/priority"))
    end

    test "accepts a Transform step with complex transformations", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Complex Pipeline",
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
            "steps" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "direction" => "request",
                  "rewrites" => [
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
                  ]
                }
              },
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "direction" => "response",
                  "rewrites" => [
                    %{"type" => "headers", "add" => %{"X-Proxy-Version" => "1.0"}}
                  ]
                }
              }
            ]
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/pipelines", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "Complex Pipeline"
      assert json["data"]["attributes"]["host_pattern"] == "*.example.com"

      # Check conditions array format
      assert [path_condition, header_condition] = json["data"]["attributes"]["conditions"]
      assert path_condition["type"] == "path"
      assert path_condition["pattern"] == "^/api/.*"
      assert header_condition["type"] == "header"
      assert header_condition["name"] == "X-API-Version"

      # The transformations come back inside the two transform steps, as sent
      assert [
               %{
                 "plugin" => "rewrite",
                 "settings" => %{"direction" => "request", "rewrites" => request}
               },
               %{"plugin" => "rewrite", "settings" => %{"direction" => "response"}}
             ] = json["data"]["attributes"]["steps"]

      assert [rewrite_transform, headers_transform] = request

      assert rewrite_transform["type"] == "rewrite_host"
      assert rewrite_transform["target_host"] == "backend.internal:9000"
      assert headers_transform["type"] == "headers"
      assert "Cookie" in headers_transform["remove"]
    end

    test "a step the plugin refuses answers 400 naming the step", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      steps = [
        %{"plugin" => "rewrite", "settings" => %{"direction" => "request"}},
        %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
      ]

      json = post_pipeline(conn, tenant_id, %{"name" => "Bad Step", "steps" => steps}, 400)
      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(details, &(&1 =~ "step 2" and &1 =~ "timeout_ms=50")),
             inspect(json["errors"])
    end

    test "a step's enabled is stored and returned; a non-boolean answers 400", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      step = %{
        "plugin" => "rewrite",
        "enabled" => false,
        "settings" => %{
          "direction" => "request",
          "rewrites" => [%{"type" => "headers", "add" => %{"X-Off" => "1"}}]
        }
      }

      json = post_pipeline(conn, tenant_id, %{"name" => "Off", "steps" => [step]}, 201)

      assert [%{"enabled" => false, "id" => "rewrite-1"}] =
               json["data"]["attributes"]["steps"]

      bad = Map.put(step, "enabled", "no")
      json = post_pipeline(conn, tenant_id, %{"name" => "Bad Off", "steps" => [bad]}, 400)
      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(details, &(&1 =~ "step 1: enabled must be true or false")),
             inspect(json["errors"])
    end

    test "an unknown plugin answers 400 naming the step and the plugin", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      steps = [%{"plugin" => "nope", "settings" => %{}}]

      json = post_pipeline(conn, tenant_id, %{"name" => "Unknown", "steps" => steps}, 400)
      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(details, &(&1 =~ "step 1" and &1 =~ "nope")), inspect(json["errors"])
    end

    for removed <- ~w(request_transformations response_transformations metadata) do
      test "#{removed} is no longer an attribute", %{conn: conn, tenant_id: tenant_id} do
        attrs = %{"name" => "Old shape", unquote(removed) => []}
        json = post_pipeline(conn, tenant_id, attrs, 400)

        assert Enum.any?(
                 json["errors"],
                 &(&1["source"]["pointer"] == "/data/attributes/#{unquote(removed)}")
               ),
               inspect(json["errors"])
      end
    end
  end

  defp post_pipeline(conn, tenant_id, attributes, status) do
    params = %{
      "data" => %{
        "type" => "pipeline",
        "attributes" =>
          Map.merge(%{"tenant_id" => tenant_id, "host_pattern" => "api.example.com"}, attributes)
      }
    }

    conn
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post("/api/tenants/#{tenant_id}/pipelines", params)
    |> json_response(status)
  end
end
