defmodule AlterneraProxy.Integration.Pipelines.WildcardMatchingTest do
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines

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

      # A suffix matches every host below it, however many labels deep.
      internal_pipeline =
        insert_pipeline(%{
          tenant_id: tenant_id,
          name: "Internal Suffix",
          host_pattern: "*.internal",
          enabled: true,
          priority: 30,
          request_transformations: [
            %{
              "type" => "headers",
              "add" => %{"X-Matched-Pipeline" => "internal-suffix"}
            }
          ]
        })

      {:ok,
       tenant_id: tenant_id,
       subdomain_pipeline: subdomain_pipeline,
       internal_pipeline: internal_pipeline}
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

      # *.example.com matches every host below example.com
      assert transformed.headers["X-Matched-Pipeline"] == "subdomain-wildcard"
    end

    test "a suffix matches a host several labels below it", %{tenant_id: tenant_id} do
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

      assert transformed.headers["X-Matched-Pipeline"] == "internal-suffix"
    end

    # Globs are not a pipeline host: the write is refused.
    test "refuses a glob host pattern", %{tenant_id: tenant_id} do
      for pattern <- ["*.*.internal", "api-*"] do
        error =
          assert_raise Ash.Error.Invalid, fn ->
            insert_pipeline(%{tenant_id: tenant_id, host_pattern: pattern})
          end

        assert Exception.message(error) =~ HostPattern.match_host_message(pattern, :tier)
      end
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

    # The port is a Port condition; a port on the host is refused.
    test "matches a port with a Port condition", %{tenant_id: tenant_id} do
      error =
        assert_raise Ash.Error.Invalid, fn ->
          insert_pipeline(%{tenant_id: tenant_id, host_pattern: "*.example.com:8080"})
        end

      assert Exception.message(error) =~
               HostPattern.match_host_message("*.example.com:8080", :port)

      insert_pipeline(%{
        tenant_id: tenant_id,
        name: "Port Wildcard",
        host_pattern: "*.example.com",
        conditions: [%{"type" => "port", "operator" => "equals", "value" => 8080}],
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

      # Another port falls through to the suffix pipeline without one.
      other_port = %{
        request
        | url: "http://api.example.com:8081/test",
          headers: %{request.headers | "Host" => "api.example.com:8081"}
      }

      {:ok, transformed, _applied_pipelines} =
        Pipelines.Engine.apply_pipelines(other_port, tenant_id)

      assert transformed.headers["X-Matched-Pipeline"] == "subdomain-wildcard"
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
      prepared = Pipelines.Engine.cached_pipelines(tenant_id)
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
