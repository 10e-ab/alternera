defmodule ReactiveProxy.RoutingRules.RuleEvaluator do
  @moduledoc """
  Evaluates routing rules using either compiled modules or interpreted rules.
  Provides seamless fallback and version selection support.
  """

  require Logger

  alias ReactiveProxy.Proxy.{RoutingRuleMatcher, RoutingRuleTransformer}
  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.{Overrides, RulesCompiler, Runtime, Storage}

  # Evaluation-mode cache timings.
  #
  # `@eval_mode_ttl_ms` is a *revalidation trigger*, not a request-path cost:
  # once an entry passes it the stale mode is served immediately and the
  # compilation-status read happens in the background. It therefore bounds
  # how long a second instance can keep using the pre-activation mode
  # (invalidation is a node-local `:ets.delete`, so on a multi-instance
  # deployment this expiry is the only thing that notices a peer's
  # activation), without that bound being paid by a request. NB: it bounds
  # the mode only — the `:host_has_rules` gate derived from it is dropped
  # explicitly whenever a refresh changes the mode (see `store_mode/4`).
  #
  # `@eval_mode_max_stale_ms` is the ceiling on that: an entry this old means
  # the tenant has been idle long enough that the value is not worth vouching
  # for, so the caller pays for a synchronous read. If that read FAILS the
  # stale mode is still served — a confirmed-but-old answer beats a guess.
  #
  # `@eval_mode_error_retry_ms` is the negative-cache window. A failed read
  # (DB down) is never stored as a mode, but it must not be retried on every
  # request either — the old code bounded a DB blip to one read per TTL, and
  # one read per request against a pool that is already failing is a
  # thundering herd. Within this window no request or refresh touches the DB
  # for the tenant; a stale mode keeps serving if there is one.
  @eval_mode_ttl_ms 300_000
  @eval_mode_max_stale_ms 900_000
  @eval_mode_error_retry_ms 5_000

  # A refresh that never released its slot (task brutally killed, node under
  # memory pressure) must not wedge the tenant on stale reads until
  # `@eval_mode_max_stale_ms`. Past this the slot is stealable.
  @eval_mode_refresh_lock_ms 30_000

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

  The result is cached per node in `:routing_rules_cache`. The cache is
  **stale-while-revalidate**: an expired entry is served as-is and the
  compilation-status read that rebuilds it runs in a background task, so
  after the first request for a tenant no request pays for that read. See
  `@eval_mode_ttl_ms` for what the expiry does still bound,
  `@eval_mode_max_stale_ms` for the point at which a caller does pay, and
  `@eval_mode_error_retry_ms` for how a failing DB is kept off the request
  path.

  When `rule_version_override` is provided:
    - nil: use tenant default (cached)
    - 0: force interpreted mode
    - N (positive integer): use specific compiled version
  """
  def get_evaluation_mode(tenant_id, rule_version_override \\ nil)

  def get_evaluation_mode(tenant_id, nil) do
    cache_key = {tenant_id, :eval_mode}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, {mode, cached_at} = entry}] ->
        age = now - cached_at

        cond do
          age < @eval_mode_ttl_ms ->
            mode

          age < @eval_mode_max_stale_ms ->
            # Serve the stale mode and rebuild off the request path. `entry` is
            # handed to the refresher so it can tell whether its write is still
            # the newest one by the time the DB answers.
            schedule_eval_mode_refresh(tenant_id, cache_key, entry, now)
            mode

          true ->
            # Too old to vouch for — pay for a read, but fall back to the
            # stale mode (not a guess) if the read fails.
            sync_fetch_evaluation_mode(tenant_id, cache_key, now, mode)
        end

      _ ->
        sync_fetch_evaluation_mode(tenant_id, cache_key, now, :interpreted)
    end
  end

  def get_evaluation_mode(_tenant_id, 0), do: :interpreted

  # Per-user version pin. Never cached — the pin is already an explicit choice,
  # and `Code.ensure_loaded/1` is a code-server lookup, not a DB read. A load
  # failure here is a real answer for this request (interpreted), whatever
  # its cause; nothing is stored.
  def get_evaluation_mode(tenant_id, version) when is_integer(version) and version > 0 do
    case resolve_compiled_mode(tenant_id, version) do
      {:ok, mode} -> mode
      :error -> :interpreted
    end
  end

  @doc """
  Invalidates the cached evaluation mode and compiler options for a tenant.
  Call this when compilation status changes.
  """
  def invalidate_eval_mode_cache(tenant_id) do
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode})

    # Drop any in-flight refresh's slot and any negative-cache window too. The
    # task itself is harmless — it checks the entry it set out to replace
    # before writing (`commit_refresh/4`) and will find it gone — but leaving
    # the slot behind would block the next request from starting a refresh of
    # the entry we just invalidated, and a retry window left over from a DB
    # blip must not delay an explicit activation.
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode_refreshing})
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode_retry_after})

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

  # Read the compilation status now and cache it. `fallback` is what to answer
  # when the read cannot happen or fails: the stale mode when there is one
  # (a confirmed-but-old answer), `:interpreted` when there is nothing.
  #
  # Only a *successful* read is cached as a mode. A failure opens a short
  # negative-cache window (`@eval_mode_error_retry_ms`) during which nobody
  # re-reads, so a DB outage costs one failed read per window per tenant
  # rather than one per request — and never pins the tenant to a guess for a
  # full TTL, which is what the old unconditional insert did.
  defp sync_fetch_evaluation_mode(tenant_id, cache_key, now, fallback) do
    if in_error_retry_window?(tenant_id, now) do
      fallback
    else
      case fetch_evaluation_mode(tenant_id) do
        {:ok, mode} ->
          store_mode(tenant_id, cache_key, mode, now)
          mode

        :error ->
          open_error_retry_window(tenant_id, now)
          fallback
      end
    end
  end

  # Rebuild an expired entry in the background so the request that noticed the
  # expiry does not pay for the read.
  defp schedule_eval_mode_refresh(tenant_id, cache_key, expected_entry, now) do
    lock_key = {tenant_id, :eval_mode_refreshing}

    if not in_error_retry_window?(tenant_id, now) and claim_refresh_slot(lock_key, now) do
      start_refresh_task(tenant_id, cache_key, expected_entry, lock_key, now)
    end

    :ok
  end

  defp start_refresh_task(tenant_id, cache_key, expected_entry, lock_key, now) do
    start =
      try do
        Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fn ->
          try do
            run_eval_mode_refresh(tenant_id, cache_key, expected_entry)
          after
            :ets.delete(:routing_rules_cache, lock_key)
          end
        end)
      catch
        # `start_child/2` is a GenServer.call; a supervisor that is not
        # registered (mid-restart) EXITS rather than returning an error tuple.
        # A cache refresh must never take a request down with it.
        :exit, reason -> {:error, {:exit, reason}}
      end

    case start do
      {:ok, _pid} ->
        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :eval_mode, :refresh_scheduled],
          %{age: now - elem(expected_entry, 1)},
          %{tenant_id: tenant_id}
        )

      {:error, reason} ->
        # Release the slot so the next request can try again instead of
        # serving stale until the lock times out.
        :ets.delete(:routing_rules_cache, lock_key)

        Logger.warning(
          "Failed to start evaluation mode refresh for tenant #{tenant_id}: #{inspect(reason)}"
        )

        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :eval_mode, :refresh_failed],
          %{count: 1},
          %{tenant_id: tenant_id, reason: :start_failed}
        )
    end

    :ok
  end

  # Single-flight guard. Under load every concurrent request sees the same
  # expired entry; exactly one of them should turn that into a DB read.
  #
  # Probe with a read first: `:routing_rules_cache` is read-concurrent with no
  # write concurrency, so a failing `insert_new` on a held slot would still
  # take the table-wide write lock — on every request, for the whole refresh
  # window, stalling the rules/regex lookups that share the table.
  defp claim_refresh_slot(lock_key, now) do
    case :ets.lookup(:routing_rules_cache, lock_key) do
      [] ->
        # `insert_new` still arbitrates racers on the absent case.
        :ets.insert_new(:routing_rules_cache, {lock_key, now})

      [{^lock_key, started_at}] when now - started_at > @eval_mode_refresh_lock_ms ->
        # Previous holder died without releasing. Two racers can both steal
        # here; a duplicate refresh is idempotent, a wedged tenant is not.
        :ets.insert(:routing_rules_cache, {lock_key, now})
        true

      _ ->
        false
    end
  end

  defp run_eval_mode_refresh(tenant_id, cache_key, expected_entry) do
    case fetch_evaluation_mode(tenant_id) do
      {:ok, mode} ->
        committed =
          commit_refresh(
            tenant_id,
            cache_key,
            expected_entry,
            mode,
            System.monotonic_time(:millisecond)
          )

        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :eval_mode, :refreshed],
          %{committed: if(committed, do: 1, else: 0)},
          %{tenant_id: tenant_id, mode: mode}
        )

      :error ->
        # Already logged by fetch_evaluation_mode/1. Leaving the stale entry in
        # place is deliberate: it keeps serving. The retry window keeps the
        # next requests from spawning a refresh each until the DB is back.
        open_error_retry_window(tenant_id, System.monotonic_time(:millisecond))

        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :eval_mode, :refresh_failed],
          %{count: 1},
          %{tenant_id: tenant_id, reason: :fetch_failed}
        )
    end

    :ok
  end

  # Write the refreshed mode only if the entry we set out to refresh is still
  # the one in the table.
  #
  # An `invalidate_eval_mode_cache/1` (or the prime that follows it) landing
  # while this task was in the DB produced a value that is newer than ours by
  # construction, and it must win — otherwise a refresh started before an
  # activation would resurrect the pre-activation mode and pin it for another
  # full TTL, which is precisely the staleness this cache is supposed to bound.
  defp commit_refresh(tenant_id, cache_key, expected_entry, mode, now) do
    case :ets.lookup(:routing_rules_cache, cache_key) do
      [{^cache_key, ^expected_entry}] ->
        store_mode(tenant_id, cache_key, mode, now)
        true

      _ ->
        false
    end
  end

  # The one place a confirmed mode is written. If the mode CHANGED, the
  # per-host "does any rule match this host" verdicts were computed from the
  # old mode (in compiled mode they are the old module's answer) and have no
  # TTL of their own — drop them, or `RoutingRuleEngine.apply_rules/2` keeps
  # skipping rule evaluation for hosts the new version has rules for.
  defp store_mode(tenant_id, cache_key, mode, now) do
    previous =
      case :ets.lookup(:routing_rules_cache, cache_key) do
        [{^cache_key, {prev, _}}] -> prev
        _ -> :none
      end

    :ets.insert(:routing_rules_cache, {cache_key, {mode, now}})
    :ets.delete(:routing_rules_cache, {tenant_id, :eval_mode_retry_after})

    if previous != :none and previous != mode do
      invalidate_host_rules_cache(tenant_id)
    end

    :ok
  end

  defp in_error_retry_window?(tenant_id, now) do
    case :ets.lookup(:routing_rules_cache, {tenant_id, :eval_mode_retry_after}) do
      [{_, retry_after}] -> now < retry_after
      [] -> false
    end
  end

  defp open_error_retry_window(tenant_id, now) do
    :ets.insert(
      :routing_rules_cache,
      {{tenant_id, :eval_mode_retry_after}, now + @eval_mode_error_retry_ms}
    )
  end

  # Returns `{:ok, mode}` on a definitive answer, `:error` when the
  # compilation status (or the bytecode an active version needs) could not be
  # read at all.
  #
  # The distinction matters: only `{:ok, _}` is cached. Collapsing a failed
  # read into `:interpreted` (as this used to) cached a guess, silently
  # dropping a tenant off its compiled rules for the whole TTL.
  defp fetch_evaluation_mode(tenant_id) do
    # Check compilation status for this tenant
    case RoutingRules.get_compilation_status_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [%{active_version: nil} | _]} ->
        # User explicitly selected "None (Use Interpreted)"
        {:ok, :interpreted}

      {:ok, [%{active_version: version} | _]} when is_integer(version) ->
        resolve_compiled_mode(tenant_id, version)

      {:ok, []} ->
        # Tenant has never compiled — interpreted, and that is a real answer.
        {:ok, :interpreted}

      {:error, error} ->
        Logger.error(
          "Failed to read compilation status for tenant #{tenant_id}: #{inspect(error)}"
        )

        :error

      {:ok, other} ->
        # Row present but not a shape we recognise. Interpreted is the correct
        # answer (there is no version to run) and it IS an answer, so cache it —
        # but it should never happen, so say so.
        Logger.warning(
          "Unexpected compilation status shape for tenant #{tenant_id}: #{inspect(other)}"
        )

        {:ok, :interpreted}

      other ->
        Logger.error(
          "Unexpected compilation status result for tenant #{tenant_id}: #{inspect(other)}"
        )

        :error
    end
  end

  # Resolve an active version to a loaded module, loading it from the DB if it
  # is not in the code server yet.
  #
  # Two failure classes, and they must not be conflated:
  #   * the module is genuinely unusable — no row for that version
  #     (`:not_found`) or bytecode the VM refuses to load. `{:ok, :interpreted}`:
  #     a real, cacheable answer.
  #   * the bytecode could not be READ — a DB/pool error while fetching it.
  #     `:error`: not an answer, never cached, so a blip during the first
  #     request after an activation cannot pin the tenant to interpreted.
  # `Runtime.load_module/2` already logs both.
  defp resolve_compiled_mode(tenant_id, version) do
    module_name = RulesCompiler.module_name_for_tenant(tenant_id, version)

    case Code.ensure_loaded(module_name) do
      {:module, ^module_name} ->
        {:ok, {:compiled, module_name, version}}

      {:error, _} ->
        case Runtime.load_module(tenant_id, version) do
          :ok ->
            {:ok, {:compiled, module_name, version}}

          {:error, reason} ->
            if unusable_module_reason?(reason) do
              Logger.warning(
                "Compiled module for tenant #{tenant_id} version #{version} is unusable " <>
                  "(#{inspect(reason)}); evaluating interpreted"
              )

              {:ok, :interpreted}
            else
              :error
            end
        end
    end
  end

  # `:not_found` is Storage.get_bytecode's "no such row"; the rest are what
  # `:code.load_binary/3` returns for bytecode it will not load. Anything
  # else (an `Ash.Error`, a `DBConnection.ConnectionError`, …) is a read
  # failure.
  defp unusable_module_reason?(:not_found), do: true
  defp unusable_module_reason?(:badfile), do: true
  defp unusable_module_reason?(:not_purged), do: true
  defp unusable_module_reason?(:on_load_failure), do: true
  defp unusable_module_reason?(:sticky_directory), do: true
  defp unusable_module_reason?(_), do: false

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
              record_execution: record_execution,
              rule_overrides: %{}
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
              record_execution: record_execution,
              rule_overrides: Overrides.effective(applied_rules)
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
              record_execution: record_execution,
              rule_overrides: Overrides.effective(applied_rules)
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

    # Add tracking data to transformed request. `rule_overrides` is the
    # licence-gated merge of the matched rules' configuration overrides
    # (`Overrides.effective/1`), which the forwarders apply per request.
    tracked_request =
      Map.merge(transformed_request, %{
        compiled_rules_version: nil,
        rule_evaluation_time_us: evaluation_time,
        rule_evaluation_mode: :interpreted,
        # Always record for interpreted mode
        record_execution: true,
        rule_overrides: Overrides.effective(applied_rules)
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
  #   request_transformations: [...], response_transformations: [...],
  #   metadata: %{}, overrides: %{}}
  # `overrides` is the rule's configuration overrides, parsed at compile
  # time by `RulesCompiler`; a module compiled before the field existed has
  # none and its rules contribute no overrides until the tenant recompiles.
  #
  # `body_conditions` says whether the rule reads the request body. A module
  # compiled before the payload carried it has no answer, and the key is
  # left out rather than guessed (`RoutingRules.BodyMatch.body_conditions?/1`).
  defp normalize_compiled_rule(rule_map) when is_map(rule_map) do
    normalized = %{
      id: get_rule_field(rule_map, :rule_id),
      name: get_rule_field(rule_map, :rule_name),
      priority: get_rule_field(rule_map, :priority, 100),
      continue: get_rule_field(rule_map, :continue, false),
      request_transformations: get_rule_field(rule_map, :request_transformations, []),
      response_transformations: get_rule_field(rule_map, :response_transformations, []),
      metadata: get_rule_field(rule_map, :metadata, %{}),
      overrides: get_rule_field(rule_map, :overrides, %{})
    }

    case Map.fetch(rule_map, :body_conditions) do
      {:ok, body_conditions} -> Map.put(normalized, :body_conditions, body_conditions)
      :error -> normalized
    end
  end

  defp normalize_compiled_rule(nil), do: nil

  # Helper to get field from map supporting both atom and string keys
  defp get_rule_field(map, atom_key, default \\ nil) do
    map[atom_key] || map[Atom.to_string(atom_key)] || default
  end

  # Get tenant rules from database
  defp get_tenant_rules(tenant_id) do
    case fetch_tenant_rules(tenant_id) do
      {:ok, rules} -> rules
      :error -> []
    end
  end

  # `{:ok, rules}` or `:error` — callers that CACHE a verdict derived from the
  # rules need to know the difference between "no rules" and "could not read".
  defp fetch_tenant_rules(tenant_id) do
    case RoutingRules.list_enabled_rules_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rules} ->
        {:ok, rules}

      {:error, error} ->
        Logger.error("Failed to read routing rules for tenant #{tenant_id}: #{inspect(error)}")
        :error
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
            {:ok, module_name.has_rules_for_host?(host)}
          else
            # Fallback to interpreted check if function not available
            check_rules_for_host_interpreted(tenant_id, host)
          end

        :interpreted ->
          check_rules_for_host_interpreted(tenant_id, host)
      end

    case result do
      {:ok, true} ->
        :ets.insert(:routing_rules_cache, {cache_key, true})
        :has_rules

      {:ok, false} ->
        :ets.insert(:routing_rules_cache, {cache_key, false})
        :no_rules

      :error ->
        # The rules could not be read. This entry has no TTL — caching a
        # `false` here would skip every rule for this host until the next
        # rule edit. Answer for this request only; the next one retries.
        :no_rules
    end
  end

  # Check if any rule's host_pattern matches using interpreted rules
  defp check_rules_for_host_interpreted(tenant_id, host) do
    with {:ok, rules} <- fetch_tenant_rules(tenant_id) do
      {:ok,
       Enum.any?(rules, fn rule ->
         pattern = rule.host_pattern || rule[:host_pattern]
         pattern && RoutingRuleMatcher.host_pattern_matches?(pattern, host)
       end)}
    end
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
