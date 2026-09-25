defmodule ReactiveProxy.RoutingRuleFactory do
  @moduledoc """
  Factory functions for creating routing rule test data.
  """

  @doc """
  Creates a basic routing rule map for testing.
  """
  def routing_rule_attrs(attrs \\ %{}) do
    %{
      tenant_id: attrs[:tenant_id] || Ecto.UUID.generate(),
      name: attrs[:name] || "Test Rule #{System.unique_integer([:positive])}",
      description: attrs[:description] || "Test routing rule",
      host_pattern: attrs[:host_pattern] || "test.example.com",
      priority: attrs[:priority] || 100,
      enabled: Map.get(attrs, :enabled, true),
      # Without this, `continue: true` passed by a caller was silently dropped
      # and every factory rule terminated the cascade.
      continue: Map.get(attrs, :continue, false),
      conditions: attrs[:conditions] || [],
      request_transformations: attrs[:request_transformations] || [],
      response_transformations: attrs[:response_transformations] || [],
      metadata: attrs[:metadata] || %{}
    }
  end

  @doc """
  Creates a routing rule with port redirection transformation.
  """
  def port_redirect_rule_attrs(attrs \\ %{}) do
    from_host = attrs[:from_host] || "localhost:8082"
    to_host = attrs[:to_host] || "localhost:8089"

    routing_rule_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Port redirect rule",
        host_pattern: from_host,
        request_transformations: [
          %{
            "type" => "rewrite_host",
            "target_host" => to_host
          }
        ]
      })
    )
  end

  @doc """
  Creates a routing rule with wildcard pattern.
  """
  def wildcard_rule_attrs(attrs \\ %{}) do
    routing_rule_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Wildcard rule",
        host_pattern: attrs[:host_pattern] || "*.example.com",
        conditions: [
          %{
            "type" => "method",
            "value" => attrs[:method] || "GET"
          }
        ]
      })
    )
  end

  @doc """
  Creates a routing rule with header manipulation.
  """
  def header_manipulation_rule_attrs(attrs \\ %{}) do
    routing_rule_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Header manipulation rule",
        request_transformations: [
          %{
            "type" => "headers",
            "add" => Map.get(attrs, :add_headers, %{"X-Custom-Header" => "value"}),
            "remove" => Map.get(attrs, :remove_headers, ["X-Remove-Me"])
          }
        ]
      })
    )
  end

  @doc """
  Creates a routing rule with path-based conditions.
  """
  def path_based_rule_attrs(attrs \\ %{}) do
    routing_rule_attrs(
      Map.merge(attrs, %{
        name: attrs[:name] || "Path-based rule",
        conditions: [
          %{
            "type" => "path",
            "pattern" => attrs[:path_pattern] || "/api/v1/*",
            "operator" => "matches"
          }
        ]
      })
    )
  end

  @doc """
  Creates a rule execution record for testing.
  """
  def rule_execution_attrs(attrs \\ %{}) do
    %{
      routing_rule_id: attrs[:routing_rule_id] || Ecto.UUID.generate(),
      tenant_id: attrs[:tenant_id] || Ecto.UUID.generate(),
      # Without this an `exchange_id` passed by a caller was silently dropped,
      # and every execution was recorded without one.
      exchange_id: attrs[:exchange_id],
      request_id: attrs[:request_id] || "req-#{System.unique_integer([:positive])}",
      method: attrs[:method] || "GET",
      original_url: attrs[:original_url] || "http://test.example.com/path",
      transformed_url: attrs[:transformed_url] || "http://backend.example.com/path",
      conditions_matched: Map.get(attrs, :conditions_matched, true),
      transformations_applied: attrs[:transformations_applied] || %{},
      execution_time_us: attrs[:execution_time_us] || 1500,
      success: Map.get(attrs, :success, true),
      error_message: attrs[:error_message]
    }
  end

  @doc """
  Inserts a routing rule directly into the database for testing.
  """
  def insert_routing_rule(attrs \\ %{}) do
    attrs
    |> routing_rule_attrs()
    |> then(fn rule_attrs ->
      tenant_id = rule_attrs.tenant_id

      ReactiveProxy.RoutingRules.RoutingRule
      |> Ash.Changeset.for_create(:create, rule_attrs, authorize?: false, tenant: tenant_id)
      |> Ash.create!(tenant: tenant_id)
    end)
  end

  @doc """
  Inserts a rule execution directly into the database for testing.
  """
  def insert_rule_execution(attrs \\ %{}) do
    attrs
    |> rule_execution_attrs()
    |> then(fn execution_attrs ->
      tenant_id = execution_attrs.tenant_id

      ReactiveProxy.RoutingRules.RuleExecution
      |> Ash.Changeset.for_create(:create, execution_attrs, authorize?: false, tenant: tenant_id)
      |> Ash.create!(tenant: tenant_id)
    end)
  end

  @doc """
  Creates multiple routing rules for priority testing.
  """
  def create_priority_test_rules(tenant_id) do
    [
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "High priority rule",
        priority: 10,
        host_pattern: "priority.example.com"
      }),
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Medium priority rule",
        priority: 50,
        host_pattern: "priority.example.com"
      }),
      insert_routing_rule(%{
        tenant_id: tenant_id,
        name: "Low priority rule",
        priority: 100,
        host_pattern: "priority.example.com"
      })
    ]
  end
end
