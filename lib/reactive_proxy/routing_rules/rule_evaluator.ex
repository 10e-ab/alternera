defmodule ReactiveProxy.RoutingRules.RuleEvaluator do
  @moduledoc """
  Evaluates routing rules using either compiled modules or interpreted rules.
  Provides seamless fallback and version selection support.
  """

  require Logger
  alias ReactiveProxy.Proxy.{RoutingRuleMatcher, RoutingRuleTransformer}
  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.{RulesCompiler, Runtime, Storage}

  # Cache TTL for evaluation mode (5 minutes)
  @eval_mode_cache_ttl_ms 300_000

  @doc """
  Evaluates routing rules for a request, using compiled modules when available.
  Returns {:ok, transformed_request, applied_rules} or {:ok, request, []} if no rules apply.
  """
  def evaluate(request, tenant_id, rules \\ nil) do
    start_time = System.monotonic_time(:microsecond)

    # Check if we should use compiled rules
    case get_evaluation_mode(tenant_id) do
      {:compiled, module_name, version} ->
        evaluate_compiled(request, tenant_id, module_name, version, rules, start_time)

      :interpreted ->
        evaluate_interpreted(request, tenant_id, rules, start_time)
    end
  end

  @doc """
  Gets the evaluation mode for a tenant (compiled vs interpreted).
  Returns {:compiled, module_name, version} or :interpreted.
  Uses caching to avoid database queries on every request.
  """
  def get_evaluation_mode(tenant_id) do
    cache_key = {tenant_id, :eval_mode}
    now = System.monotonic_time(:millisecond)

    # Check cache first
    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, {mode, cached_at}}] when now - cached_at < @eval_mode_cache_ttl_ms ->
        # Cache hit
        mode

      _ ->
        # Cache miss or expired - fetch and cache
        mode = fetch_evaluation_mode(tenant_id)
        :ets.insert(:routing_rules_cache, {cache_key, {mode, now}})
        mode
    end
  end

  @doc """
  Invalidates the cached evaluation mode for a tenant.
  Call this when compilation status changes.
  """
  def invalidate_eval_mode_cache(tenant_id) do
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode})
    Logger.debug("Invalidated evaluation mode cache for tenant #{tenant_id}")
  end

  defp fetch_evaluation_mode(tenant_id) do
    # Check compilation status for this tenant
    case RoutingRules.get_compilation_status_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, [%{active_version: nil}]} ->
        # User explicitly selected "None (Use Interpreted)"
        :interpreted

      {:ok, [%{active_version: version}]} when is_integer(version) ->
        # User selected a specific version
        module_name = RulesCompiler.module_name_for_tenant(tenant_id, version)

        # Check if module is loaded using Code.ensure_loaded
        case Code.ensure_loaded(module_name) do
          {:module, ^module_name} ->
            {:compiled, module_name, version}

          {:error, _} ->
            # Try to load it from database
            case Runtime.load_module(tenant_id, version) do
              :ok ->
                {:compiled, module_name, version}

              {:error, reason} ->
                Logger.warning(
                  "Failed to load compiled module for tenant #{tenant_id} version #{version}: #{inspect(reason)}"
                )

                :interpreted
            end
        end

      _ ->
        # No compilation status or error - use interpreted
        :interpreted
    end
  end

  # Evaluate using compiled module
  defp evaluate_compiled(request, tenant_id, module_name, version, rules, start_time) do
    # Get compiler options for this version
    compiler_options = get_compiler_options(tenant_id, version)

    record_execution =
      Map.get(compiler_options, "record_execution", false) ||
        Map.get(compiler_options, :record_execution, false)

    try do
      # Call the compiled module's evaluate function
      case module_name.evaluate(request) do
        nil ->
          # No rule matched
          evaluation_time = System.monotonic_time(:microsecond) - start_time
          log_evaluation(:compiled, tenant_id, start_time, 0)

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(request, %{
              compiled_rules_version: version,
              rule_evaluation_time_us: evaluation_time,
              rule_evaluation_mode: :compiled,
              record_execution: record_execution
            })

          {:ok, tracked_request, []}

        {rule_id, transformed_request} ->
          # Rule matched and transformation applied
          evaluation_time = System.monotonic_time(:microsecond) - start_time
          applied_rule = get_rule_by_id(rule_id, rules, tenant_id)
          log_evaluation(:compiled, tenant_id, start_time, 1)

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(transformed_request, %{
              compiled_rules_version: version,
              rule_evaluation_time_us: evaluation_time,
              rule_evaluation_mode: :compiled,
              record_execution: record_execution
            })

          {:ok, tracked_request, [applied_rule]}

        rule_ids when is_list(rule_ids) ->
          # Multiple rules matched
          evaluation_time = System.monotonic_time(:microsecond) - start_time
          applied_rules = Enum.map(rule_ids, &get_rule_by_id(&1, rules, tenant_id))
          transformed_request = apply_transformations(request, applied_rules)
          log_evaluation(:compiled, tenant_id, start_time, length(rule_ids))

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(transformed_request, %{
              compiled_rules_version: version,
              rule_evaluation_time_us: evaluation_time,
              rule_evaluation_mode: :compiled,
              record_execution: record_execution
            })

          {:ok, tracked_request, applied_rules}
      end
    rescue
      error ->
        Logger.error("Error evaluating compiled rules for tenant #{tenant_id}: #{inspect(error)}")
        # Fall back to interpreted evaluation
        evaluate_interpreted(request, tenant_id, rules, start_time)
    end
  end

  # Evaluate using interpreted rules
  # Note: The fast path for "no rules for host" is now handled at a higher level
  # (in RoutingRuleEngine.apply_rules/2) using has_rules_for_host?/2.
  # By the time we get here, we know there ARE rules that could match this host.
  defp evaluate_interpreted(request, tenant_id, rules, start_time) do
    # For interpreted mode, we always record metrics (no compiled options to check)
    # Get rules if not provided
    rules = rules || get_tenant_rules(tenant_id)

    # Evaluate rules (we know there are rules for this host)
    {transformed_request, applied_rules} = apply_rules_with_cascade(request, rules)

    evaluation_time = System.monotonic_time(:microsecond) - start_time
    log_evaluation(:interpreted, tenant_id, start_time, length(applied_rules))

    # Add tracking data to transformed request
    tracked_request =
      Map.merge(transformed_request, %{
        compiled_rules_version: nil,
        rule_evaluation_time_us: evaluation_time,
        rule_evaluation_mode: :interpreted,
        # Always record for interpreted mode
        record_execution: true
      })

    {:ok, tracked_request, applied_rules}
  end

  # Apply rules with cascade support (continue parameter)
  defp apply_rules_with_cascade(request, rules) do
    # Sort rules by priority
    sorted_rules = Enum.sort_by(rules, & &1.priority)

    # Apply rules one by one, respecting continue parameter
    Enum.reduce_while(sorted_rules, {request, []}, fn rule, {acc_request, acc_rules} ->
      if RoutingRuleMatcher.matches?(rule, acc_request) do
        # Apply transformations from this rule
        transformed = RoutingRuleTransformer.apply_request_transformations(acc_request, [rule])
        applied_rules = acc_rules ++ [rule]

        # Check if we should continue or stop
        if rule.continue == false do
          # Stop processing - this is a terminal rule
          {:halt, {transformed, applied_rules}}
        else
          # Continue to next rule with transformed request
          {:cont, {transformed, applied_rules}}
        end
      else
        # Rule doesn't match, continue to next
        {:cont, {acc_request, acc_rules}}
      end
    end)
  end

  # Apply transformations from multiple rules
  defp apply_transformations(request, rules) do
    # Use the RoutingRuleTransformer's apply_request_transformations function
    RoutingRuleTransformer.apply_request_transformations(request, rules)
  end

  # Get a rule by ID from cache or database
  defp get_rule_by_id(rule_id, cached_rules, _tenant_id) do
    # First check cached rules
    if cached_rules do
      Enum.find(cached_rules, &(&1.id == rule_id))
    else
      # Load from database if not cached
      case RoutingRules.get_rule(rule_id, actor: ReactiveProxy.SystemActor.new()) do
        {:ok, rule} -> rule
        _ -> nil
      end
    end
  end

  # Get tenant rules from database
  defp get_tenant_rules(tenant_id) do
    case RoutingRules.list_enabled_rules_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rules} -> rules
      _ -> []
    end
  end

  # Log evaluation metrics
  defp log_evaluation(mode, tenant_id, start_time, rules_matched) do
    duration = System.monotonic_time(:microsecond) - start_time

    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :evaluate, mode],
      %{
        duration: duration,
        rules_matched: rules_matched
      },
      %{tenant_id: tenant_id}
    )

    Logger.debug(
      "Rule evaluation (#{mode}) for tenant #{tenant_id}: #{rules_matched} rules matched in #{duration}μs"
    )
  end

  # Get compiler options for a specific version
  defp get_compiler_options(tenant_id, version) do
    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        # Handle both string and atom keys
        Map.get(module_data.metadata, "compiler_options") ||
          Map.get(module_data.metadata, :compiler_options, %{})

      _ ->
        %{}
    end
  end

  # Host pattern cache functions
  #
  # These functions determine if ANY enabled rule has a host_pattern that matches
  # a given host. This is semantically different from the old approach which cached
  # "this request didn't match" - now we cache "does any rule's host_pattern match?".
  #
  # This allows us to skip rule evaluation entirely for hosts that don't match
  # any rule's host_pattern, regardless of other conditions (headers, path, etc.).

  @doc """
  Checks if any enabled rule has a host_pattern that matches the given host.

  Returns:
  - :has_rules - at least one rule's host_pattern matches this host
  - :no_rules - no rule's host_pattern matches (safe to skip evaluation)
  - :not_cached - need to compute (will cache result)

  This function caches results and is invalidated when rules change.
  For compiled mode, it delegates to the compiled module's has_rules_for_host?/1.
  For interpreted mode, it checks against cached rules' host patterns.
  """
  def has_rules_for_host?(tenant_id, host) when is_binary(host) do
    cache_key = {tenant_id, :host_has_rules, host}

    # Check cache first
    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, true}] ->
        :has_rules

      [{^cache_key, false}] ->
        :no_rules

      [] ->
        # Not cached - compute and cache
        compute_and_cache_host_rules(tenant_id, host, cache_key)
    end
  end

  def has_rules_for_host?(_tenant_id, _host), do: :not_cached

  # Compute whether any rule matches the host and cache the result
  defp compute_and_cache_host_rules(tenant_id, host, cache_key) do
    result =
      case get_evaluation_mode(tenant_id) do
        {:compiled, module_name, _version} ->
          # Use compiled module's function if available
          if function_exported?(module_name, :has_rules_for_host?, 1) do
            module_name.has_rules_for_host?(host)
          else
            # Fallback to interpreted check if function not available
            check_rules_for_host_interpreted(tenant_id, host)
          end

        :interpreted ->
          check_rules_for_host_interpreted(tenant_id, host)
      end

    # Cache the result
    :ets.insert(:routing_rules_cache, {cache_key, result})

    if result do
      :has_rules
    else
      :no_rules
    end
  end

  # Check if any rule's host_pattern matches using interpreted rules
  defp check_rules_for_host_interpreted(tenant_id, host) do
    rules = get_tenant_rules(tenant_id)

    Enum.any?(rules, fn rule ->
      pattern = rule.host_pattern || rule[:host_pattern]
      pattern && RoutingRuleMatcher.host_pattern_matches?(pattern, host)
    end)
  end

  @doc """
  Invalidates the host pattern cache for a tenant.
  Call this when routing rules change for the tenant.
  """
  def invalidate_host_rules_cache(tenant_id) do
    # Delete all host_has_rules entries for this tenant
    match_spec = [
      {{{:"$1", :host_has_rules, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ]

    deleted = :ets.select_delete(:routing_rules_cache, match_spec)
    Logger.debug("Invalidated #{deleted} host rules cache entries for tenant #{tenant_id}")
    :ok
  end

  # Keep the old function name as an alias for backward compatibility during transition
  @doc false
  def invalidate_host_no_match_cache(tenant_id) do
    invalidate_host_rules_cache(tenant_id)
  end
end
