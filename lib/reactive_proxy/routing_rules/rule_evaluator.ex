defmodule ReactiveProxy.RoutingRules.RuleEvaluator do
  @moduledoc """
  Evaluates routing rules using either compiled modules or interpreted rules.
  Provides seamless fallback and version selection support.
  """

  require Logger
  alias ReactiveProxy.Proxy.{RoutingRuleMatcher, RoutingRuleTransformer}
  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.{RulesCompiler, Runtime, Storage}
  alias ReactiveProxy.Settings.TenantFlags

  # Cache TTL for evaluation mode and compiler options (5 minutes)
  @eval_mode_cache_ttl_ms 300_000
  @compiler_options_cache_ttl_ms 300_000

  @doc """
  Evaluates routing rules for a request, using compiled modules when available.
  Returns {:ok, transformed_request, applied_rules} or {:ok, request, []} if no rules apply.

  Options:
    - `rule_version_override` - Override the tenant's active rule version.
      nil = use tenant default, 0 = force interpreted, N = use specific compiled version.
  """
  def evaluate(request, tenant_id, rules \\ nil, opts \\ []) do
    start_time = System.monotonic_time(:microsecond)
    rule_version_override = Keyword.get(opts, :rule_version_override)

    # Check if we should use compiled rules
    case get_evaluation_mode(tenant_id, rule_version_override) do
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

  When `rule_version_override` is provided:
    - nil: use tenant default (cached)
    - 0: force interpreted mode
    - N (positive integer): use specific compiled version
  """
  def get_evaluation_mode(tenant_id, rule_version_override \\ nil)

  def get_evaluation_mode(tenant_id, nil) do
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

  def get_evaluation_mode(_tenant_id, 0), do: :interpreted

  def get_evaluation_mode(tenant_id, version) when is_integer(version) and version > 0 do
    module_name = RulesCompiler.module_name_for_tenant(tenant_id, version)

    case Code.ensure_loaded(module_name) do
      {:module, ^module_name} ->
        {:compiled, module_name, version}

      {:error, _} ->
        case Runtime.load_module(tenant_id, version) do
          :ok ->
            {:compiled, module_name, version}

          {:error, reason} ->
            Logger.warning(
              "Failed to load compiled rule module for tenant #{tenant_id} version #{version} (per-user override): #{inspect(reason)}"
            )

            :interpreted
        end
    end
  end

  @doc """
  Invalidates the cached evaluation mode and compiler options for a tenant.
  Call this when compilation status changes.
  """
  def invalidate_eval_mode_cache(tenant_id) do
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode})

    # Also invalidate compiler options cache for all versions
    match_spec = [
      {{{:"$1", :compiler_options, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ]

    :ets.select_delete(:routing_rules_cache, match_spec)
    Logger.debug("Invalidated evaluation mode and compiler options cache for tenant #{tenant_id}")
  end

  @doc """
  Invalidates the cached evaluation mode and immediately re-primes it.

  Rebuilding the entry costs a compilation-status read; doing it here moves
  that read off the request path, so the first request after a compile or an
  activation is not the one that pays for it.

  Call this instead of `invalidate_eval_mode_cache/1` from write paths that
  change the mode, and only AFTER the transaction commits — priming from
  inside it would cache the pre-commit row.

  Priming is best-effort: any failure leaves the entry absent, which is
  correct (the next request rebuilds it) and never stale.
  """
  def refresh_eval_mode_cache(tenant_id) do
    invalidate_eval_mode_cache(tenant_id)

    try do
      get_evaluation_mode(tenant_id)
      :ok
    rescue
      error ->
        Logger.warning(
          "Failed to prime evaluation mode cache for tenant #{tenant_id}: #{inspect(error)}"
        )

        # Leave the entry absent rather than caching a guess
        invalidate_eval_mode_cache(tenant_id)
        :ok
    end
  end

  defp fetch_evaluation_mode(tenant_id) do
    # Check compilation status for this tenant
    case RoutingRules.get_compilation_status_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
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
    # Get record_execution from compiled module (no DB/cache lookup needed)
    record_execution =
      if function_exported?(module_name, :record_execution?, 0) do
        module_name.record_execution?()
      else
        # Fallback for modules compiled before this feature
        Map.get(get_compiler_options(tenant_id, version), "record_execution", true)
      end

    try do
      # Call the compiled module's evaluate function (measure time).
      # Modules compiled since the parity rework expose evaluate_cascade/1,
      # which interleaves request transformations between matches (like
      # interpreted cascade evaluation) and returns the transformed request —
      # re-applying transformations here would double-apply them.
      module_eval_start = System.monotonic_time(:microsecond)

      eval_result =
        if function_exported?(module_name, :evaluate_cascade, 1) do
          module_name.evaluate_cascade(request)
        else
          case module_name.evaluate(request) do
            nil -> nil
            rule_maps -> {:legacy, rule_maps}
          end
        end

      module_eval_time = System.monotonic_time(:microsecond) - module_eval_start

      case eval_result do
        nil ->
          # No rule matched
          evaluation_time = System.monotonic_time(:microsecond) - start_time

          log_evaluation_detailed(:compiled, tenant_id, start_time, 0, %{
            module_eval_us: module_eval_time,
            transform_us: 0,
            version: version
          })

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(request, %{
              compiled_rules_version: version,
              rule_evaluation_time_us: evaluation_time,
              rule_evaluation_mode: :compiled,
              record_execution: record_execution
            })

          {:ok, tracked_request, []}

        {:legacy, rule_maps} when is_list(rule_maps) ->
          # Older compiled module: returns matched rules without applying
          # transformations - apply them here via RoutingRuleTransformer
          transform_start = System.monotonic_time(:microsecond)
          applied_rules = Enum.map(rule_maps, &normalize_compiled_rule/1)
          transformed_request = apply_transformations(request, applied_rules)
          transform_time = System.monotonic_time(:microsecond) - transform_start

          evaluation_time = System.monotonic_time(:microsecond) - start_time

          log_evaluation_detailed(:compiled, tenant_id, start_time, length(rule_maps), %{
            module_eval_us: module_eval_time,
            transform_us: transform_time,
            version: version
          })

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(transformed_request, %{
              compiled_rules_version: version,
              rule_evaluation_time_us: evaluation_time,
              rule_evaluation_mode: :compiled,
              record_execution: record_execution
            })

          {:ok, tracked_request, applied_rules}

        {transformed_request, rule_maps} when is_list(rule_maps) ->
          # evaluate_cascade already applied request transformations
          applied_rules = Enum.map(rule_maps, &normalize_compiled_rule/1)
          evaluation_time = System.monotonic_time(:microsecond) - start_time

          log_evaluation_detailed(:compiled, tenant_id, start_time, length(rule_maps), %{
            module_eval_us: module_eval_time,
            transform_us: 0,
            version: version
          })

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
    # Get rules if not provided (measure time)
    rules_fetch_start = System.monotonic_time(:microsecond)
    rules = rules || get_tenant_rules(tenant_id)
    rules_fetch_time = System.monotonic_time(:microsecond) - rules_fetch_start

    # Evaluate rules with detailed timing
    match_start = System.monotonic_time(:microsecond)

    {transformed_request, applied_rules, match_time, transform_time} =
      apply_rules_with_cascade_timed(request, rules)

    total_match_time = System.monotonic_time(:microsecond) - match_start

    evaluation_time = System.monotonic_time(:microsecond) - start_time

    log_evaluation_detailed(:interpreted, tenant_id, start_time, length(applied_rules), %{
      rules_fetch_us: rules_fetch_time,
      rules_count: length(rules),
      match_us: match_time,
      transform_us: transform_time,
      total_match_us: total_match_time
    })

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

  # Apply rules with cascade support and timing information
  defp apply_rules_with_cascade_timed(request, rules) do
    # Sort rules by priority
    sorted_rules = Enum.sort_by(rules, & &1.priority)

    # Apply rules one by one, respecting continue parameter, tracking timing
    {result, match_time, transform_time} =
      Enum.reduce_while(sorted_rules, {{request, []}, 0, 0}, fn rule,
                                                                {{acc_request, acc_rules},
                                                                 acc_match, acc_transform} ->
        # Measure match time
        match_start = System.monotonic_time(:microsecond)
        matches = RoutingRuleMatcher.matches?(rule, acc_request)
        match_duration = System.monotonic_time(:microsecond) - match_start

        if matches do
          # Measure transformation time
          transform_start = System.monotonic_time(:microsecond)
          transformed = RoutingRuleTransformer.apply_request_transformations(acc_request, [rule])
          transform_duration = System.monotonic_time(:microsecond) - transform_start

          applied_rules = acc_rules ++ [rule]
          new_match_time = acc_match + match_duration
          new_transform_time = acc_transform + transform_duration

          # Check if we should continue or stop
          if rule.continue == false do
            # Stop processing - this is a terminal rule
            {:halt, {{transformed, applied_rules}, new_match_time, new_transform_time}}
          else
            # Continue to next rule with transformed request
            {:cont, {{transformed, applied_rules}, new_match_time, new_transform_time}}
          end
        else
          # Rule doesn't match, continue to next
          {:cont, {{acc_request, acc_rules}, acc_match + match_duration, acc_transform}}
        end
      end)

    {transformed, applied} = result
    {transformed, applied, match_time, transform_time}
  end

  # Apply transformations from multiple rules
  defp apply_transformations(request, rules) do
    # Use the RoutingRuleTransformer's apply_request_transformations function
    RoutingRuleTransformer.apply_request_transformations(request, rules)
  end

  # Normalize a compiled rule map to match the expected format for downstream processing
  # The compiled module returns maps like:
  # %{rule_id: "...", rule_name: "...", priority: 100, continue: false,
  #   request_transformations: [...], response_transformations: [...], metadata: %{}}
  defp normalize_compiled_rule(rule_map) when is_map(rule_map) do
    %{
      id: get_rule_field(rule_map, :rule_id),
      name: get_rule_field(rule_map, :rule_name),
      priority: get_rule_field(rule_map, :priority, 100),
      continue: get_rule_field(rule_map, :continue, false),
      request_transformations: get_rule_field(rule_map, :request_transformations, []),
      response_transformations: get_rule_field(rule_map, :response_transformations, []),
      metadata: get_rule_field(rule_map, :metadata, %{})
    }
  end

  defp normalize_compiled_rule(nil), do: nil

  # Helper to get field from map supporting both atom and string keys
  defp get_rule_field(map, atom_key, default \\ nil) do
    map[atom_key] || map[Atom.to_string(atom_key)] || default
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

  # Log evaluation metrics with detailed breakdown
  defp log_evaluation_detailed(mode, tenant_id, start_time, rules_matched, details) do
    duration = System.monotonic_time(:microsecond) - start_time

    # Base measurements
    measurements = %{
      duration: duration,
      rules_matched: rules_matched
    }

    # Add mode-specific detailed measurements
    measurements =
      case mode do
        :compiled ->
          measurements
          |> Map.put(:options_lookup_us, Map.get(details, :options_lookup_us, 0))
          |> Map.put(:module_eval_us, Map.get(details, :module_eval_us, 0))
          |> Map.put(:transform_us, Map.get(details, :transform_us, 0))

        :interpreted ->
          measurements
          |> Map.put(:rules_fetch_us, Map.get(details, :rules_fetch_us, 0))
          |> Map.put(:rules_count, Map.get(details, :rules_count, 0))
          |> Map.put(:match_us, Map.get(details, :match_us, 0))
          |> Map.put(:transform_us, Map.get(details, :transform_us, 0))
      end

    # Metadata
    metadata = %{tenant_id: tenant_id, mode: mode}
    metadata = if v = details[:version], do: Map.put(metadata, :version, v), else: metadata

    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :evaluate, mode],
      measurements,
      metadata
    )

    Logger.debug(
      "Rule evaluation (#{mode}) for tenant #{tenant_id}: #{rules_matched} rules matched in #{duration}μs"
    )
  end

  # Get compiler options for a specific version (cached)
  defp get_compiler_options(tenant_id, version) do
    cache_key = {tenant_id, :compiler_options, version}
    now = System.monotonic_time(:millisecond)

    # Check cache first
    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, {options, cached_at}}]
      when now - cached_at < @compiler_options_cache_ttl_ms ->
        # Cache hit
        options

      _ ->
        # Cache miss or expired - fetch and cache
        options = fetch_compiler_options(tenant_id, version)
        :ets.insert(:routing_rules_cache, {cache_key, {options, now}})
        options
    end
  end

  defp fetch_compiler_options(tenant_id, version) do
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
    # Also drop the derived `TenantFlags.has_active_interception` cache.
    # The streaming dispatcher uses it to pin tenants with active rules
    # to the legacy parse-reserialize path; without this invalidate the
    # pin outlives the rule that triggered it.
    _ = TenantFlags.invalidate(tenant_id)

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
