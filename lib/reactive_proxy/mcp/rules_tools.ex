defmodule ReactiveProxy.Mcp.RulesTools do
  @moduledoc """
  MCP tools for managing routing rules via the MCP protocol.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.RoutingRules.CompilationStatus
  alias ReactiveProxy.RoutingRules.CompilationSupervisor
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.RoutingRules.RuleExecution
  require Ash.Query
  require Logger

  alias ReactiveProxy.Mcp.ErrorLog
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.TrafficQuery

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
              ErrorLog.log("list rules", error)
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
              ErrorLog.log("get rule", error)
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
      - proxy user: {"type": "proxy_user", "value": "<proxy user id>"} — the proxy user
        the request authenticated as; a request with none never matches
      - request body: {"type": "request_body", "operator": "contains", "value": "needle"}
        (operators equals, contains, regex)
      - request body JSON: {"type": "request_body_json", "json_path": "$.kind",
        "expected_value": "order"} (omit expected_value to test that the path exists)
      - request body XML: {"type": "request_body_xml", "xpath": "//kind",
        "expected_value": "order"}

      Body conditions hold only while the tenant has body_matching_enabled on, and
      then cost something: the proxy reads the request body, up to
      body_match_max_bytes, before applying rules, for the requests the rule's other
      conditions match, and holds them until the client has sent all of it. A rule
      with body conditions only is refused unless its host pattern names one host.

      Operators: equals, contains, starts_with, exists, regex, matches
      Add "negate": true to a condition to require that it does NOT hold.

      ## Transformations (array of objects)
      - Add headers: {"type": "headers", "add": {"X-New": "value", "X-Other": "val2"}}
      - Remove headers: {"type": "headers", "remove": ["X-Old", "X-Remove"]}
      - Add query params: {"type": "query", "add": {"key": "value"}}
      - Rewrite path: {"type": "path", "action": "rewrite", "value": "/new/path"}
      - Path prefix: {"type": "path", "action": "prefix", "value": "/api/v2"}
      - Rewrite host: {"type": "rewrite_host", "target_host": "new.example.com:8080"}
      - Body, in request_transformations or response_transformations:
        {"type": "body", "action": "replace" | "append" | "prepend", "value": "text"}
        {"type": "body", "action": "regex_replace", "pattern": "a+", "replacement": "b"}
        {"type": "body", "action": "json_set", "field": "user.name", "value": "\\"Ada\\""}
        (value is JSON; text that is not JSON is set as a string)
        {"type": "body", "action": "json_remove", "field": "user.password"}
        {"type": "body", "action": "json_merge", "value": "{\\"debug\\": true}"}
        field is a dot path of object keys; a number addresses an array element.

      Body transformations apply only while the tenant has body_transformations_enabled
      on, and then cost something: the request or response is held in memory, up to
      body_inspect_max_bytes, decoded, rewritten, re-compressed with its own coding and
      sent with a new Content-Length. A body over that cap, a coding the proxy cannot
      decode, a 206, a HEAD/204/304 or text/event-stream response, or a request
      without a body is forwarded untouched. Tests and the recording see the body as
      the client or upstream sent it.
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
        description "Optional metadata map. The keys retry_policy (disabled|safe|idempotent|all_methods), timeout_ms (1000..600000) and protocol_preference (http1|http2) are configuration overrides applied to matching requests; they require the rule_overrides licence feature."
        default %{}
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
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
              ErrorLog.log("create rule", error)
              {:error, "Failed to create rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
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
        description "Updated metadata (see create_rule for the configuration-override keys)"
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
                  ErrorLog.log("update rule", error)
                  {:error, "Failed to update rule: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get rule for update", error)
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
                  ErrorLog.log("delete rule", error)
                  {:error, "Failed to delete rule: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get rule for deletion", error)
              {:error, "Failed to get rule: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_rule: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :compile_rules, :map do
      description """
      Trigger compilation of routing rules for the current tenant.

      Compiles enabled rules into a runtime module for faster evaluation.
      Returns the compilation status. Use get_compilation_status to check progress.
      """

      argument :force, :boolean do
        description "Force compilation even if already in progress"
        default false
      end

      run fn input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          case CompilationSupervisor.compile_tenant(tenant_id,
                 load_after_compile: false,
                 force: input.arguments[:force] || false
               ) do
            {:ok, result} ->
              {:ok,
               %{
                 status: "compiling",
                 message: "Compilation started",
                 result: inspect(result)
               }}

            {:error, error} ->
              ErrorLog.log("compile rules", error)
              {:error, "Failed to compile rules: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in compile_rules: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_compilation_status, :map do
      description """
      Get the current rule compilation status for the current tenant.

      Returns: status (idle/compiling/compiled/failed), compiled_at, compilation_time_us,
      active_version, available_versions, error_message.
      """

      run fn _input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              {:ok, format_compilation_status(status)}

            {:ok, []} ->
              {:ok, %{status: "idle", message: "No compilation status found"}}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_compilation_status: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :set_active_rule_version, :map do
      description """
      Switch the active compiled rule version for the current tenant.

      Set to null to switch back to interpreted mode.
      Use get_compilation_status to see available_versions.
      """

      argument :version, :integer do
        description "Version number to activate (null for interpreted mode)"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          # Activating a compiled version is licensed; setting nil reverts to
          # the free interpreted mode and must stay open after a license lapse.
          if not is_nil(input.arguments[:version]) do
            ensure_compiled_rules_enabled!(tenant_id)
          end

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              case Ash.update(status, %{active_version: input.arguments[:version]},
                     actor: ReactiveProxy.SystemActor.new(),
                     action: :set_active_version
                   ) do
                {:ok, updated} ->
                  {:ok, format_compilation_status(updated)}

                {:error, error} ->
                  ErrorLog.log("set active version", error)
                  {:error, "Failed to set active version: #{inspect(error)}"}
              end

            {:ok, []} ->
              {:error, "No compilation status found for tenant"}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in set_active_rule_version: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :deactivate_rules, :map do
      description """
      Deactivate compiled rules, reverting to interpreted mode.

      This is equivalent to setting active_version to null.
      """

      run fn _input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            raise "Tenant context required"
          end

          # Deliberately NOT license-gated: deactivating reverts to the free
          # interpreted mode, and that path must stay open after a license
          # lapse (otherwise a downgraded tenant is stuck running a stale
          # compiled version).

          read_opts = [actor: actor, tenant: tenant_id]

          import Ash.Query

          query =
            CompilationStatus
            |> Ash.Query.do_filter(tenant_id: tenant_id)

          case Ash.read(query, read_opts) do
            {:ok, [status | _]} ->
              case Ash.update(status, %{active_version: nil},
                     actor: ReactiveProxy.SystemActor.new(),
                     action: :set_active_version
                   ) do
                {:ok, updated} ->
                  {:ok,
                   Map.merge(format_compilation_status(updated), %{
                     message: "Rules deactivated, using interpreted mode"
                   })}

                {:error, error} ->
                  ErrorLog.log("deactivate rules", error)
                  {:error, "Failed to deactivate rules: #{inspect(error)}"}
              end

            {:ok, []} ->
              {:ok, %{status: "idle", message: "No compiled rules to deactivate"}}

            {:error, error} ->
              ErrorLog.log("get compilation status", error)
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in deactivate_rules: #{Exception.message(error)}")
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

      argument :hours, :integer do
        description """
        How far back to look, in hours. Defaults to one unit of the tenant's
        retention period (a day, a week or a month, per its partition
        interval).
        """

        constraints min: 1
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

          query = build_executions_query(input.arguments, tenant_id)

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
              ErrorLog.log("list rule executions", error)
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
    policy action([:list_rules, :get_rule, :list_rule_executions, :get_compilation_status]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Write operations: tenant_admin only
    policy action([
             :create_rule,
             :update_rule,
             :delete_rule,
             :compile_rules,
             :set_active_rule_version,
             :deactivate_rules
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Private helper functions

  # Compiled-rules is a licensed feature. MCP actions that activate a compiled
  # version do so via a SystemActor (bypassing authorization), so gate them
  # explicitly here. Only *activation* is gated — deactivate_rules and
  # set_active_rule_version(nil) revert to the free interpreted mode and stay
  # open. Raised message is surfaced by each action's rescue clause.
  defp ensure_compiled_rules_enabled!(tenant_id) do
    unless ReactiveProxy.Licensing.feature_enabled?(:compiled_rules) do
      Logger.warning(
        "Compiled-rules MCP action blocked: :compiled_rules not enabled (tenant #{tenant_id})"
      )

      raise "Rule compilation requires a license"
    end
  end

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

  defp build_executions_query(arguments, tenant_id) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    RuleExecution
    |> apply_rule_id_filter(arguments[:rule_id])
    |> apply_success_filter(arguments[:success])
    |> apply_id_floor(arguments[:hours], tenant_id)
    |> sort(id: :desc)
    |> limit(limit)
  end

  # rule_executions is a partitioned traffic table: `RequireTimeRange` refuses
  # a read that cannot prune partitions, and neither `routing_rule_id` nor
  # `success` can — a rule outlives any one partition. Without a floor this
  # tool returned an error for every call, whatever the caller asked for.
  #
  # The floor is an id, not a timestamp, because the partitions are RANGE (id)
  # over a time-ordered UUIDv7. `search_rule_executions` is the tool for
  # picking a window deliberately; this one just needs a sane default.
  defp apply_id_floor(query, hours, tenant_id) do
    import Ash.Query

    from =
      if is_integer(hours) and hours > 0 do
        DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
      else
        TrafficQuery.default_lookback_start(tenant_id)
      end

    filter(query, id >= ^UUIDv7.from_datetime(from))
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

  defp format_compilation_status(status) do
    %{
      status: status.status,
      compiled_at: status.compiled_at,
      compilation_time_us: status.compilation_time_us,
      rules_hash: status.rules_hash,
      module_version: status.module_version,
      active_version: status.active_version,
      available_versions: status.available_versions || [],
      error_message: status.error_message,
      updated_at: status.updated_at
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
      execution_time_us: execution.execution_time_us,
      success: execution.success,
      error_message: execution.error_message,
      inserted_at: execution.inserted_at
    }
  end
end
