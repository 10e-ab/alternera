defmodule ReactiveProxy.Integration.Pipelines.WildcardMatchingTest do
  use ReactiveProxy.DataCase, async: true
  import ReactiveProxy.PipelineFactory
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Pipelines

  describe "wildcard pattern matching" do
    setup do
      # pipelines.tenant_id is a real FK since the tenant-deletion work,
      # so a fabricated uuid no longer inserts.
      tenant_id = create_tenant().id

      # Create pipelines with different wildcard patterns
      subdomain_pipeline =
        insert_pipeline(%{
          tenant_id: tenant_id,
          name: "Subdomain Wildcard",
          host_pattern: "*.example.com",
          enabled: true,
          priority: 20,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Pipeline" => "subdomain-wildcard"}
            }
          ]
        })

      multi_level_pipeline =
        insert_pipeline(%{
          tenant_id: tenant_id,
          name: "Multi-level Wildcard",
          host_pattern: "*.*.internal",
          enabled: true,
          priority: 30,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Pipeline" => "multi-level-wildcard"}
            }
          ]
        })

      prefix_pipeline =
        insert_pipeline(%{
          tenant_id: tenant_id,
          name: "Prefix Wildcard",
          host_pattern: "api-*",
          enabled: true,
          priority: 40,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Pipeline" => "prefix-wildcard"}
            }
          ]
        })

      {:ok,
       tenant_id: tenant_id,
       subdomain_pipeline: subdomain_pipeline,
       multi_level_pipeline: multi_level_pipeline,
       prefix_pipeline: prefix_pipeline}
    end

    test "matches single level subdomain wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://api.example.com/users",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/users"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "subdomain-wildcard"
    end

    test "matches multiple subdomain levels with single wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://staging.api.example.com/test",
        headers: %{
          "Host" => "staging.api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Should match *.example.com pattern (more specific than *.*.internal)
      assert transformed.headers["X-Matched-Pipeline"] == "subdomain-wildcard"
    end

    test "matches multi-level wildcard pattern", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://service.region.internal/health",
        headers: %{
          "Host" => "service.region.internal",
          "X-Tenant-ID" => tenant_id
        },
        path: "/health"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "multi-level-wildcard"
    end

    test "matches prefix wildcard", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://api-v2/endpoints",
        headers: %{
          "Host" => "api-v2",
          "X-Tenant-ID" => tenant_id
        },
        path: "/endpoints"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "prefix-wildcard"
    end

    test "does not match when wildcard doesn't apply", %{tenant_id: tenant_id} do
      request = %{
        method: "GET",
        url: "http://different.domain.org/test",
        headers: %{
          "Host" => "different.domain.org",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # No pipelines should match
      refute transformed.headers["X-Matched-Pipeline"]
      assert transformed.url == request.url
    end

    test "applies most specific matching pipeline by priority", %{tenant_id: tenant_id} do
      # Create a more specific pipeline with higher priority
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Specific Host",
        host_pattern: "api.example.com",
        enabled: true,
        # Higher priority than wildcard
        priority: 10,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Matched-Pipeline" => "specific-host"}
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://api.example.com/test",
        headers: %{
          "Host" => "api.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Should match the specific pipeline due to higher priority
      assert transformed.headers["X-Matched-Pipeline"] == "specific-host"
    end

    test "handles port numbers in wildcard patterns", %{tenant_id: tenant_id} do
      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Port Wildcard",
        host_pattern: "*.example.com:8080",
        enabled: true,
        priority: 15,
        request_transformations: [
          %{
            "type" => "headers",
            "add" => %{"X-Matched-Pipeline" => "port-wildcard"}
          }
        ]
      })

      request = %{
        method: "GET",
        url: "http://api.example.com:8080/test",
        headers: %{
          "Host" => "api.example.com:8080",
          "X-Tenant-ID" => tenant_id
        },
        path: "/test"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "port-wildcard"
    end

    test "compiles and caches wildcard patterns", %{tenant_id: tenant_id} do
      # Clear cache
      :ets.delete(:pipelines_cache, {tenant_id, :pipelines})

      # First request should compile patterns
      request = %{
        method: "GET",
        url: "http://test.example.com/first",
        headers: %{
          "Host" => "test.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/first"
      }

      {:ok, _, _applied_pipelines} = Pipelines.Engine.apply_pipelines(request, tenant_id)

      # Check that patterns are cached
      assert [{_, prepared}] = :ets.lookup(:pipelines_cache, {tenant_id, :pipelines})
      assert is_list(prepared)
      assert prepared != []

      # Second request should use cached patterns
      request2 = %{
        method: "GET",
        url: "http://another.example.com/second",
        headers: %{
          "Host" => "another.example.com",
          "X-Tenant-ID" => tenant_id
        },
        path: "/second"
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(request2, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "subdomain-wildcard"
    end
  end
end
