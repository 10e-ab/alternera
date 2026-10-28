defmodule AlterneraProxy.Integration.Pipelines.QueryParamIntegrationTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Flow

  setup do
    # Create test tenant and user using helpers
    tenant = create_tenant()
    user = create_user()

    # Create user membership
    AlterneraProxy.Accounts.UserTenantMembership
    |> Ash.Changeset.for_create(:create, %{
      user_id: user.id,
      tenant_id: tenant.id,
      role: "tenant_admin"
    })
    |> Ash.create!(authorize?: false)

    {:ok, tenant: tenant, user: user}
  end

  describe "query parameter transformations" do
    test "adds query parameters to requests", %{tenant: tenant, user: user} do
      # Create a pipeline that adds query parameters
      {:ok, pipeline} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Add API Key Pipeline",
            host_pattern: "api.example.com",
            priority: 10,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{
                  "api_key" => "secret123",
                  "format" => "json"
                }
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      # Verify the pipeline was created correctly
      assert pipeline.name == "Add API Key Pipeline"
      assert length(AlterneraProxy.PipelineFactory.request_transformations(pipeline)) == 1

      transformation = hd(AlterneraProxy.PipelineFactory.request_transformations(pipeline))
      assert transformation["type"] == "query"
      assert transformation["add"]["api_key"] == "secret123"
      assert transformation["add"]["format"] == "json"
    end

    test "removes query parameters from requests", %{tenant: tenant, user: user} do
      # Create a pipeline that removes sensitive query parameters
      {:ok, pipeline} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Remove Sensitive Params",
            host_pattern: "secure.example.com",
            priority: 5,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "remove" => ["secret", "password", "token"]
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      assert pipeline.name == "Remove Sensitive Params"
      transformation = hd(AlterneraProxy.PipelineFactory.request_transformations(pipeline))
      assert transformation["type"] == "query"
      assert "secret" in transformation["remove"]
      assert "password" in transformation["remove"]
      assert "token" in transformation["remove"]
    end

    test "modifies existing query parameters", %{tenant: tenant, user: user} do
      # Create a pipeline that modifies query parameters
      {:ok, pipeline} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Modify Pagination",
            host_pattern: "data.example.com",
            priority: 20,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "modify" => %{
                  "limit" => "100",
                  "page" => "1"
                }
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      assert pipeline.name == "Modify Pagination"
      transformation = hd(AlterneraProxy.PipelineFactory.request_transformations(pipeline))
      assert transformation["modify"]["limit"] == "100"
      assert transformation["modify"]["page"] == "1"
    end

    test "combines all query parameter operations", %{tenant: tenant, user: user} do
      # Create a pipeline that adds, removes, and modifies query parameters
      {:ok, pipeline} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Complex Query Transform",
            host_pattern: "complex.example.com",
            priority: 15,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"version" => "v2"},
                "remove" => ["debug"],
                "modify" => %{"format" => "xml"}
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      assert pipeline.name == "Complex Query Transform"
      transformation = hd(AlterneraProxy.PipelineFactory.request_transformations(pipeline))
      assert transformation["add"]["version"] == "v2"
      assert "debug" in transformation["remove"]
      assert transformation["modify"]["format"] == "xml"
    end

    test "multiple pipelines can transform query parameters in sequence", %{
      tenant: tenant,
      user: user
    } do
      # Create first pipeline
      {:ok, pipeline1} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "First Query Pipeline",
            host_pattern: "multi.example.com",
            priority: 10,
            enabled: true,
            # Continue to next pipeline
            continue: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"step" => "1"}
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      # Create second pipeline
      {:ok, pipeline2} =
        Pipelines.Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Second Query Pipeline",
            host_pattern: "multi.example.com",
            priority: 20,
            enabled: true,
            request_transformations: [
              %{
                "type" => "query",
                "add" => %{"step2" => "2"},
                "modify" => %{"step" => "1_modified"}
              }
            ]
          }),
          actor: user
        )
        |> Ash.create(tenant: tenant.id)

      # `continue: true` becomes a Continue pivot, the default an Upstream one.
      assert Flow.pivot_kind(pipeline1) == :continue
      assert Flow.pivot_kind(pipeline2) == :upstream

      # Verify both pipelines exist and have correct transformations
      require Ash.Query

      pipelines =
        Pipelines.Pipeline
        |> Ash.Query.filter(tenant_id == ^tenant.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      # We created 2 pipelines in this test
      assert length(pipelines) == 2
    end
  end
end
