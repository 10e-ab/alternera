defmodule ReactiveProxy.Integration.RoutingRules.UpdateTest do
  use ReactiveProxy.DataCase, async: true
  @moduletag :integration

  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule update with JSONB fields" do
    setup do
      # Create a real tenant for the test
      tenant =
        ReactiveProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
        |> Ash.create!(authorize?: false)

      {:ok, tenant_id: tenant.id}
    end

    test "can update routing rule with complex JSONB fields", %{tenant_id: tenant_id} do
      # Create a routing rule with JSONB fields
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Rule",
            description: "Test rule for update verification",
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
          },
          authorize?: false
        )
        |> Ash.create!(tenant: tenant_id)

      assert rule.name == "Test Rule"
      assert rule.priority == 100
      assert length(rule.conditions) == 1
      assert length(rule.request_transformations) == 1
      assert length(rule.response_transformations) == 1

      # Now try to update the rule with different JSONB data
      updated_rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            name: "Updated Test Rule",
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
          },
          authorize?: false
        )
        |> Ash.update!()

      assert updated_rule.name == "Updated Test Rule"
      assert updated_rule.description == "Updated description"
      assert updated_rule.priority == 50
      assert length(updated_rule.conditions) == 2
      assert length(updated_rule.request_transformations) == 1
      assert updated_rule.response_transformations == []

      # Verify the first condition
      [cond1, cond2] = updated_rule.conditions
      assert cond1["type"] == "method"
      assert cond1["value"] == "POST"
      assert cond2["type"] == "path"
      assert cond2["pattern"] == "/new/path/*"

      # Verify the request transformation
      [transform] = updated_rule.request_transformations
      assert transform["type"] == "headers"
      assert transform["add"]["X-Updated"] == "yes"
      assert transform["remove"] == ["X-Old"]
    end

    test "can update only basic fields without affecting JSONB fields", %{tenant_id: tenant_id} do
      # Create a routing rule with JSONB fields
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant_id,
            name: "Test Rule 2",
            description: "Another test rule",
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

      original_conditions = rule.conditions

      # Update only the name and priority
      updated_rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            name: "Test Rule 2 Updated",
            priority: 150
          },
          authorize?: false
        )
        |> Ash.update!()

      assert updated_rule.name == "Test Rule 2 Updated"
      assert updated_rule.priority == 150
      assert updated_rule.conditions == original_conditions
      assert updated_rule.enabled == false
    end
  end
end
