defmodule ReactiveProxy.Mcp.RulesTools do
  @moduledoc """
  MCP tools for managing routing rules via the MCP protocol.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.RoutingRules.RuleExecution
  require Ash.Query
  require Logger

  actions do
    action :list_rules, :map do
      description """
      List routing rules with optional filtering.

      Supports filtering by:
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """

      argument :enabled, :boolean do
        description "Filter by enabled status"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_rules_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, rules} ->
              results = Enum.map(rules, &format_rule/1)
              {:ok, %{rules: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list rules: #{inspect(error)}")
              {:error, "Failed to list rules: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_rules: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_rule, :map do
      description """
      Get a specific routing rule by ID.

      Returns the full rule details including conditions and transformations.
      """

      argument :rule_id, :string do
        description "UUID of the rule to retrieve"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(RoutingRule, input.arguments[:rule_id], read_opts) do
            {:ok, nil} ->
              {:error, "Rule not found"}

            {:ok, rule} ->
              {:ok, format_rule_full(rule)}

            {:error, error} ->
              Logger.error("Failed to get rule: #{inspect(error)}")
              {:error, "Failed to get rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_rule, :map do
      description """
      Create a new routing rule.

      Routing rules match requests by host pattern and can apply conditions
      and transformations to modify request/response data.

      ## Host Pattern
      Use regex format starting with ^: "^.*example\\.com.*$"
      Or simple glob: "*example.com*"

      ## Conditions (array of objects)
      - path: {"type": "path", "operator": "equals", "pattern": "/api/test"}
      - method: {"type": "method", "operator": "equals", "value": "GET"}
      - header: {"type": "headers", "operator": "exists", "pattern": "X-Custom"}
      - query: {"type": "query", "operator": "equals", "pattern": "page", "value": "1"}

      Operators: equals, contains, starts_with, exists, regex, matches

      ## Transformations (array of objects)
      - Add headers: {"type": "headers", "add": {"X-New": "value", "X-Other": "val2"}}
      - Remove headers: {"type": "headers", "remove": ["X-Old", "X-Remove"]}
      - Add query params: {"type": "query", "add": {"key": "value"}}
      - Rewrite path: {"type": "path", "action": "rewrite", "value": "/new/path"}
      - Path prefix: {"type": "path", "action": "prefix", "value": "/api/v2"}
      - Rewrite host: {"type": "rewrite_host", "target_host": "new.example.com:8080"}
      """

      argument :name, :string do
        description "Name for the rule (required)"
        allow_nil? false
      end

      argument :host_pattern, :string do
        description "Regex pattern for matching hosts (required)"
        allow_nil? false
      end

      argument :description, :string do
        description "Optional description of what this rule does"
      end

      argument :priority, :integer do
        description "Priority for rule ordering, lower = higher priority (default: 100)"
        default 100
      end

      argument :enabled, :boolean do
        description "Whether this rule is active (default: true)"
        default true
      end

      argument :continue, :boolean do
        description "Continue to next rule after match (default: false)"
        default false
      end

      argument :conditions, {:array, :map} do
        description "Array of condition objects for matching requests"
        default []
      end

      argument :request_transformations, {:array, :map} do
        description "Array of transformations to apply to requests"
        default []
      end

      argument :response_transformations, {:array, :map} do
        description "Array of transformations to apply to responses"
        default []
      end

      argument :metadata, :map do
        description "Optional metadata map"
        default %{}
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for creating rules"})
          end

          # Build create attributes - pass through conditions and transformations as-is
          attrs = %{
            tenant_id: tenant_id,
            name: input.arguments[:name],
            description: input.arguments[:description],
            host_pattern: input.arguments[:host_pattern],
            priority: input.arguments[:priority],
            enabled: input.arguments[:enabled],
            continue: input.arguments[:continue],
            conditions: input.arguments[:conditions] || [],
            request_transformations: input.arguments[:request_transformations] || [],
            response_transformations: input.arguments[:response_transformations] || [],
            metadata: input.arguments[:metadata]
          }

          # Remove nil values
          attrs = Map.reject(attrs, fn {_k, v} -> is_nil(v) end)

          create_opts = [actor: actor, tenant: tenant_id]

          case Ash.create(RoutingRule, attrs, create_opts) do
            {:ok, rule} ->
              {:ok, format_rule_full(rule)}

            {:error, error} ->
              Logger.error("Failed to create rule: #{inspect(error)}")
              {:error, "Failed to create rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :update_rule, :map do
      description """
      Update an existing routing rule.

      Only provided fields will be updated.
      """

      argument :rule_id, :string do
        description "UUID of the rule to update"
        allow_nil? false
      end

      argument :name, :string do
        description "Updated name for the rule"
      end

      argument :description, :string do
        description "Updated description"
      end

      argument :host_pattern, :string do
        description "Updated host pattern"
      end

      argument :priority, :integer do
        description "Updated priority"
      end

      argument :enabled, :boolean do
        description "Updated enabled status"
      end

      argument :continue, :boolean do
        description "Updated continue flag"
      end

      argument :conditions, {:array, :map} do
        description "Updated conditions array"
      end

      argument :request_transformations, {:array, :map} do
        description "Updated request transformations"
      end

      argument :response_transformations, {:array, :map} do
        description "Updated response transformations"
      end

      argument :metadata, :map do
        description "Updated metadata"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(RoutingRule, input.arguments[:rule_id], read_opts) do
            {:ok, nil} ->
              {:error, "Rule not found"}

            {:ok, rule} ->
              # Build update attributes from provided arguments - pass through as-is
              attrs =
                input.arguments
                |> Map.drop([:rule_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              update_opts = [actor: actor, tenant: tenant_id]

              case Ash.update(rule, attrs, update_opts) do
                {:ok, updated_rule} ->
                  {:ok, format_rule_full(updated_rule)}

                {:error, error} ->
                  Logger.error("Failed to update rule: #{inspect(error)}")
                  {:error, "Failed to update rule: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get rule for update: #{inspect(error)}")
              {:error, "Failed to get rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_rule, :map do
      description """
      Delete a routing rule by ID.

      Returns confirmation of deletion. Associated rule executions will also be deleted.
      """

      argument :rule_id, :string do
        description "UUID of the rule to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(RoutingRule, input.arguments[:rule_id], read_opts) do
            {:ok, nil} ->
              {:error, "Rule not found"}

            {:ok, rule} ->
              delete_opts = [actor: actor, tenant: tenant_id]

              case Ash.destroy(rule, delete_opts) do
                :ok ->
                  {:ok, %{deleted: true, rule_id: input.arguments[:rule_id]}}

                {:error, error} ->
                  Logger.error("Failed to delete rule: #{inspect(error)}")
                  {:error, "Failed to delete rule: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get rule for deletion: #{inspect(error)}")
              {:error, "Failed to get rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :list_rule_executions, :map do
      description """
      List rule execution history with optional filtering.

      Shows when rules matched requests and their results.
      """

      argument :rule_id, :string do
        description "Filter by specific rule ID"
      end

      argument :success, :boolean do
        description "Filter by success status"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_executions_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              results = Enum.map(executions, &format_execution/1)
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list rule executions: #{inspect(error)}")
              {:error, "Failed to list rule executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_rule_executions: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Read operations: any authenticated role can view rules and executions
    policy action([:list_rules, :get_rule, :list_rule_executions]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Write operations: tenant_admin only
    policy action([:create_rule, :update_rule, :delete_rule]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Private helper functions

  defp build_rules_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    RoutingRule
    |> apply_enabled_filter(arguments[:enabled])
    |> sort(priority: :asc, name: :asc)
    |> limit(limit)
  end

  defp apply_enabled_filter(query, nil), do: query

  defp apply_enabled_filter(query, enabled) do
    import Ash.Query
    filter(query, enabled == ^enabled)
  end

  defp build_executions_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    RuleExecution
    |> apply_rule_id_filter(arguments[:rule_id])
    |> apply_success_filter(arguments[:success])
    |> sort(inserted_at: :desc)
    |> limit(limit)
  end

  defp apply_rule_id_filter(query, nil), do: query
  defp apply_rule_id_filter(query, ""), do: query

  defp apply_rule_id_filter(query, rule_id) do
    import Ash.Query
    filter(query, routing_rule_id == ^rule_id)
  end

  defp apply_success_filter(query, nil), do: query

  defp apply_success_filter(query, success) do
    import Ash.Query
    filter(query, success == ^success)
  end

  # Format rule for list view (summary)
  defp format_rule(rule) do
    %{
      id: rule.id,
      name: rule.name,
      description: rule.description,
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      continue: rule.continue,
      conditions_count: length(rule.conditions || []),
      request_transformations_count: length(rule.request_transformations || []),
      response_transformations_count: length(rule.response_transformations || []),
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at
    }
  end

  # Format rule with full details
  defp format_rule_full(rule) do
    %{
      id: rule.id,
      name: rule.name,
      description: rule.description,
      host_pattern: rule.host_pattern,
      priority: rule.priority,
      enabled: rule.enabled,
      continue: rule.continue,
      conditions: rule.conditions,
      request_transformations: rule.request_transformations,
      response_transformations: rule.response_transformations,
      metadata: rule.metadata,
      inserted_at: rule.inserted_at,
      updated_at: rule.updated_at
    }
  end

  defp format_execution(execution) do
    %{
      id: execution.id,
      routing_rule_id: execution.routing_rule_id,
      exchange_id: execution.exchange_id,
      request_id: execution.request_id,
      method: execution.method,
      original_url: execution.original_url,
      transformed_url: execution.transformed_url,
      conditions_matched: execution.conditions_matched,
      transformations_applied: execution.transformations_applied,
      execution_time_ms: execution.execution_time_ms,
      success: execution.success,
      error_message: execution.error_message,
      inserted_at: execution.inserted_at
    }
  end
end
