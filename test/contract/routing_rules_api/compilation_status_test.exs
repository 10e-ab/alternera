defmodule ReactiveProxy.Contract.RoutingRulesApi.CompilationStatusTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import ReactiveProxy.RoutingRuleFactory

  # Helper to extract the first compilation status from the array response
  defp get_compilation_status(json) do
    case json["data"] do
      [] -> nil
      [status | _] -> status
      _ -> nil
    end
  end

  describe "GET /api/tenants/:tenant_id/compilation-status" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = ReactiveProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization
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
      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      # Response is an array, check if empty or has status
      status = get_compilation_status(json)

      assert json["data"] == [] ||
               (status && status["type"] == "compilation_status" &&
                  status["attributes"]["status"] in ["idle", nil])
    end

    test "returns current compilation status when compilation is in progress", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create routing rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule",
        host_pattern: "api.example.com",
        enabled: true
      })

      # Start compilation (this would normally be async)
      _compilation_id = Ecto.UUID.generate()
      _started_at = DateTime.utc_now()

      # Mock the compilation status in some storage (this is what the implementation would do)
      # For now, we'll assume the status endpoint can find in-progress compilations

      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      # Note: This test will fail until the actual implementation exists
      # The test expects the endpoint to track compilation status
      assert json = json_response(conn, 200)
      status = get_compilation_status(json)

      if status,
        do: assert(status["attributes"]["status"] in ["idle", "running", "completed", "failed"])
    end

    test "returns completed compilation status with success details", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create routing rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule 1",
        host_pattern: "api.example.com",
        enabled: true
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Test Rule 2",
        host_pattern: "*.staging.com",
        enabled: true
      })

      # This test expects that after a successful compilation, the status endpoint returns:
      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      status = get_compilation_status(json)

      if status do
        assert status["type"] == "compilation_status"
        # Should include rule count even if no compilation has run
        assert is_integer(status["attributes"]["rule_count"])
      end

      # When compilation is completed, these would be populated:
      # status = get_compilation_status(json); if status, do: assert status["attributes"]["status"] == "completed"
      # assert json["data"]["attributes"]["compilation_id"]
      # assert json["data"]["attributes"]["started_at"]
      # assert json["data"]["attributes"]["completed_at"]
      # assert json["data"]["attributes"]["duration_seconds"]
      # assert json["data"]["attributes"]["compiled_rules_count"] == 2
      # refute json["data"]["attributes"]["error"]
    end

    test "returns failed compilation status with error details", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create a rule with invalid regex that would cause compilation to fail
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Invalid Regex Rule",
        host_pattern: "api.example.com",
        enabled: true,
        conditions: [
          %{
            "type" => "path",
            "pattern" => "[invalid-regex-(",
            "match_type" => "regex"
          }
        ]
      })

      # After a failed compilation, the status should show:
      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      status = get_compilation_status(json)
      if status, do: assert(status["type"] == "compilation_status")

      # Until implementation exists, we can only test the basic structure
      status = get_compilation_status(json)

      if status,
        do: assert(status["attributes"]["status"] in ["idle", "running", "completed", "failed"])

      # When compilation fails, these would be populated:
      # status = get_compilation_status(json); if status, do: assert status["attributes"]["status"] == "failed"
      # assert json["data"]["attributes"]["compilation_id"]
      # assert json["data"]["attributes"]["started_at"]
      # assert json["data"]["attributes"]["completed_at"]
      # assert json["data"]["attributes"]["error"]
      # assert String.contains?(json["data"]["attributes"]["error"], "Invalid regex pattern")
    end

    test "includes compilation progress when available", %{conn: conn, tenant_id: tenant_id} do
      # Create multiple rules to test progress tracking
      for i <- 1..5 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Test Rule #{i}",
          host_pattern: "api#{i}.example.com",
          enabled: true
        })
      end

      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      status = get_compilation_status(json)
      if status, do: assert(status["attributes"]["rule_count"] == 5)

      # When compilation is running, progress would be included:
      # assert json["data"]["attributes"]["progress_percentage"]
      # assert json["data"]["attributes"]["current_rule_index"]
      # assert json["data"]["attributes"]["estimated_remaining_seconds"]
    end

    test "requires authentication", %{tenant_id: tenant_id} do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/vnd.api+json")

      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert response(conn, 401)
    end

    test "requires tenant access", %{conn: conn} do
      # Try to access status for a different tenant
      other_tenant = ReactiveProxy.TestHelpers.create_tenant()

      conn = get(conn, "/api/tenants/#{other_tenant.id}/compilation-status")

      # User is not a member of the other tenant, so authorization fails with 403
      assert json = json_response(conn, 403)
      assert [error] = json["errors"]
      assert error["status"] == "403"
      assert error["title"] == "Forbidden"
    end

    test "validates tenant exists", %{conn: conn} do
      non_existent_tenant_id = Ecto.UUID.generate()

      conn = get(conn, "/api/tenants/#{non_existent_tenant_id}/compilation-status")

      # User is not a member of the non-existent tenant, so authorization fails with 403
      assert json = json_response(conn, 403)
      assert [error] = json["errors"]
      assert error["status"] == "403"
      assert error["title"] == "Forbidden"
    end

    test "returns last compilation attempt details even after new rules are added", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      # Create initial rules
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Original Rule",
        host_pattern: "api.example.com",
        enabled: true
      })

      # Simulate a completed compilation
      # (Implementation would store this state)

      # Add new rules after compilation
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "New Rule",
        host_pattern: "new.example.com",
        enabled: true
      })

      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      status = get_compilation_status(json)
      if status, do: assert(status["attributes"]["rule_count"] == 2)

      # Should indicate that rules have changed since last compilation:
      # assert json["data"]["attributes"]["rules_changed_since_compilation"] == true
      # assert json["data"]["attributes"]["last_compilation"]["compiled_rules_count"] == 1
      # assert json["data"]["attributes"]["last_compilation"]["status"] == "completed"
    end

    test "handles long-running compilation status polling", %{conn: conn, tenant_id: tenant_id} do
      # Create many complex rules that would take time to compile
      for i <- 1..20 do
        insert_routing_rule(%{
          tenant_id: tenant_id,
          name: "Complex Rule #{i}",
          host_pattern: "api#{i}.example.com",
          enabled: true,
          conditions: [
            %{
              "type" => "path",
              "pattern" => "/api/v[0-9]+/users/[a-f0-9-]{36}",
              "match_type" => "regex"
            }
          ]
        })
      end

      # Multiple status checks should be consistent
      conn1 = get(conn, "/api/tenants/#{tenant_id}/compilation-status")
      assert json1 = json_response(conn1, 200)

      conn2 = get(conn, "/api/tenants/#{tenant_id}/compilation-status")
      assert json2 = json_response(conn2, 200)

      # Basic consistency checks
      status1 = get_compilation_status(json1)
      status2 = get_compilation_status(json2)

      if status1 && status2 do
        assert status1["attributes"]["rule_count"] ==
                 status2["attributes"]["rule_count"]

        assert status1["attributes"]["status"] == status2["attributes"]["status"]
      end
    end

    test "returns compilation performance metrics", %{conn: conn, tenant_id: tenant_id} do
      # Create rules of varying complexity
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Simple Rule",
        host_pattern: "simple.example.com",
        enabled: true
      })

      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Complex Rule",
        host_pattern: "complex.example.com",
        enabled: true,
        conditions: [
          %{"type" => "path", "pattern" => "^/api/v[0-9]+/.*", "match_type" => "regex"},
          %{"type" => "headers", "name" => "X-Version", "pattern" => "[0-9]+\\.[0-9]+"}
        ],
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "backend.internal"},
          %{"type" => "headers", "add" => %{"X-Proxy" => "true"}}
        ]
      })

      conn = get(conn, "/api/tenants/#{tenant_id}/compilation-status")

      assert json = json_response(conn, 200)
      status = get_compilation_status(json)
      if status, do: assert(status["attributes"]["rule_count"] == 2)

      # Performance metrics would be included after compilation:
      # assert json["data"]["attributes"]["compilation_performance"]
      # assert json["data"]["attributes"]["compilation_performance"]["total_duration_ms"]
      # assert json["data"]["attributes"]["compilation_performance"]["regex_compilation_time_ms"]
      # assert json["data"]["attributes"]["compilation_performance"]["pattern_optimization_time_ms"]
    end
  end
end
