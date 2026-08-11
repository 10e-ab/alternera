defmodule ReactiveProxy.RoutingRules do
  @moduledoc """
  The RoutingRules domain handles request routing and transformation rules.

  This domain provides functionality for:
  - Creating and managing routing rules per tenant
  - Evaluating conditions against incoming requests
  - Applying transformations to requests and responses
  - Recording rule execution statistics
  - Caching rules for high-performance evaluation
  """

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshPaperTrail.Domain]

  admin do
    show? true
  end

  paper_trail do
    include_versions?(true)
  end

  resources do
    resource ReactiveProxy.RoutingRules.RoutingRule do
      define :create_rule, action: :create, args: [:tenant_id, :name, :host_pattern]
      define :update_rule, action: :update
      define :delete_rule, action: :destroy
      define :get_rule, action: :read, get_by: [:id]
      define :list_rules_by_tenant, action: :by_tenant, args: [:tenant_id]
      define :list_enabled_rules_by_tenant, action: :enabled_by_tenant, args: [:tenant_id]
      define :find_rules_by_host, action: :by_host_pattern, args: [:tenant_id, :host]
    end

    resource ReactiveProxy.RoutingRules.RuleExecution do
      define :create_execution, action: :create
      define :get_execution, action: :read, get_by: [:id]
      define :list_executions_by_rule, action: :by_rule, args: [:routing_rule_id]
      define :list_executions_by_tenant, action: :by_tenant, args: [:tenant_id]
      define :list_recent_executions, action: :recent_executions, args: [:tenant_id]
      define :list_failed_executions, action: :failed_executions, args: [:tenant_id]
      define :get_execution_stats, action: :execution_stats, args: [:tenant_id]
    end

    resource ReactiveProxy.RoutingRules.CompilationStatus do
      define :get_compilation_status, action: :by_tenant, args: [:tenant_id]
      define :get_compilation_status_by_tenant, action: :by_tenant, args: [:tenant_id]
      define :create_compilation_status, action: :create
      define :update_compilation_status, action: :update
      define :set_compilation_status, action: :set_status
      define :record_compilation_success, action: :record_compilation
      define :record_compilation_failure, action: :record_failure
      define :set_active_version, action: :set_active_version
      define :compile_rules, action: :compile
    end

    resource ReactiveProxy.RoutingRules.CompiledModule do
      define :create_compiled_module, action: :create
      define :get_compiled_module, action: :read, get_by: [:id]
      define :list_compiled_modules, action: :by_tenant, args: [:tenant_id]
      define :get_module_by_version, action: :by_tenant_and_version, args: [:tenant_id, :version]
      define :get_latest_module, action: :latest_by_tenant, args: [:tenant_id]
      define :list_module_versions, action: :versions_by_tenant, args: [:tenant_id]
      define :delete_compiled_module, action: :destroy
      define :cleanup_old_modules, action: :cleanup_old_versions
      define :load_compiled_module, action: :load_module
    end
  end

  authorization do
    authorize :by_default
  end

  # Delegate to extracted modules for separation of concerns
  require Logger

  alias ReactiveProxy.RoutingRules.Cache
  alias ReactiveProxy.RoutingRules.Evaluator
  alias ReactiveProxy.RoutingRules.Transformer

  @doc """
  Starts the ETS cache for routing rules.
  """
  def start_cache, do: Cache.start()

  @doc """
  Clears the rules cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all), do: Cache.clear(tenant_id)

  @doc """
  Caches routing rules for a tenant.
  """
  def cache_rules(tenant_id, rules), do: Cache.put(tenant_id, rules)

  @doc """
  Gets cached routing rules for a tenant, or fetches and caches them if not present.
  """
  def get_cached_rules(tenant_id, opts \\ []) do
    Cache.get_or_fetch(tenant_id, fn -> fetch_rules_from_db(tenant_id) end, opts)
  end

  @doc """
  Checks if any enabled routing rules exist for a tenant and optionally for a specific host.

  Returns true if rules exist, false otherwise.
  """
  def has_rules?(tenant_id, host \\ nil) do
    rules = get_cached_rules(tenant_id)

    case host do
      nil ->
        # Just check if tenant has any rules
        rules != []

      host when is_binary(host) ->
        # Check if any rule matches this host
        Enum.any?(rules, &Evaluator.rule_matches_host?(&1, host))
    end
  end

  @doc """
  Evaluates routing rules against a request to find matching rules.

  Returns a list of matching rules sorted by priority.
  """
  def evaluate_rules(tenant_id, request_attrs, opts \\ []) do
    rules = get_cached_rules(tenant_id, opts)
    host = Map.get(request_attrs, :host, "")

    rules
    |> Enum.filter(fn rule ->
      Evaluator.rule_matches_host?(rule, host) and
        Evaluator.rule_conditions_match?(rule, request_attrs)
    end)
    |> Enum.sort_by(& &1.priority)
  end

  @doc """
  Applies transformations from a rule to a request or response.

  Returns the transformed data structure.
  """
  def apply_transformations(data, transformations, type \\ :request) do
    Transformer.apply(data, transformations, type)
  end

  @doc """
  Records the execution of a routing rule.
  """
  def record_execution(attrs) do
    create_execution(attrs)
  end

  @doc """
  Gets execution statistics for rules.
  """
  def get_statistics(tenant_id, opts \\ []) do
    rule_id = Keyword.get(opts, :rule_id)
    hours = Keyword.get(opts, :hours, 24)

    recent_executions = list_recent_executions(tenant_id, hours: hours)

    # `execution_time_us` is the whole rule-engine window for the REQUEST, not
    # this row's share of it — a 3-rule cascade writes the same total to all
    # three rows. Averaging over rows would therefore report roughly 3x the
    # real per-request cost for any tenant using cascades, so count each
    # request once. Rows with no request_id fall back to their own identity.
    {total, successful, rule_ids, times_by_request} =
      Enum.reduce(recent_executions, {0, 0, MapSet.new(), %{}}, fn exec,
                                                                   {tot, succ, ids, times} ->
        new_succ = if exec.success, do: succ + 1, else: succ

        new_times =
          if exec.execution_time_us,
            do: Map.put_new(times, exec.request_id || {:row, exec.id}, exec.execution_time_us),
            else: times

        {tot + 1, new_succ, MapSet.put(ids, exec.routing_rule_id), new_times}
      end)

    avg_time =
      case map_size(times_by_request) do
        0 -> 0.0
        count -> times_by_request |> Map.values() |> Enum.sum() |> Kernel./(count)
      end

    stats = %{
      total_executions: total,
      successful_executions: successful,
      failed_executions: total - successful,
      avg_execution_time: avg_time,
      rules_hit: MapSet.size(rule_ids)
    }

    if rule_id do
      Map.merge(stats, rule_specific_stats(recent_executions, rule_id))
    else
      stats
    end
  end

  # Single pass for rule-specific stats
  defp rule_specific_stats(recent_executions, rule_id) do
    {rule_total, rule_successful, rule_time_sum, rule_time_count} =
      Enum.reduce(recent_executions, {0, 0, 0.0, 0}, fn exec, {tot, succ, t_sum, t_cnt} ->
        if exec.routing_rule_id == rule_id do
          new_succ = if exec.success, do: succ + 1, else: succ

          {new_t_sum, new_t_cnt} =
            if exec.execution_time_us,
              do: {t_sum + exec.execution_time_us, t_cnt + 1},
              else: {t_sum, t_cnt}

          {tot + 1, new_succ, new_t_sum, new_t_cnt}
        else
          {tot, succ, t_sum, t_cnt}
        end
      end)

    rule_avg_time = if rule_time_count > 0, do: rule_time_sum / rule_time_count, else: 0.0

    %{
      rule_total_executions: rule_total,
      rule_successful_executions: rule_successful,
      rule_failed_executions: rule_total - rule_successful,
      rule_avg_execution_time: rule_avg_time
    }
  end

  # Private functions

  defp fetch_rules_from_db(tenant_id) do
    case list_enabled_rules_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rules} ->
        {:ok, rules}

      {:error, reason} ->
        Logger.error(
          "Failed to load routing rules for tenant #{tenant_id}: #{inspect(reason)} — " <>
            "rules will not apply this request; result NOT cached, next request retries"
        )

        {:error, reason}

      rules when is_list(rules) ->
        {:ok, rules}
    end
  end
end
