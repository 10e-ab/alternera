defmodule AlterneraProxy.Pipelines.ContinueCascadeTest do
  @moduledoc """
  Tests for the 'continue' parameter that allows pipelines to cascade
  and apply multiple transformations in sequence.
  """
  # Now uses test instance isolation - can run async
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts
  alias AlterneraProxy.HttpUtils
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    # Test instance is started by DataCase for async tests
    # Create a tenant with a unique name
    {:ok, tenant} =
      Accounts.Tenant
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Test Tenant #{System.unique_integer([:positive])}"
        },
        authorize?: false
      )
      |> Ash.create()

    {:ok, tenant: tenant}
  end

  describe "continue parameter behavior" do
    test "single terminal pipeline (continue: false) stops processing", %{tenant: tenant} do
      # Create pipelines
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Terminal Pipeline",
            host_pattern: "*.test.com",
            priority: 10,
            enabled: true,
            # Terminal - should stop
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline-1" => "applied"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Should Not Apply",
            host_pattern: "*.test.com",
            priority: 20,
            enabled: true,
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Pipeline-2" => "applied"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "api.test.com",
        method: "GET",
        path: "/test",
        url: "https://api.test.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Only first pipeline should apply
      assert length(applied_pipelines) == 1
      assert hd(applied_pipelines).name == "Terminal Pipeline"

      # Check transformations
      assert transformed.headers["X-Pipeline-1"] == "applied"
      refute Map.has_key?(transformed.headers, "X-Pipeline-2")
    end

    test "continue pipelines cascade transformations", %{tenant: tenant} do
      # Create cascading pipelines
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Global Headers",
            host_pattern: "*",
            priority: 10,
            enabled: true,
            # Continue to next pipeline
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Global" => "true", "X-Security" => "enabled"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "API Version",
            host_pattern: "*.test.com",
            priority: 20,
            enabled: true,
            # Continue to next pipeline
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-API-Version" => "v2"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline3} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Specific Backend",
            host_pattern: "api.test.com",
            priority: 30,
            enabled: true,
            # Terminal pipeline
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "backend.internal"}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "api.test.com",
        method: "GET",
        path: "/users",
        url: "https://api.test.com/users",
        headers: %{"Content-Type" => "application/json"},
        query_string: ""
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # All three pipelines should apply
      assert length(applied_pipelines) == 3

      assert Enum.map(applied_pipelines, & &1.name) == [
               "Global Headers",
               "API Version",
               "Specific Backend"
             ]

      # Check cascaded transformations
      assert transformed.headers["X-Global"] == "true"
      assert transformed.headers["X-Security"] == "enabled"
      assert transformed.headers["X-API-Version"] == "v2"
      assert transformed.headers["Content-Type"] == "application/json"
      assert transformed.host == "backend.internal"
      # The inbound https scheme is preserved across an internal-host rewrite —
      # rewrite_host no longer downgrades to http for non-443 internal targets
      # (which previously broke TLS listeners on ports like 8112).
      assert transformed.url == "https://backend.internal/users"
    end

    test "all continue pipelines apply when no terminal pipeline exists", %{tenant: tenant} do
      # Create only continue pipelines
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "First Continue",
            host_pattern: "*.example.com",
            priority: 10,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First" => "1"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Second Continue",
            host_pattern: "*.example.com",
            priority: 20,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second" => "2"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "www.example.com",
        method: "GET",
        path: "/",
        url: "https://www.example.com/",
        headers: %{},
        query_string: ""
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Both continue pipelines should apply
      assert length(applied_pipelines) == 2
      assert transformed.headers["X-First"] == "1"
      assert transformed.headers["X-Second"] == "2"
    end

    test "priority order is respected with continue parameter", %{tenant: tenant} do
      # Create pipelines with different priorities
      {:ok, _pipeline_low} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Low Priority",
            host_pattern: "*",
            priority: 100,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "low"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline_high} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "High Priority",
            host_pattern: "*",
            priority: 1,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "high", "X-High" => "true"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline_medium} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Medium Priority",
            host_pattern: "*",
            priority: 50,
            enabled: true,
            # Terminal
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Priority" => "medium", "X-Medium" => "true"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "test.com",
        method: "GET",
        path: "/",
        url: "https://test.com/",
        headers: %{},
        query_string: ""
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Should apply in priority order: high (1), medium (50), stop at medium (terminal)
      assert length(applied_pipelines) == 2
      assert Enum.map(applied_pipelines, & &1.name) == ["High Priority", "Medium Priority"]

      # Later transformations override earlier ones for same header
      # Overridden by medium priority
      assert transformed.headers["X-Priority"] == "medium"
      assert transformed.headers["X-High"] == "true"
      assert transformed.headers["X-Medium"] == "true"
      refute Map.has_key?(transformed.headers, "X-Low")
    end

    test "continue parameter with path transformations", %{tenant: tenant} do
      # Create pipelines that modify the path sequentially
      {:ok, _pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Add API Prefix",
            host_pattern: "*.test.com",
            priority: 10,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "path", "action" => "prefix", "value" => "/api/v2"}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Rewrite to Backend",
            host_pattern: "*.test.com",
            priority: 20,
            enabled: true,
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "backend.local"}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "api.test.com",
        method: "GET",
        path: "/users",
        url: "https://api.test.com/users",
        headers: %{},
        query_string: "page=1"
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Both pipelines should apply
      assert length(applied_pipelines) == 2

      # Check transformations applied in sequence
      assert transformed.path == "/api/v2/users"
      assert transformed.host == "backend.local"
      # URL is rebuilt with transformed components, including query string;
      # the inbound https scheme is preserved across the internal-host rewrite.
      assert transformed.url == "https://backend.local/api/v2/users?page=1"
      # Query string preserved
      assert transformed.query_string == "page=1"
    end

    test "execution data tracks cascaded pipelines", %{tenant: tenant} do
      # Create cascading pipelines
      {:ok, pipeline1} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "First Pipeline",
            host_pattern: "*.test.com",
            priority: 10,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-First" => "1"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, pipeline2} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Second Pipeline",
            host_pattern: "*.test.com",
            priority: 20,
            enabled: true,
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Second" => "2"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Make request
      request = %{
        host: "api.test.com",
        method: "POST",
        path: "/data",
        url: "https://api.test.com/data",
        headers: %{},
        query_string: "",
        request_id: "test-#{System.unique_integer([:positive])}"
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant.id)

      # Check execution data
      assert length(applied_pipelines) == 2

      first_execution = hd(applied_pipelines).execution_data
      assert first_execution.pipeline_id == pipeline1.id
      assert first_execution.summary.cascaded == true
      assert first_execution.summary.pipeline_order == 0

      second_execution = List.last(applied_pipelines).execution_data
      assert second_execution.pipeline_id == pipeline2.id
      assert second_execution.summary.cascaded == true
      assert second_execution.summary.pipeline_order == 1

      # The row the recorder writes and later phases' failure logs read: its
      # shape, and the fields every row of one request shares.
      for {execution, header} <- [{first_execution, "X-First"}, {second_execution, "X-Second"}] do
        assert execution |> Map.keys() |> Enum.sort() == [
                 :conditions_matched,
                 :error_message,
                 :exchange_id,
                 :execution_time_us,
                 :method,
                 :original_url,
                 :pipeline_id,
                 :pipeline_revision,
                 :request_id,
                 :success,
                 :summary,
                 :tenant_id,
                 :trace_id,
                 :transformed_url
               ]

        assert execution.summary |> Map.keys() |> Enum.sort() == [
                 :answered_by,
                 :cascaded,
                 :compiled_pipelines_version,
                 :engine_time_us,
                 :error,
                 :evaluation_mode,
                 :evaluation_time_us,
                 :format,
                 :handled_by,
                 :match_ns,
                 :pipeline_order,
                 :steps
               ]

        # The row's own: how long the cascade took to find this pipeline.
        assert is_integer(execution.summary.match_ns) and execution.summary.match_ns >= 0
        assert execution.summary.format == 2
        assert execution.summary.answered_by == nil
        # The interpreted cache's entry is the record: its revision.
        assert execution.pipeline_revision == 1
        assert execution.summary.error == nil

        assert execution.tenant_id == tenant.id
        assert execution.request_id == request.request_id
        assert execution.exchange_id == nil
        assert execution.method == "POST"
        assert execution.original_url == HttpUtils.build_url(request)
        assert execution.transformed_url == HttpUtils.build_url(transformed)
        assert execution.conditions_matched == true
        assert execution.success == true
        assert execution.error_message == nil
        assert execution.execution_time_us == transformed.pipeline_evaluation_time_us
        assert execution.summary.engine_time_us == execution.execution_time_us
        assert is_integer(execution.summary.evaluation_time_us)
        assert execution.summary.evaluation_mode == :interpreted
        assert execution.summary.compiled_pipelines_version == nil

        # Format 2: one entry per node the request phase visited, by path.
        assert [
                 %{
                   id: "rewrite-1",
                   path: "before/0",
                   section: :flow,
                   phase: :request,
                   plugin: "rewrite",
                   outcome: :applied,
                   written: [
                     %{at: %{"in" => "request_headers", "name" => ^header}, op: "set", old: nil}
                   ]
                 }
               ] = execution.summary.steps
      end
    end

    test "a single applied pipeline's row is not cascaded", %{tenant: tenant} do
      {:ok, _pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Only Pipeline",
            host_pattern: "*.test.com",
            priority: 10,
            enabled: true,
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [%{"type" => "headers", "add" => %{"X-Only" => "1"}}]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      request = %{host: "api.test.com", method: "GET", path: "/", headers: %{}, query_string: ""}

      {:ok, _transformed, [applied]} = Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert applied.execution_data.summary.cascaded == false
      assert applied.execution_data.summary.pipeline_order == 0
    end
  end

  describe "real-world cascade scenarios" do
    test "global security headers + specific backend routing", %{tenant: tenant} do
      # Simulate a common pattern: global security headers for all requests
      # plus specific backend routing for certain hosts

      {:ok, _global_security} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Global Security Headers",
            host_pattern: "*",
            priority: 1,
            enabled: true,
            # Apply to all and continue
            continue: true,
            tenant_id: tenant.id,
            request_transformations: [
              %{
                "type" => "headers",
                "add" => %{
                  "X-Frame-Options" => "DENY",
                  "X-Content-Type-Options" => "nosniff",
                  "X-XSS-Protection" => "1; mode=block"
                }
              }
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _api_routing} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "API Backend Routing",
            host_pattern: "api.myapp.com",
            priority: 100,
            enabled: true,
            # Terminal pipeline
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "rewrite_host", "target_host" => "api-backend.internal:8080"},
              %{"type" => "headers", "add" => %{"X-Backend" => "api"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Test API request
      api_request = %{
        host: "api.myapp.com",
        method: "GET",
        path: "/v1/users",
        url: "https://api.myapp.com/v1/users",
        headers: %{"Authorization" => "Bearer token"},
        query_string: ""
      }

      {:ok, transformed, applied_pipelines} =
        Pipelines.Engine.apply_pipelines(api_request, tenant.id)

      assert length(applied_pipelines) == 2

      # Security headers from global pipeline
      assert transformed.headers["X-Frame-Options"] == "DENY"
      assert transformed.headers["X-Content-Type-Options"] == "nosniff"
      assert transformed.headers["X-XSS-Protection"] == "1; mode=block"

      # Backend routing from specific pipeline
      # Note: Port in host is handled differently - host part is separated
      assert transformed.host == "api-backend.internal" ||
               transformed.host == "api-backend.internal:8080"

      assert transformed.headers["X-Backend"] == "api"

      # Original headers preserved
      assert transformed.headers["Authorization"] == "Bearer token"
    end

    test "catch-all pipeline with continue: false acts as default", %{tenant: tenant} do
      # Create specific pipeline and catch-all
      {:ok, _specific} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Specific API",
            host_pattern: "api.example.com",
            priority: 10,
            enabled: true,
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Route" => "specific-api"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      {:ok, _catchall} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Catch All Default",
            host_pattern: "*",
            # Lowest priority (max allowed)
            priority: 1000,
            enabled: true,
            continue: false,
            tenant_id: tenant.id,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Route" => "default"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      # Test specific match
      specific_request = %{
        host: "api.example.com",
        method: "GET",
        path: "/test",
        url: "https://api.example.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, transformed1, applied1} =
        Pipelines.Engine.apply_pipelines(specific_request, tenant.id)

      assert length(applied1) == 1
      assert hd(applied1).name == "Specific API"
      assert transformed1.headers["X-Route"] == "specific-api"

      # Test catch-all match
      catchall_request = %{
        host: "random.site.com",
        method: "GET",
        path: "/test",
        url: "https://random.site.com/test",
        headers: %{},
        query_string: ""
      }

      {:ok, transformed2, applied2} =
        Pipelines.Engine.apply_pipelines(catchall_request, tenant.id)

      assert length(applied2) == 1
      assert hd(applied2).name == "Catch All Default"
      assert transformed2.headers["X-Route"] == "default"
    end
  end

  describe "an On receive answer" do
    # The request phase's own stop carries no On error handler; the
    # execution row read `stop.handled_by` and crashed, and the engine
    # error sent the request to the upstream instead of answering it.
    test "is the cascade's result and is recorded as answered by the step", %{tenant: tenant} do
      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Answering Pipeline",
            host_pattern: "*.test.com",
            tenant_id: tenant.id,
            on_receive: [
              %{
                "plugin" => "respond",
                "id" => "health",
                "settings" => %{"status" => 200, "body" => "UP"}
              }
            ]
          }
          |> PipelineFactory.to_flow(),
          authorize?: false
        )
        |> Ash.create(tenant: tenant.id)

      request = %{
        host: "api.test.com",
        method: "GET",
        path: "/health",
        url: "https://api.test.com/health",
        headers: %{},
        query_string: "",
        request_id: "test-#{System.unique_integer([:positive])}"
      }

      {:ok, transformed, [applied]} = Pipelines.Engine.apply_pipelines(request, tenant.id)

      assert %{status: :respond, answer: %{status: 200, body: "UP"}} =
               transformed.pipeline_result

      assert applied.execution_data.summary.answered_by == %{
               pipeline_id: pipeline.id,
               step_id: "health"
             }
    end
  end
end
