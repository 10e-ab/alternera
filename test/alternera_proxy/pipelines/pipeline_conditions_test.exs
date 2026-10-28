defmodule AlterneraProxy.Pipelines.PipelineConditionsTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Pipeline

  describe "pipeline conditions updates" do
    setup do
      # A REAL tenant: pipelines.tenant_id is a foreign key (ON DELETE
      # RESTRICT), so a fabricated id is rejected by the database.
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      {:ok, tenant_id: tenant.id}
    end

    test "can add conditions to an existing pipeline", %{tenant_id: tenant_id} do
      # Create a pipeline with initial conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Pipeline",
            host_pattern: "*.test.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      assert length(pipeline.conditions) == 1

      # Add more conditions
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions:
              pipeline.conditions ++
                [
                  %{"type" => "method", "value" => "POST"},
                  %{"type" => "headers", "name" => "Authorization", "pattern" => "Bearer *"}
                ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 3
      assert Enum.at(updated_pipeline.conditions, 0)["type"] == "path"
      assert Enum.at(updated_pipeline.conditions, 1)["type"] == "method"
      assert Enum.at(updated_pipeline.conditions, 2)["type"] == "headers"
    end

    test "can modify existing conditions", %{tenant_id: tenant_id} do
      # Create a pipeline with conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Pipeline 2",
            host_pattern: "api.example.com",
            priority: 100,
            conditions: [
              %{"type" => "path", "pattern" => "/v1/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      # Modify the conditions
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              # Changed path
              %{"type" => "path", "pattern" => "/v2/*", "operator" => "matches"},
              # Changed method
              %{"type" => "method", "value" => "POST"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 2
      assert Enum.at(updated_pipeline.conditions, 0)["pattern"] == "/v2/*"
      assert Enum.at(updated_pipeline.conditions, 1)["value"] == "POST"
    end

    test "can remove conditions from a pipeline", %{tenant_id: tenant_id} do
      # Create a pipeline with multiple conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Pipeline 3",
            host_pattern: "*.domain.com",
            priority: 75,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*"},
              %{"type" => "method", "value" => "GET"},
              %{"type" => "port", "value" => 8080}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      assert length(pipeline.conditions) == 3

      # Remove one condition
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{"type" => "path", "pattern" => "/api/*"},
              %{"type" => "method", "value" => "GET"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 2
      assert Enum.all?(updated_pipeline.conditions, fn c -> c["type"] != "port" end)
    end

    test "can clear all conditions", %{tenant_id: tenant_id} do
      # Create a pipeline with conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Pipeline 4",
            host_pattern: "localhost",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/admin/*"},
              %{"type" => "method", "value" => "DELETE"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      assert length(pipeline.conditions) == 2

      # Clear all conditions
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: []
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert updated_pipeline.conditions == []
    end

    test "can update conditions with complex nested structures", %{tenant_id: tenant_id} do
      # Create a pipeline with complex conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Complex Pipeline",
            host_pattern: "*.complex.com",
            priority: 25,
            conditions: [
              %{
                "type" => "headers",
                "name" => "X-Custom-Header",
                "pattern" => "value-*",
                "options" => %{
                  "case_sensitive" => false,
                  "regex" => true
                }
              },
              %{
                "type" => "query",
                "params" => %{
                  "api_key" => "required",
                  "version" => "v2"
                }
              }
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      # Update with different complex structures
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{
                "type" => "headers",
                "name" => "Authorization",
                "pattern" => "Bearer *",
                "options" => %{
                  "case_sensitive" => true,
                  "regex" => false
                }
              },
              %{
                "type" => "body",
                "content_type" => "application/json",
                "schema" => %{
                  "required" => ["user_id", "action"],
                  "properties" => %{
                    "user_id" => "string",
                    "action" => "string"
                  }
                }
              }
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 2
      first_condition = Enum.at(updated_pipeline.conditions, 0)
      assert first_condition["name"] == "Authorization"
      assert first_condition["options"]["case_sensitive"] == true

      second_condition = Enum.at(updated_pipeline.conditions, 1)
      assert second_condition["type"] == "body"
      assert second_condition["content_type"] == "application/json"
    end

    test "updates to conditions don't affect transformations", %{tenant_id: tenant_id} do
      # Create a pipeline with conditions and transformations
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant_id,
            name: "Pipeline with both",
            host_pattern: "test.local",
            priority: 60,
            conditions: [
              %{"type" => "path", "pattern" => "/original/*"}
            ],
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Original" => "yes"}}
            ],
            response_transformations: [
              %{"type" => "headers", "remove" => ["Server"]}
            ]
          }),
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      original_request_transforms =
        AlterneraProxy.PipelineFactory.request_transformations(pipeline)

      original_response_transforms =
        AlterneraProxy.PipelineFactory.response_transformations(pipeline)

      # Update only conditions
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{"type" => "path", "pattern" => "/updated/*"},
              %{"type" => "method", "value" => "PUT"}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      # Conditions should be updated
      assert length(updated_pipeline.conditions) == 2
      assert Enum.at(updated_pipeline.conditions, 0)["pattern"] == "/updated/*"

      # Transformations should remain unchanged
      assert AlterneraProxy.PipelineFactory.request_transformations(updated_pipeline) ==
               original_request_transforms

      assert AlterneraProxy.PipelineFactory.response_transformations(updated_pipeline) ==
               original_response_transforms
    end

    test "can update conditions and transformations together", %{tenant_id: tenant_id} do
      # Create a simple pipeline
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant_id,
            name: "Combined update",
            host_pattern: "combined.test",
            priority: 40,
            conditions: [],
            request_transformations: [],
            response_transformations: []
          }),
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      # Update everything at once
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          AlterneraProxy.PipelineFactory.with_steps(%{
            conditions: [
              %{"type" => "protocol", "value" => "https"},
              %{"type" => "port", "value" => 443}
            ],
            request_transformations: [
              %{"type" => "rewrite", "new_path" => "/api/v2$1"}
            ],
            response_transformations: [
              %{"type" => "headers", "add" => %{"X-Processed" => "true"}}
            ]
          }),
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 2
      assert length(AlterneraProxy.PipelineFactory.request_transformations(updated_pipeline)) == 1

      assert length(AlterneraProxy.PipelineFactory.response_transformations(updated_pipeline)) ==
               1

      assert Enum.at(updated_pipeline.conditions, 0)["type"] == "protocol"

      assert Enum.at(AlterneraProxy.PipelineFactory.request_transformations(updated_pipeline), 0)[
               "type"
             ] == "rewrite"

      assert Enum.at(AlterneraProxy.PipelineFactory.response_transformations(updated_pipeline), 0)[
               "add"
             ]["X-Processed"] == "true"
    end

    test "handles malformed conditions gracefully", %{tenant_id: tenant_id} do
      # Create a pipeline
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Malformed test",
            host_pattern: "malformed.test",
            priority: 30,
            conditions: []
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      # Update with various data structures that should still work
      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              # Minimal condition
              %{"type" => "empty"},
              # Extra fields
              %{"unexpected_field" => "value", "type" => "custom"},
              # Deep nesting
              %{"type" => "nested", "data" => %{"level1" => %{"level2" => "value"}}}
            ]
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      assert length(updated_pipeline.conditions) == 3
      assert Enum.all?(updated_pipeline.conditions, fn c -> Map.has_key?(c, "type") end)
    end

    test "preserves condition order", %{tenant_id: tenant_id} do
      conditions_ordered = [
        %{"type" => "first", "order" => 1},
        %{"type" => "second", "order" => 2},
        %{"type" => "third", "order" => 3},
        %{"type" => "fourth", "order" => 4}
      ]

      # Create a pipeline with ordered conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Order test",
            host_pattern: "order.test",
            priority: 20,
            conditions: conditions_ordered
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id)

      # Verify order is preserved
      assert length(pipeline.conditions) == 4

      Enum.with_index(pipeline.conditions)
      |> Enum.each(fn {condition, index} ->
        assert condition["order"] == index + 1
      end)

      # Update with different order
      reordered_conditions = [
        %{"type" => "fourth", "order" => 4},
        %{"type" => "first", "order" => 1},
        %{"type" => "third", "order" => 3},
        %{"type" => "second", "order" => 2}
      ]

      updated_pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: reordered_conditions
          },
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.update!(tenant: tenant_id)

      # Verify new order is preserved
      assert Enum.at(updated_pipeline.conditions, 0)["type"] == "fourth"
      assert Enum.at(updated_pipeline.conditions, 1)["type"] == "first"
      assert Enum.at(updated_pipeline.conditions, 2)["type"] == "third"
      assert Enum.at(updated_pipeline.conditions, 3)["type"] == "second"
    end
  end

  describe "the primary update action validates like create" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          AlterneraProxy.PipelineFactory.with_steps(%{
            tenant_id: tenant.id,
            name: "Validated on update",
            host_pattern: "api.example.com",
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Env" => "staging"}}
            ]
          }),
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, tenant_id: tenant.id, pipeline: pipeline}
    end

    test "a condition without a type is refused", %{tenant_id: tenant_id, pipeline: pipeline} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               pipeline
               |> Ash.Changeset.for_update(
                 :update,
                 %{conditions: [%{"operator" => "equals", "value" => "GET"}]},
                 authorize?: false,
                 tenant: tenant_id
               )
               |> Ash.update(tenant: tenant_id)

      assert Enum.any?(error.errors, &(&1.field == :conditions))
    end
  end
end
