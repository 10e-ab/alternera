defmodule AlterneraProxy.Contract.PipelinesApi.CreatePipelineTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import AlterneraProxy.PipelineFactory

  describe "POST /api/tenants/:tenant_id/pipelines" do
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
            "before" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [%{"type" => "headers", "add" => %{"X-Custom" => "value"}}]
                }
              }
            ],
            "implementation" => [%{"plugin" => "upstream"}]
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
               json["data"]["attributes"]["before"]

      assert [%{"id" => "upstream-1", "plugin" => "upstream"}] =
               json["data"]["attributes"]["implementation"]

      refute Map.has_key?(json["data"]["attributes"], "flow")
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
      other_tenant = AlterneraProxy.TestHelpers.create_tenant().id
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
      # Before and After default to empty; a host that matches no reverse
      # site is the forward proxy's, so the Implementation defaults to Upstream.
      assert json["data"]["attributes"]["before"] == []

      assert [%{"plugin" => "upstream"}] = json["data"]["attributes"]["implementation"]

      assert json["data"]["attributes"]["after"] == []
      assert json["data"]["attributes"]["on_error"] == []
      assert json["data"]["attributes"]["deadline_ms"] == 10_000
      refute Map.has_key?(json["data"]["attributes"], "steps")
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
            "before" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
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
              }
            ],
            "implementation" => [%{"plugin" => "continue"}],
            "after" => [
              %{
                "plugin" => "rewrite",
                "settings" => %{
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

      # The transformations come back inside the two Rewrite steps, in
      # Before and After either side of the pivot, as sent
      attributes = json["data"]["attributes"]

      assert [%{"plugin" => "rewrite", "settings" => %{"rewrites" => request} = settings}] =
               attributes["before"]

      assert [%{"plugin" => "continue"}] = attributes["implementation"]
      assert [%{"plugin" => "rewrite", "id" => "rewrite-2"}] = attributes["after"]

      refute Map.has_key?(settings, "direction")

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
        %{"plugin" => "rewrite", "settings" => %{}},
        %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
      ]

      json =
        post_pipeline(conn, tenant_id, %{"name" => "Bad Step", "implementation" => steps}, 400)

      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      # A step without an id is named by its path.
      assert Enum.any?(
               details,
               &(&1 =~ "implementation step implementation/1" and &1 =~ "timeout_ms=50")
             ),
             inspect(json["errors"])
    end

    test "a step's settings carrying a direction answer 400: the side is its phase", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      step = %{
        "plugin" => "rewrite",
        "id" => "old-shape",
        "settings" => %{"direction" => "request", "rewrites" => []}
      }

      json =
        post_pipeline(conn, tenant_id, %{"name" => "Direction", "implementation" => [step]}, 400)

      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(
               details,
               &(&1 =~ "implementation step old-shape" and &1 =~ "settings take no direction")
             ),
             inspect(json["errors"])
    end

    test "a step's error policy and the deadline are stored and returned", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      step = %{
        "plugin" => "rewrite",
        "on_error" => "continue",
        "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
      }

      json =
        post_pipeline(
          conn,
          tenant_id,
          %{
            "name" => "Policy",
            "implementation" => [%{"plugin" => "upstream"}],
            "after" => [step],
            "deadline_ms" => 2_500
          },
          201
        )

      assert [%{"plugin" => "upstream"}] = json["data"]["attributes"]["implementation"]

      assert [%{"id" => "rewrite-1", "on_error" => "continue"}] =
               json["data"]["attributes"]["after"]

      assert json["data"]["attributes"]["deadline_ms"] == 2_500
      assert json["data"]["attributes"]["body_max_bytes"] == nil
      assert json["data"]["attributes"]["over_limit"] == "refuse"

      json =
        post_pipeline(
          conn,
          tenant_id,
          %{"name" => "Large", "body_max_bytes" => 8_388_608, "over_limit" => "bypass"},
          201
        )

      assert json["data"]["attributes"]["body_max_bytes"] == 8_388_608
      assert json["data"]["attributes"]["over_limit"] == "bypass"

      bad = Map.put(step, "on_error", "retry")

      json =
        post_pipeline(conn, tenant_id, %{"name" => "Bad Policy", "implementation" => [bad]}, 400)

      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(details, &(&1 =~ ~s(on_error must be "continue" or "fail"))),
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
          "rewrites" => [%{"type" => "headers", "add" => %{"X-Off" => "1"}}]
        }
      }

      json = post_pipeline(conn, tenant_id, %{"name" => "Off", "implementation" => [step]}, 201)

      assert [%{"enabled" => false, "id" => "rewrite-1"}] =
               json["data"]["attributes"]["implementation"]

      bad = Map.put(step, "enabled", "no")

      json =
        post_pipeline(conn, tenant_id, %{"name" => "Bad Off", "implementation" => [bad]}, 400)

      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(
               details,
               &(&1 =~ "implementation step implementation/0: enabled must be true or false")
             ),
             inspect(json["errors"])
    end

    test "an unknown plugin answers 400 naming the step and the plugin", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      steps = [%{"plugin" => "nope", "settings" => %{}}]

      json =
        post_pipeline(conn, tenant_id, %{"name" => "Unknown", "implementation" => steps}, 400)

      details = Enum.map(json["errors"], &(&1["detail"] || ""))

      assert Enum.any?(details, &(&1 =~ "implementation step implementation/0" and &1 =~ "nope")),
             inspect(json["errors"])
    end

    for removed <-
          ~w(request_transformations response_transformations metadata steps on_receive on_send continue flow) do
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
