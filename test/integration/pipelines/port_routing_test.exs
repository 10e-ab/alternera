defmodule AlterneraProxy.Integration.Pipelines.PortRoutingTest do
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1, create_tenant: 0]

  alias AlterneraProxy.Partition.{Manager, Naming}
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution

  describe "port routing transformation" do
    setup do
      # pipelines.tenant_id is a real FK since the tenant-deletion work,
      # so a fabricated uuid no longer inserts.
      tenant_id = create_tenant().id

      # Create partitions for pipeline_executions (required for logging)
      :ok = Manager.create_tenant_partition(:pipeline_executions, tenant_id)
      {year, week} = Naming.current_week()
      :ok = Manager.create_week_partition(:pipeline_executions, tenant_id, year, week)

      # Drop the tenant partition (CASCADE removes week sub-partitions too)
      # so test runs don't accumulate orphaned partition tables.
      on_exit(fn ->
        partition_name = Naming.tenant_partition_name(:pipeline_executions, tenant_id)
        # partition_name is derived from a UUID so there is no injection risk,
        # but we document that here for future readers.
        AlterneraProxy.Repo.query!("DROP TABLE IF EXISTS \"#{partition_name}\" CASCADE")
      end)

      # Create a pipeline that redirects from port 8082 to 8089
      pipeline =
        insert_pipeline(%{
          tenant_id: tenant_id,
          name: "Port Redirect Pipeline",
          host_pattern: "localhost",
          conditions: [%{"type" => "port", "operator" => "equals", "value" => 8082}],
          enabled: true,
          priority: 10,
          request_transformations: [
            %{
              "type" => "rewrite_host",
              "target_host" => "localhost:8089"
            }
          ]
        })

      {:ok, tenant_id: tenant_id, pipeline: pipeline}
    end

    test "transforms request from port 8082 to 8089", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://localhost:8082/orders-sapi/v1/customers",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/orders-sapi/v1/customers"
      }

      # Process the request through the pipeline engine
      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.url == "http://localhost:8089/orders-sapi/v1/customers"
      assert transformed.headers["Host"] == "localhost:8089"
      assert transformed.path == "/orders-sapi/v1/customers"
    end

    test "preserves path and query parameters during port transformation", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://localhost:8082/api/users?page=1&limit=10",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/users",
        query_string: "page=1&limit=10"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.url == "http://localhost:8089/api/users?page=1&limit=10"
      assert transformed.headers["Host"] == "localhost:8089"
      assert transformed.query_string == "page=1&limit=10"
    end

    test "does not transform requests to different hosts", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://example.com:8082/api/test",
        headers: %{
          "Host" => "example.com:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Should remain unchanged
      assert transformed.url == request.url
      assert transformed.headers["Host"] == "example.com:8082"
    end

    test "applies multiple port redirects in priority order", %{tenant_id: tenant_id} do
      # Create additional pipelines with different priorities
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Lower Priority Pipeline",
        host_pattern: "localhost",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8082}],
        enabled: true,
        priority: 50,
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => "localhost:9999"
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://localhost:8082/api/test",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Should apply the higher priority pipeline (priority 10)
      assert transformed.url == "http://localhost:8089/api/test"
    end

    test "respects enabled flag", %{tenant_id: tenant_id, pipeline: pipeline} do
      # Disable the pipeline
      {:ok, _} = Pipeline.update_pipeline(pipeline, %{enabled: false}, actor: %{system: true})

      request = %{
        method: "GET",
        url: "http://localhost:8082/api/test",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Should remain unchanged since pipeline is disabled
      assert transformed.url == request.url
    end

    test "logs execution details", %{tenant_id: tenant_id} do
      request = %{
        method: "POST",
        url: "http://localhost:8082/api/orders",
        headers: %{
          "Host" => "localhost:8082",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/orders",
        request_id: "test-req-123"
      }

      {:ok, _transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Pipeline executions are saved asynchronously after exchange creation
      exchange_id = Ecto.UUID.generate()

      {:ok, _pid} =
        Pipelines.Engine.save_pipeline_executions(applied_pipelines, exchange_id, tenant_id)

      # Verify execution was logged (async, so use assert_eventually)
      assert_eventually(fn ->
        {:ok, executions} =
          PipelineExecution
          |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id},
            actor: %{system: true},
            tenant: tenant_id
          )
          |> Ash.read()

        # assert_eventually only retries on a raised assertion — a bare
        # boolean returns on the first poll and passes vacuously.
        assert [execution] = executions
        assert execution.original_url == "http://localhost:8082/api/orders"
        assert execution.transformed_url == "http://localhost:8089/api/orders"
        assert execution.method == "POST"
        assert execution.success == true
        # Integer µs from a monotonic-clock delta: a warm single-pipeline apply can
        # legitimately truncate to 0, so assert the shape, not the magnitude.
        assert is_integer(execution.execution_time_us)
        assert execution.execution_time_us >= 0
      end)
    end

    test "handles HTTPS URLs correctly", %{tenant_id: tenant_id} do
      # Create HTTPS pipeline
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "HTTPS Port Redirect",
        host_pattern: "secure.example.com",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8443}],
        enabled: true,
        priority: 5,
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => "backend.internal:9443"
          }
        ]
      })

      request = %{
        method: "GET",
        url: "https://secure.example.com:8443/api/secure",
        headers: %{
          "Host" => "secure.example.com:8443",
          "X-Tenant-ID" => tenant_id
        },
        path: "/api/secure",
        scheme: "https"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.url == "https://backend.internal:9443/api/secure"
      assert transformed.headers["Host"] == "backend.internal:9443"
      assert transformed.scheme == "https"
    end

    test "preserves inbound https when rewriting to a TLS listener on a non-443 port",
         %{tenant_id: tenant_id} do
      # Regression (customer setup erp.local:443 -> localhost:81xx): a local gateway HTTPS
      # listener on a non-"x443" port (e.g. 8112). rewrite_host used to force
      # internal-host targets on such ports to plaintext http, which made the
      # proxy speak plaintext to a TLS upstream (connection closed -> 502). The
      # inbound https scheme must be preserved so the proxy connects via TLS.
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Gateway HTTPS non-443 redirect",
        host_pattern: "erp.local",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 443}],
        enabled: true,
        priority: 5,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "localhost:8112"}
        ]
      })

      request = %{
        method: "GET",
        url: "https://erp.local:443/translate-sapi/v1/health",
        headers: %{"Host" => "erp.local:443", "X-Tenant-ID" => tenant_id},
        path: "/translate-sapi/v1/health",
        scheme: "https"
      }

      {:ok, transformed, _applied} = Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.host == "localhost:8112"
      assert transformed.port == 8112

      assert transformed.scheme == "https",
             "inbound https must be preserved across an internal non-443 rewrite " <>
               "(regression: was downgraded to http)"

      assert transformed.url == "https://localhost:8112/translate-sapi/v1/health"
      assert transformed.headers["Host"] == "localhost:8112"
    end
  end

  describe "pipeline execution persistence through TrafficRepo" do
    # config/test.exs redirects the engine's `:traffic_repo` to the main Repo
    # so the other tests can read executions back through Ash. That leaves the
    # production `TrafficRepo.insert_all/2` path untested; this test pins the
    # real repo for one write and reads it back on TrafficRepo's own sandbox.
    #
    # Deliberately NO partition DDL here: partitions created inside Repo's
    # sandbox transaction are invisible to TrafficRepo's connection (and the
    # CREATE TABLE … PARTITION OF lock would block the insert until the test
    # ends), so the row lands in `pipeline_exec_default` — which is fine, the
    # point is that the write reaches TrafficRepo at all.
    @tag :use_traffic_repo
    test "writes executions via the real TrafficRepo when not redirected" do
      tenant_id = create_tenant().id

      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "TrafficRepo Write Pipeline",
        host_pattern: "localhost",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8082}],
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "localhost:8089"}
        ]
      })

      previous = Application.fetch_env(:alternera_proxy, :traffic_repo)
      Application.put_env(:alternera_proxy, :traffic_repo, AlterneraProxy.TrafficRepo)

      on_exit(fn ->
        case previous do
          {:ok, repo} -> Application.put_env(:alternera_proxy, :traffic_repo, repo)
          :error -> Application.delete_env(:alternera_proxy, :traffic_repo)
        end
      end)

      request = %{
        method: "GET",
        url: "http://localhost:8082/api/orders",
        headers: %{"Host" => "localhost:8082", "X-Tenant-ID" => tenant_id},
        path: "/api/orders",
        request_id: "traffic-repo-req"
      }

      {:ok, _transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      {:ok, _pid} =
        Pipelines.Engine.save_pipeline_executions(
          applied_pipelines,
          Ecto.UUID.generate(),
          tenant_id
        )

      assert_eventually(fn ->
        %{rows: [[count]]} =
          AlterneraProxy.TrafficRepo.query!(
            "SELECT count(*) FROM pipeline_executions WHERE tenant_id = $1",
            [Ecto.UUID.dump!(tenant_id)]
          )

        assert count == 1
      end)
    end
  end
end
