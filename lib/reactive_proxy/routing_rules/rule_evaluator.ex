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
  defp evaluate_interpreted(request, tenant_id, rules, start_time) do
    # For interpreted mode, we always record metrics (no compiled options to check)
    # Get rules if not provided
    rules = rules || get_tenant_rules(tenant_id)

    # Extract host for no-match cache check
    host = get_request_host(request)

    # Check if this host is cached as "no rules match"
    case check_host_no_match_cache(tenant_id, host) do
      :no_match ->
        # Fast path: we know no rules match this host
        evaluation_time = System.monotonic_time(:microsecond) - start_time
        log_evaluation(:interpreted_cached, tenant_id, start_time, 0)

        tracked_request =
          Map.merge(request, %{
            compiled_rules_version: nil,
            rule_evaluation_time_us: evaluation_time,
            rule_evaluation_mode: :interpreted_cached,
            record_execution: true
          })

        {:ok, tracked_request, []}

      :not_cached ->
        # Need to evaluate rules
        {transformed_request, applied_rules} = apply_rules_with_cascade(request, rules)

        evaluation_time = System.monotonic_time(:microsecond) - start_time
        log_evaluation(:interpreted, tenant_id, start_time, length(applied_rules))

        # Cache the result if no rules matched
        if applied_rules == [] and host != nil do
          cache_host_no_match(tenant_id, host)
        end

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

  # Host no-match cache functions

  # Extract host from request
  defp get_request_host(request) do
    request[:host] || ReactiveProxy.Proxy.HttpUtils.get_host_from_request(request)
  end

  @doc """
  Check if host is cached as "no rules match".
  Returns :no_match if cached, :not_cached otherwise.
  Cache is invalidated via PubSub when rules change, no TTL needed.
  """
  def check_host_no_match_cache(tenant_id, host) when is_binary(host) do
    cache_key = {tenant_id, :no_match_host, host}

    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, true}] ->
        :no_match

      _ ->
        :not_cached
    end
  end

  def check_host_no_match_cache(_tenant_id, _host), do: :not_cached

  @doc """
  Cache host as "no rules match".
  Invalidated via PubSub when rules change for this tenant.
  """
  def cache_host_no_match(tenant_id, host) when is_binary(host) do
    cache_key = {tenant_id, :no_match_host, host}
    :ets.insert(:routing_rules_cache, {cache_key, true})

    Logger.debug("Cached host #{host} as no-match for tenant #{tenant_id}")
    :ok
  end

  def cache_host_no_match(_tenant_id, _host), do: :ok

  @doc """
  Invalidates the host no-match cache for a tenant.
  Call this when routing rules change for the tenant.
  """
  def invalidate_host_no_match_cache(tenant_id) do
    # Delete all no-match entries for this tenant
    match_spec = [
      {{{:"$1", :no_match_host, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ]

    deleted = :ets.select_delete(:routing_rules_cache, match_spec)
    Logger.debug("Invalidated #{deleted} host no-match cache entries for tenant #{tenant_id}")
    :ok
  end
end
