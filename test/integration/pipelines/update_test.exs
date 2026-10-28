defmodule AlterneraProxy.Integration.Pipelines.UpdateTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Pipeline

  describe "pipeline update with JSONB fields" do
    setup do
      # Create a real tenant for the test
      tenant =
        AlterneraProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
        |> Ash.create!(authorize?: false)

      {:ok, tenant_id: tenant.id}
    end

    test "can update pipeline with complex JSONB fields", %{tenant_id: tenant_id} do
      # Create a pipeline with JSONB fields
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant_id,
            name: "Test Pipeline",
            description: "Test pipeline for update verification",
            host_pattern: "test.example.com",
            priority: 100,
            enabled: true,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Test" => "true"}}
            ],
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Response" => "modified"}}
            ]
          }),
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      assert pipeline.name == "Test Pipeline"
      assert pipeline.priority == 100
      assert length(pipeline.conditions) == 1
      assert length(AlterneraProxy.PipelineFactory.request_transformations(pipeline)) == 1
      assert length(AlterneraProxy.PipelineFactory.response_transformations(pipeline)) == 1

      # Now try to update the pipeline with different JSONB data
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          AlterneraProxy.PipelineFactory.with_steps(%{
            name: "Updated Test Pipeline",
            description: "Updated description",
            priority: 50,
            conditions: [
              %{"type" => "method", "value" => "POST"},
              %{"type" => "path", "pattern" => "/new/path/*", "operator" => "matches"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Updated" => "yes"}, "remove" => ["X-Old"]}
            ],
            response_transformations: []
          }),
          authorize?: false
        )
        |> Ash.update!()

      assert updated_pipeline.name == "Updated Test Pipeline"
      assert updated_pipeline.description == "Updated description"
      assert updated_pipeline.priority == 50
      assert length(updated_pipeline.conditions) == 2
      assert length(AlterneraProxy.PipelineFactory.request_transformations(updated_pipeline)) == 1
      assert AlterneraProxy.PipelineFactory.response_transformations(updated_pipeline) == []

      # Verify the first condition
      [cond1, cond2] = updated_pipeline.conditions
      assert cond1["type"] == "method"
      assert cond1["value"] == "POST"
      assert cond2["type"] == "path"
      assert cond2["pattern"] == "/new/path/*"

      # Verify the request transformation
      [transform] = AlterneraProxy.PipelineFactory.request_transformations(updated_pipeline)
      assert transform["type"] == "headers"
      assert transform["add"]["X-Updated"] == "yes"
      assert transform["remove"] == ["X-Old"]
    end

    test "can update only basic fields without affecting JSONB fields", %{tenant_id: tenant_id} do
      # Create a pipeline with JSONB fields
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Pipeline 2",
            description: "Another test pipeline",
            host_pattern: "api.example.com",
            priority: 200,
            enabled: false,
            conditions: [
              %{"type" => "port", "value" => 8080}
            ]
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      original_conditions = pipeline.conditions

      # Update only the name and priority
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            name: "Test Pipeline 2 Updated",
            priority: 150
          },
          authorize?: false
        )
        |> Ash.update!()

      assert updated_pipeline.name == "Test Pipeline 2 Updated"
      assert updated_pipeline.priority == 150
      assert updated_pipeline.conditions == original_conditions
      assert updated_pipeline.enabled == false
    end
  end
end
