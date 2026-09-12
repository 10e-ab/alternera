defmodule ReactiveProxy.Proxy.RoutingRuleEngine do
  @moduledoc """
  GenServer that processes routing rules for incoming proxy requests.
  Manages rule evaluation, caching, and transformation application.
  """

  use GenServer
  require Logger

  alias Ecto.Adapters.SQL.Sandbox
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.RecordingRetry
  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.Proxy.RoutingRuleTransformer
  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.RoutingRules.Overrides
  alias ReactiveProxy.RoutingRules.RuleEvaluator
  alias ReactiveProxy.TrafficRepo

  # Cache TTL: 10 minutes by default, configurable via environment variable
  @cache_ttl_ms System.get_env("ROUTING_RULES_CACHE_TTL_MS", "600000") |> String.to_integer()

  # Maximum number of pending request rules to store (prevents unbounded memory growth)
  # Default: 50,000 entries. At ~5KB per entry, this caps memory at ~250MB
  @max_request_rules System.get_env("ROUTING_RULES_MAX_PENDING", "50000") |> String.to_integer()

  # Admission control: limit concurrent requests through the routing engine
  # This provides backpressure to prevent overwhelming downstream HTTP/2 pools
  # Default: 500 concurrent requests (conservative to reduce stream contention)
  @max_concurrent_routing System.get_env("ROUTING_MAX_CONCURRENT", "500") |> String.to_integer()

  # ETS table for admission control counter (used for monitoring)
  @admission_control_table :routing_admission_control

  # Warning threshold: log when approaching the limit (80%)
  @request_rules_warning_threshold trunc(@max_request_rules * 0.8)

  # ETS table for request_rules storage (concurrent read/write)
  @request_rules_table :routing_request_rules_ets

  # Default server name
  @default_server __MODULE__

  # Process dictionary key for test isolation
  @pdict_server_key :routing_rule_engine_server

  # Client API

  @doc """
  Returns the current server name for this process.
  Uses process dictionary for test isolation, falls back to default singleton.
  """
  def server_name do
    Process.get(@pdict_server_key, @default_server)
  end

  @doc """
  Starts a test-specific instance of the RoutingRuleEngine.

  This creates an isolated GenServer instance for async tests, using the shared
  ETS tables (which use tenant-scoped keys) but with its own server name and state.

  The caller's process dictionary is updated to use this instance for all
  subsequent calls to server_name/0.

  ## Example

      setup do
        {:ok, pid} = RoutingRuleEngine.start_test_instance(self())
        on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
        :ok
      end
  """
  def start_test_instance(test_pid) when is_pid(test_pid) do
    # Generate unique server name for this test
    unique_id = :erlang.phash2({test_pid, System.monotonic_time()})
    server_name = :"routing_rule_engine_test_#{unique_id}"

    # Store server name in calling process's dictionary
    Process.put(@pdict_server_key, server_name)

    # Start the test instance with test-specific options
    result =
      GenServer.start_link(__MODULE__, [test_mode: true, test_pid: test_pid], name: server_name)

    # After GenServer starts, allow it to access the test's sandbox
    case result do
      {:ok, gen_server_pid} ->
        try do
          Sandbox.allow(ReactiveProxy.Repo, test_pid, gen_server_pid)
          Sandbox.allow(ReactiveProxy.TrafficRepo, test_pid, gen_server_pid)
        rescue
          _ -> :ok
        end

      _ ->
        :ok
    end

    result
  end

  @doc """
  Starts the routing rule engine.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Applies routing rules to a request for a given tenant.
  Returns {:ok, transformed_request} or {:ok, original_request} if no rules apply.

  OPTIMIZED: Rule evaluation is done directly when under admission control limit.
  When at capacity, falls back to GenServer serialization for backpressure.

  Fast path: checks if any rule's host_pattern matches this host before evaluating.
  This avoids rule evaluation for hosts that don't match any rule's host_pattern.
  """
  def apply_rules(request, tenant_id, opts \\ []) do
    host = request[:host]
    start_time = System.monotonic_time(:microsecond)

    # Fast path: check if ANY rule has a host_pattern that matches this host
    # This is checked directly via ETS (concurrent read)
    case RuleEvaluator.has_rules_for_host?(tenant_id, host) do
      :no_rules ->
        # Fast path: no rule's host_pattern matches - skip evaluation entirely
        evaluation_time = System.monotonic_time(:microsecond) - start_time

        tracked_request =
          Map.merge(request, %{
            compiled_rules_version: nil,
            rule_evaluation_time_us: evaluation_time,
            rule_evaluation_mode: :no_host_rules,
            record_execution: true
          })

        {:ok, tracked_request, []}

      _has_rules_or_not_cached ->
        # There are rules for this host - evaluate directly
        # HTTP/2 pools have their own backpressure (queue wait, retry logic)
        # so we don't need admission control here
        do_apply_rules_direct(request, tenant_id, start_time, opts)
    end
  end

  @doc """
  Applies routing rules and returns an explicit `ForwardingDecision` per
  contract `specs/021-implement-a-byte/contracts/internal-modules.md` §
  RuleEngine. Used by the byte-faithful forwarding path (FR-013) to detect
  whether rules left the request untouched.

  Returns one of:
    - `{:unchanged, tracked_request, applied_rules}` — no rules matched or
      rules were read-only. `tracked_request` carries the engine's
      bookkeeping (`:rule_evaluation_mode`, `:rule_evaluation_time_us`,
      `:compiled_rules_version`, `:record_execution`) even when no rule
      mutation happened, so the recorder can still surface "engine ran in
      mode X". `applied_rules` is `[]` in this case.
    - `{:transformed, transformed_request, applied_rules}` — rules
      mutated the request. `applied_rules` is the list of rules that
      fired (used by the recorder to populate `applied_rule_ids`).
    - `{:mock, mock_response}` — a mock rule fired.
  """
  @spec apply_with_decision(map, term, keyword()) ::
          {:unchanged, map, [map]} | {:transformed, map, [map]} | {:mock, term}
  def apply_with_decision(request, tenant_id, opts \\ []) do
    case apply_rules(request, tenant_id, opts) do
      {:ok, %{mock_response: mock} = _transformed, _applied} when not is_nil(mock) ->
        {:mock, mock}

      {:ok, transformed, applied_rules}
      when applied_rules == [] ->
        {:unchanged, transformed, []}

      {:ok, transformed, applied_rules} ->
        if transformed_equivalent?(transformed, request) do
          {:unchanged, transformed, applied_rules}
        else
          {:transformed, transformed, applied_rules}
        end
    end
  end

  # The engine annotates `transformed` with bookkeeping fields
  # (`:rule_evaluation_mode`, `:rule_evaluation_time_us`, etc.) that the
  # original `request` doesn't have, so `transformed == request` is
  # almost never true even when no semantically-meaningful change
  # happened. Compare only the fields the wire form is derived from.
  @rule_meta_fields [
    :compiled_rules_version,
    :rule_evaluation_time_us,
    :rule_evaluation_mode,
    :record_execution,
    :routing_rules_applied,
    :matching_rules,
    :rule_overrides
  ]

  defp transformed_equivalent?(transformed, request) do
    Map.drop(transformed, @rule_meta_fields) == Map.drop(request, @rule_meta_fields)
  end

  # NOTE: Admission control functions were removed as HTTP/2 pools
  # have their own backpressure (queue wait, retry logic).
  # The ETS table setup is kept for monitoring via get_admission_stats/0.

  @doc """
  Gets the current admission control state.
  """
  def get_admission_stats do
    case :ets.lookup(@admission_control_table, :counter) do
      [{:counter, atomics_ref}] ->
        current = :atomics.get(atomics_ref, 1)

        %{
          current_concurrent: current,
          max_concurrent: @max_concurrent_routing,
          utilization: Float.round(current / @max_concurrent_routing * 100, 1)
        }

      [] ->
        %{current_concurrent: 0, max_concurrent: @max_concurrent_routing, utilization: 0.0}
    end
  end

  # Direct rule evaluation without GenServer serialization
  # This is the hot path - must be fast and concurrent
  defp do_apply_rules_direct(request, tenant_id, start_time, opts) do
    metadata = %{
      tenant_id: tenant_id,
      request_method: request[:method],
      request_host: request[:host]
    }

    # Emit telemetry start event
    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :apply, :start],
      %{system_time: System.system_time()},
      metadata
    )

    # Only the interpreted path consumes this rule list — compiled evaluation
    # matches against rules baked into the module. Resolving the mode first
    # (an ETS read) lets compiled requests skip the fetch entirely, including
    # the DB read + compile_rule/1 pass on a cache miss.
    rules =
      if interpreted?(tenant_id, opts) do
        cache_start = System.monotonic_time(:microsecond)
        {rules, cache_hit?} = get_tenant_rules_direct(tenant_id)
        cache_duration = System.monotonic_time(:microsecond) - cache_start

        # Emit cache telemetry
        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :cache, if(cache_hit?, do: :hit, else: :miss)],
          %{duration: cache_duration, rules_count: length(rules)},
          metadata
        )

        # Update cache stats via cast (non-blocking)
        GenServer.cast(server_name(), {:update_cache_stats, cache_hit?})

        rules
      end

    # Find matching rules and apply transformations
    case process_request_direct(request, rules, tenant_id, start_time, opts) do
      {:ok, transformed_request, applied_rules} ->
        # Calculate total duration
        total_duration = System.monotonic_time(:microsecond) - start_time

        # Emit telemetry stop event
        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :apply, :stop],
          %{
            duration: total_duration,
            rules_matched: length(applied_rules),
            transformed: request != transformed_request
          },
          Map.put(metadata, :rule_ids, Enum.map(applied_rules, & &1.id))
        )

        # Store applied rules for response transformation (direct ETS write)
        if applied_rules != [] do
          request_id = request[:request_id] || generate_request_id()
          timestamp = System.system_time(:millisecond)
          :ets.insert(@request_rules_table, {request_id, applied_rules, timestamp})
        end

        # Update stats via cast (non-blocking)
        GenServer.cast(server_name(), {:update_request_stats, applied_rules != []})

        {:ok, transformed_request, applied_rules}
    end
  end

  # Whether this request will be evaluated by the interpreted matcher, and so
  # actually needs the tenant's rule list. Mode resolution is a cached ETS
  # read; RuleEvaluator.evaluate/4 resolves it again (another cached read) and
  # remains the authority — a mode change racing between the two calls only
  # means an unnecessary fetch or a nil list, and evaluate_interpreted/4 falls
  # back to loading the rules itself when handed nil.
  defp interpreted?(tenant_id, opts) do
    RuleEvaluator.get_evaluation_mode(tenant_id, Keyword.get(opts, :rule_version_override)) ==
      :interpreted
  end

  # Get rules directly from ETS cache without GenServer
  # Returns {rules, cache_hit?}
  defp get_tenant_rules_direct(tenant_id) do
    case :ets.lookup(:routing_rules_cache, {tenant_id, :rules}) do
      [{{^tenant_id, :rules}, rules}] ->
        # Cache hit
        {rules, true}

      [] ->
        # Cache miss - fetch and cache rules
        # Use GenServer cast to avoid blocking, but do the fetch inline for this request
        rules = fetch_rules_inline(tenant_id)
        # Cache for future requests (this is safe - duplicate inserts just overwrite)
        compiled_rules = Enum.map(rules, &compile_rule/1)
        :ets.insert(:routing_rules_cache, {{tenant_id, :rules}, compiled_rules})
        {compiled_rules, false}
    end
  end

  # Fetch rules inline (called on cache miss)
  defp fetch_rules_inline(tenant_id) do
    case RoutingRules.list_enabled_rules_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rules} ->
        rules

      {:error, error} ->
        Logger.error("Failed to fetch routing rules for tenant #{tenant_id}: #{inspect(error)}")
        []

      rules when is_list(rules) ->
        rules
    end
  end

  # Process request directly (same logic as do_apply_rules but without state)
  defp process_request_direct(request, rules, tenant_id, start_time, opts) do
    case RuleEvaluator.evaluate(request, tenant_id, rules, opts) do
      {:ok, evaluated_request, applied_rules} ->
        execution_time_us = System.monotonic_time(:microsecond) - start_time

        # What the request actually cost: the whole engine window (host check,
        # rule-list lookup when interpreted, mode resolution, evaluation), not
        # just the evaluation RuleEvaluator timed. This is what the monitor
        # shows per exchange, so it must be the total.
        transformed_request =
          Map.put(evaluated_request, :rule_evaluation_time_us, execution_time_us)

        evaluation_time_us = evaluated_request[:rule_evaluation_time_us]
        evaluation_mode = evaluated_request[:rule_evaluation_mode]
        override_contributions = Overrides.contributions(applied_rules)

        # One licence check per request, and none when no rule carries an override.
        overrides_licensed? =
          Enum.any?(override_contributions, fn {carried, _} -> carried != %{} end) and
            Overrides.licensed?()

        applied_rules_with_execution =
          Enum.with_index(applied_rules, fn rule, index ->
            transformations_applied =
              %{
                transformations: rule.request_transformations || [],
                cascaded: length(applied_rules) > 1,
                rule_order: index,
                # Per-request context, repeated on each row of a cascade.
                # Previously execution_time_us was the total DIVIDED by the
                # number of matched rules, which matched no real quantity.
                engine_time_us: execution_time_us,
                evaluation_time_us: evaluation_time_us,
                evaluation_mode: evaluation_mode,
                compiled_rules_version: transformed_request[:compiled_rules_version]
              }
              |> put_overrides_execution_data(
                Enum.at(override_contributions, index),
                overrides_licensed?
              )

            execution_data = %{
              routing_rule_id: rule.id,
              tenant_id: tenant_id,
              request_id: request[:request_id],
              method: request[:method],
              original_url: build_url(request),
              transformed_url: build_url(transformed_request),
              conditions_matched: true,
              transformations_applied: transformations_applied,
              execution_time_us: execution_time_us,
              success: true
            }

            Map.put(rule, :execution_data, execution_data)
          end)

        {:ok, transformed_request, applied_rules_with_execution}
    end
  end

  @doc """
  Applies response transformations based on previously matched rules.

  Uses ETS for direct lookup - no GenServer serialization.
  """
  def apply_response_transformations(response, request_id, tenant_id) do
    case :ets.lookup(@request_rules_table, request_id) do
      [] ->
        # No rules were applied to this request
        {:ok, response}

      [{^request_id, applied_rules, _timestamp}] ->
        start_time = System.monotonic_time(:microsecond)

        # Apply response transformations from the matched rules
        transformed_response =
          RoutingRuleTransformer.apply_response_transformations(
            response,
            applied_rules
          )

        # Calculate execution time
        execution_time_us = System.monotonic_time(:microsecond) - start_time

        # Emit telemetry for response transformation
        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :response_transform],
          %{
            duration: execution_time_us,
            transformations_count:
              Enum.sum(
                Enum.map(applied_rules, fn r ->
                  length(r.response_transformations || [])
                end)
              ),
            transformed: response != transformed_response
          },
          %{
            tenant_id: tenant_id,
            request_id: request_id,
            rule_ids: Enum.map(applied_rules, & &1.id)
          }
        )

        # Log response transformations asynchronously
        Task.start(fn ->
          Enum.each(applied_rules, fn rule ->
            if rule.response_transformations && rule.response_transformations != [] do
              Logger.debug(
                "Applied response transformations for rule #{rule.name} (#{rule.id}), " <>
                  "request_id: #{request_id}, transformations: #{inspect(rule.response_transformations)}, " <>
                  "execution_time: #{execution_time_us}µs"
              )
            end
          end)
        end)

        # Clean up stored rules for this request
        :ets.delete(@request_rules_table, request_id)

        {:ok, transformed_response}
    end
  end

  @doc """
  Clears the cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all) do
    GenServer.cast(server_name(), {:clear_cache, tenant_id})
  end

  @doc """
  Gets statistics about rule processing.
  """
  def get_stats do
    GenServer.call(server_name(), :get_stats)
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    test_mode = Keyword.get(opts, :test_mode, false)

    # In test mode, ETS tables are shared from the main instance
    # Only create them for the main (non-test) instance
    unless test_mode do
      # Create ETS table for request_rules storage (concurrent read/write)
      # This allows apply_response_transformations to bypass GenServer
      :ets.new(@request_rules_table, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

      # Create ETS table for admission control using atomics
      # This provides lock-free concurrent counting for rate limiting
      :ets.new(@admission_control_table, [
        :set,
        :public,
        :named_table
      ])

      # Initialize atomic counter for concurrent request tracking
      # Using :atomics for lock-free, O(1) increment/decrement
      atomics_ref = :atomics.new(1, signed: true)
      :ets.insert(@admission_control_table, {:counter, atomics_ref})
    end

    state = %{
      stats: %{
        requests_processed: 0,
        rules_applied: 0,
        cache_hits: 0,
        cache_misses: 0,
        errors: 0,
        # Track evictions due to size limit
        evictions: 0,
        # Track peak request_rules size
        peak_request_rules_size: 0,
        # Track admission control rejections
        admission_rejections: 0
      },
      # Track cache age per tenant
      cache_timestamps: %{},
      # Track test mode for conditional behavior
      test_mode: test_mode
    }

    # In test mode, skip PubSub subscription and cleanup scheduling
    unless test_mode do
      # Subscribe to routing rule changes for cache invalidation
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "routing_rules:changes")

      # Schedule periodic cleanup every 5 minutes
      schedule_cleanup()

      Logger.info(
        "RoutingRuleEngine started with cache TTL: #{@cache_ttl_ms}ms, " <>
          "max pending rules: #{@max_request_rules}, max concurrent: #{@max_concurrent_routing}"
      )
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:apply_rules, request, tenant_id}, _from, state) do
    # Note: host no-match cache is now checked BEFORE calling GenServer (in apply_rules/2)
    # This handle_call is only reached when we need to actually evaluate rules
    start_time = System.monotonic_time(:microsecond)
    host = request[:host]
    do_apply_rules(request, tenant_id, host, start_time, state)
  end

  # Note: apply_response_transformations now uses ETS directly (no GenServer call needed)

  @impl true
  def handle_call(:get_stats, _from, state) do
    # Include ETS table size in stats
    ets_size = :ets.info(@request_rules_table, :size)
    stats_with_ets = Map.put(state.stats, :request_rules_size, ets_size)
    {:reply, stats_with_ets, state}
  end

  @impl true
  def handle_cast({:clear_cache, tenant_id}, state) do
    new_state =
      if tenant_id == :all do
        RoutingRules.clear_cache()
        %{state | cache_timestamps: %{}}
      else
        RoutingRules.clear_cache(tenant_id)
        %{state | cache_timestamps: Map.delete(state.cache_timestamps, tenant_id)}
      end

    {:noreply, new_state}
  end

  # Non-blocking stats update for cache hits/misses
  @impl true
  def handle_cast({:update_cache_stats, cache_hit?}, state) do
    new_state = update_cache_stats(state, cache_hit?)
    {:noreply, new_state}
  end

  # Non-blocking stats update for request processing
  @impl true
  def handle_cast({:update_request_stats, rules_applied?}, state) do
    state = update_in(state.stats.requests_processed, &(&1 + 1))

    state =
      if rules_applied?, do: update_in(state.stats.rules_applied, &(&1 + 1)), else: state

    {:noreply, state}
  end

  @impl true
  def handle_info({:rule_changed, tenant_id}, state) do
    Logger.debug("Routing rule changed for tenant #{tenant_id}, invalidating cache")

    # Clear ETS cache for this tenant (both key formats)
    :ets.delete(:routing_rules_cache, {tenant_id, :rules})
    :ets.delete(:routing_rules_cache, tenant_id)

    # Clear compiled pattern cache for this tenant using select_delete for better performance
    # Match spec: delete all entries where key is {:pattern, tenant_id, _}
    match_spec = [
      {{{:pattern, :"$1", :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ]

    :ets.select_delete(:routing_rules_cache, match_spec)

    # Invalidate host rules cache for this tenant
    RuleEvaluator.invalidate_host_rules_cache(tenant_id)

    # Remove cache timestamp to force refresh
    new_state = %{state | cache_timestamps: Map.delete(state.cache_timestamps, tenant_id)}

    # Emit telemetry event for cache invalidation
    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :cache, :invalidated],
      %{tenant_id: tenant_id},
      %{reason: :rule_changed}
    )

    {:noreply, new_state}
  end

  @impl true
  def handle_info({:rules_deleted, tenant_id}, state) do
    Logger.debug("All routing rules deleted for tenant #{tenant_id}, clearing cache")

    # Clear everything for this tenant
    :ets.delete(:routing_rules_cache, {tenant_id, :rules})
    :ets.match_delete(:routing_rules_cache, {{:pattern, tenant_id, :_}, :_})

    # Invalidate host rules cache for this tenant
    RuleEvaluator.invalidate_host_rules_cache(tenant_id)

    new_state = %{state | cache_timestamps: Map.delete(state.cache_timestamps, tenant_id)}

    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :cache, :invalidated],
      %{tenant_id: tenant_id},
      %{reason: :rules_deleted}
    )

    {:noreply, new_state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    # Clean up old request rules from ETS (older than 10 minutes)
    cutoff_time = System.system_time(:millisecond) - 600_000
    size_before = :ets.info(@request_rules_table, :size)

    # Use select_delete for efficient cleanup
    # Match entries where timestamp < cutoff_time
    match_spec = [
      {{:_, :_, :"$1"}, [{:<, :"$1", cutoff_time}], [true]}
    ]

    deleted_count = :ets.select_delete(@request_rules_table, match_spec)

    # Clean up stale cache timestamps (older than 1 hour)
    stale_cutoff = System.system_time(:millisecond) - 3_600_000

    cleaned_cache_timestamps =
      state.cache_timestamps
      |> Enum.filter(fn {_tenant_id, timestamp} -> timestamp > stale_cutoff end)
      |> Map.new()

    stale_timestamps_removed =
      map_size(state.cache_timestamps) - map_size(cleaned_cache_timestamps)

    # Schedule next cleanup
    schedule_cleanup()

    new_state = %{state | cache_timestamps: cleaned_cache_timestamps}

    if deleted_count > 0 or stale_timestamps_removed > 0 do
      Logger.debug(
        "Cleaned up routing rule engine: " <>
          "#{deleted_count} old request rules (ETS size: #{size_before} -> #{size_before - deleted_count}), " <>
          "#{stale_timestamps_removed} stale cache timestamps"
      )
    end

    {:noreply, new_state}
  end

  # Private Functions

  # Actual rule evaluation when host is not in no-match cache
  defp do_apply_rules(request, tenant_id, _host, start_time, state) do
    # Emit telemetry start event
    metadata = %{
      tenant_id: tenant_id,
      request_method: request[:method],
      request_host: request[:host]
    }

    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :apply, :start],
      %{system_time: System.system_time()},
      metadata
    )

    # Get rules from cache or database
    cache_start = System.monotonic_time(:microsecond)
    {rules, cache_hit?, state} = get_tenant_rules(tenant_id, state)
    cache_duration = System.monotonic_time(:microsecond) - cache_start

    # Emit cache telemetry
    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :cache, if(cache_hit?, do: :hit, else: :miss)],
      %{duration: cache_duration, rules_count: length(rules)},
      metadata
    )

    # Update cache stats
    state = update_cache_stats(state, cache_hit?)

    # Find matching rules and apply transformations
    case process_request(request, rules, tenant_id, start_time) do
      {:ok, transformed_request, applied_rules} ->
        # Note: We no longer cache "no match" per request.
        # The has_rules_for_host? check at the entry point handles
        # caching whether any rule's host_pattern matches this host.

        # Calculate total duration
        total_duration = System.monotonic_time(:microsecond) - start_time

        # Emit telemetry stop event
        :telemetry.execute(
          [:reactive_proxy, :routing_rules, :apply, :stop],
          %{
            duration: total_duration,
            rules_matched: length(applied_rules),
            transformed: request != transformed_request
          },
          Map.put(metadata, :rule_ids, Enum.map(applied_rules, & &1.id))
        )

        # Store applied rules for response transformation (with size limit)
        state =
          if applied_rules != [] do
            request_id = request[:request_id] || generate_request_id()
            store_request_rules(state, request_id, applied_rules)
          else
            state
          end

        state = update_in(state.stats.requests_processed, &(&1 + 1))

        state =
          if applied_rules != [], do: update_in(state.stats.rules_applied, &(&1 + 1)), else: state

        {:reply, {:ok, transformed_request, applied_rules}, state}
    end
  end

  defp get_tenant_rules(tenant_id, state) do
    now = System.monotonic_time(:millisecond)
    cache_timestamp = Map.get(state.cache_timestamps, tenant_id, 0)

    if now - cache_timestamp < @cache_ttl_ms do
      # Use cached rules
      case :ets.lookup(:routing_rules_cache, {tenant_id, :rules}) do
        [] ->
          # Cache miss - fetch from database
          fetch_and_cache_rules(tenant_id, state, now, false)

        [{{^tenant_id, :rules}, rules}] ->
          # Cache hit
          {rules, true, state}
      end
    else
      # Cache expired - refresh
      fetch_and_cache_rules(tenant_id, state, now, false)
    end
  end

  defp fetch_and_cache_rules(tenant_id, state, timestamp, _cache_hit?) do
    rules =
      case RoutingRules.list_enabled_rules_by_tenant(tenant_id,
             actor: ReactiveProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, rules} ->
          rules

        {:error, error} ->
          Logger.error("Failed to fetch routing rules for tenant #{tenant_id}: #{inspect(error)}")
          []

        rules when is_list(rules) ->
          rules
      end

    compiled_rules = Enum.map(rules, &compile_rule/1)

    # Update cache
    :ets.insert(:routing_rules_cache, {{tenant_id, :rules}, compiled_rules})

    # Update cache timestamp
    state = put_in(state.cache_timestamps[tenant_id], timestamp)

    {compiled_rules, false, state}
  end

  defp compile_rule(rule) do
    # Compile the host pattern to regex for faster matching
    compiled_pattern = RoutingRuleMatcher.compile_pattern(rule.host_pattern)

    # Parse the configuration overrides once per cache fill, so the
    # interpreted request path reads a parsed map like the compiled one does.
    {overrides, invalid} = Overrides.parse(rule.metadata)

    if invalid != [] do
      Logger.warning(
        "Routing rule #{rule.id} (#{inspect(rule.name)}) has configuration overrides " <>
          "that cannot be read and are ignored: " <>
          Enum.map_join(invalid, ", ", &Overrides.describe_invalid/1)
      )
    end

    # Convert struct to map and add compiled pattern
    rule
    |> Map.from_struct()
    |> Map.put(:compiled_pattern, compiled_pattern)
    |> Map.put(:overrides, overrides)
  end

  defp process_request(request, rules, tenant_id, start_time) do
    # Try to use compiled rules first
    case RuleEvaluator.evaluate(request, tenant_id, rules) do
      {:ok, evaluated_request, applied_rules} ->
        # Calculate execution time
        execution_time_us = System.monotonic_time(:microsecond) - start_time

        # Report the whole engine window per exchange (see process_request_direct/5)
        transformed_request =
          Map.put(evaluated_request, :rule_evaluation_time_us, execution_time_us)

        evaluation_time_us = evaluated_request[:rule_evaluation_time_us]
        evaluation_mode = evaluated_request[:rule_evaluation_mode]
        override_contributions = Overrides.contributions(applied_rules)

        # One licence check per request, and none when no rule carries an override.
        overrides_licensed? =
          Enum.any?(override_contributions, fn {carried, _} -> carried != %{} end) and
            Overrides.licensed?()

        # Add execution data to each applied rule for later processing
        applied_rules_with_execution =
          Enum.with_index(applied_rules, fn rule, index ->
            transformations_applied =
              %{
                transformations: rule.request_transformations || [],
                cascaded: length(applied_rules) > 1,
                rule_order: index,
                engine_time_us: execution_time_us,
                evaluation_time_us: evaluation_time_us,
                evaluation_mode: evaluation_mode,
                compiled_rules_version: transformed_request[:compiled_rules_version]
              }
              |> put_overrides_execution_data(
                Enum.at(override_contributions, index),
                overrides_licensed?
              )

            execution_data = %{
              routing_rule_id: rule.id,
              tenant_id: tenant_id,
              request_id: request[:request_id],
              method: request[:method],
              original_url: build_url(request),
              transformed_url: build_url(transformed_request),
              conditions_matched: true,
              transformations_applied: transformations_applied,
              execution_time_us: execution_time_us,
              success: true
            }

            Map.put(rule, :execution_data, execution_data)
          end)

        {:ok, transformed_request, applied_rules_with_execution}
    end
  end

  defp build_url(request) do
    HttpUtils.build_url(request)
  end

  # What the rule-execution row says about configuration overrides, only
  # when the rule carries any (`Overrides.contributions/1`, one parse per
  # rule): `overrides` is the part of this rule's set the request took from
  # it, per key the first matched rule, so a value a later rule repeats is
  # not credited to it; when the feature is not enabled the rule's whole
  # set is recorded under `overrides_unlicensed` so the Executions tab can
  # show why a saved override did nothing.
  defp put_overrides_execution_data(applied, {carried, contributed}, licensed?) do
    cond do
      carried == %{} -> applied
      licensed? -> Map.put(applied, :overrides, contributed)
      true -> Map.put(applied, :overrides_unlicensed, carried)
    end
  end

  # Store request rules in ETS with size limit enforcement
  # Returns updated state (for stats tracking only)
  defp store_request_rules(state, request_id, applied_rules) do
    current_size = :ets.info(@request_rules_table, :size)
    timestamp = System.system_time(:millisecond)

    # Log warning when approaching limit
    if current_size >= @request_rules_warning_threshold and rem(current_size, 1000) == 0 do
      Logger.warning(
        "RoutingRuleEngine request_rules approaching limit: #{current_size}/#{@max_request_rules}"
      )
    end

    # Evict oldest entries if at limit (async to avoid blocking)
    state =
      if current_size >= @max_request_rules do
        evict_oldest_request_rules_ets(state)
      else
        state
      end

    # Add the new entry to ETS with timestamp
    :ets.insert(@request_rules_table, {request_id, applied_rules, timestamp})

    # Update peak size statistic
    new_size = :ets.info(@request_rules_table, :size)

    if new_size > state.stats.peak_request_rules_size do
      put_in(state.stats.peak_request_rules_size, new_size)
    else
      state
    end
  end

  # Evict oldest 10% of entries from ETS when at capacity
  defp evict_oldest_request_rules_ets(state) do
    entries_to_evict = max(trunc(@max_request_rules * 0.1), 100)
    current_size = :ets.info(@request_rules_table, :size)

    # Get all entries and sort by timestamp
    all_entries = :ets.tab2list(@request_rules_table)

    sorted_entries =
      all_entries
      |> Enum.sort_by(fn {_request_id, _rules, timestamp} -> timestamp end)

    # Get the oldest entries to evict
    {to_evict, _to_keep} = Enum.split(sorted_entries, entries_to_evict)

    # Delete evicted entries from ETS
    Enum.each(to_evict, fn {request_id, _rules, _timestamp} ->
      :ets.delete(@request_rules_table, request_id)
    end)

    evicted_count = length(to_evict)

    Logger.warning(
      "RoutingRuleEngine evicting #{evicted_count} oldest entries " <>
        "(limit: #{@max_request_rules}, total evictions: #{state.stats.evictions + evicted_count})"
    )

    # Emit telemetry for eviction event
    :telemetry.execute(
      [:reactive_proxy, :routing_rules, :request_rules, :eviction],
      %{evicted_count: evicted_count, current_size: current_size},
      %{}
    )

    update_in(state.stats.evictions, &(&1 + evicted_count))
  end

  defp generate_request_id do
    HttpUtils.generate_request_id()
  end

  defp update_cache_stats(state, true = _cache_hit?) do
    update_in(state.stats.cache_hits, &(&1 + 1))
  end

  defp update_cache_stats(state, false = _cache_hit?) do
    update_in(state.stats.cache_misses, &(&1 + 1))
  end

  defp schedule_cleanup do
    # Schedule cleanup in 5 minutes
    Process.send_after(self(), :cleanup, 300_000)
  end

  @doc """
  Save rule executions after an exchange has been created.
  This allows us to correlate rule executions with the exchange ID.
  Uses bulk insert for better performance when multiple rules match.
  """
  # Hands back `Task.start/1`'s `{:ok, pid}` — same shape as
  # `HttpExchangeRecorder.record_failed_exchange_async/6` — so the write can be
  # awaited. Every production caller ignores it; tests monitor it instead of
  # sleeping a guess at how long the unlinked Task needs.
  def save_rule_executions(matching_rules, exchange_id, tenant_id) when is_list(matching_rules) do
    Task.start(fn ->
      bulk_create_rule_executions(matching_rules, exchange_id, tenant_id)
    end)
  end

  def save_rule_executions(_, _, _), do: :ok

  defp bulk_create_rule_executions(matching_rules, exchange_id, tenant_id) do
    now = DateTime.utc_now()

    # Build all execution records, filtering out rules without execution_data
    {db_records, broadcast_records} =
      matching_rules
      |> Enum.map(&build_execution_record(&1, exchange_id, tenant_id, now))
      |> Enum.reject(&is_nil/1)
      |> Enum.unzip()

    if db_records != [] do
      insert_rule_executions(db_records, broadcast_records, exchange_id, tenant_id)
    end
  end

  # Runs inside the unlinked Task above, so retrying with backoff blocks
  # nothing. Before this the bare insert_all raised a pool `queue_timeout`
  # straight through the Task, and every rule execution for the exchange
  # vanished with it (docs/WS_RECORDER_DROP_RETHINK.md).
  defp insert_rule_executions(db_records, broadcast_records, exchange_id, tenant_id) do
    case RecordingRetry.insert_with_retry("rule_executions", db_records, repo: traffic_repo()) do
      # Any {:ok, _} means the rows are in the table: insert_with_retry/3 counts
      # a conflict-skipped row as durable, so a replay is a no-op and not a
      # loss. The broadcast is still owed either way.
      {:ok, _count} ->
        Enum.each(broadcast_records, &broadcast_rule_execution(&1, tenant_id))

      # One row the database — or the client-side encoder — will never accept
      # must not take its batchmates with it. The buffered writers salvage a
      # poison batch row by row (RecordingRetry.handle_failed_batch/4); a
      # direct writer owes the same guarantee, and an exchange that matched
      # several rules routinely sends several rows.
      {:error, :poison, error} ->
        salvage_rule_executions(db_records, broadcast_records, exchange_id, tenant_id, error)

      {:error, class, error} ->
        log_lost_rule_executions(length(db_records), exchange_id, class, error)
    end
  end

  # Insert one at a time so the good rows land and only the genuinely bad ones
  # are reported lost. Each row is broadcast only once it is durable.
  #
  # The loop itself is RecordingRetry's — `salvage_direct/2` is the same
  # policy the buffers salvage a poison batch with, minus the overdue/keep
  # machinery a writer with no buffer table has no use for. One row-by-row
  # policy, one place to change it.
  defp salvage_rule_executions(db_records, broadcast_records, exchange_id, tenant_id, error) do
    Logger.warning(
      "[RoutingRuleEngine] Bulk insert of #{length(db_records)} rule executions for exchange " <>
        "#{exchange_id} was rejected (#{Exception.message(error)}) — salvaging row-by-row"
    )

    broadcasts =
      db_records
      |> Enum.zip(broadcast_records)
      |> Map.new(fn {db_record, broadcast_record} -> {db_record.id, broadcast_record} end)

    rows = Enum.map(db_records, &{&1.id, &1, nil})
    repo = traffic_repo()

    RecordingRetry.salvage_direct(rows, %{
      table: "rule_executions",
      log_prefix: "[RoutingRuleEngine]",
      insert: &RecordingRetry.insert_classified(&1, &2, repo: repo),
      row_subject: fn _id -> "insert of 1 rule executions for exchange #{exchange_id}" end,
      durable: fn id -> broadcast_rule_execution(Map.fetch!(broadcasts, id), tenant_id) end
    })

    :ok
  end

  defp log_lost_rule_executions(count, exchange_id, class, error) do
    RecordingRetry.log_lost_row(
      "[RoutingRuleEngine]",
      "insert of #{count} rule executions for exchange #{exchange_id}",
      class,
      error
    )
  end

  # Rule executions are written from an unlinked `Task`, so a process-dictionary
  # override (the `Timeline.repo/0` trick) cannot reach it. Application env can:
  # tests point this at the sandboxed main `Repo` so the write is visible to the
  # reads that assert on it. Same escape hatch as `:search_repo`.
  defp traffic_repo do
    Application.get_env(:reactive_proxy, :traffic_repo, TrafficRepo)
  end

  defp build_execution_record(rule, exchange_id, tenant_id, now) do
    case Map.get(rule, :execution_data) do
      nil ->
        nil

      execution_data ->
        execution_id = Uniq.UUID.uuid7()

        db_record = %{
          id: Ecto.UUID.dump!(execution_id),
          tenant_id: Ecto.UUID.dump!(tenant_id),
          exchange_id: if(exchange_id, do: Ecto.UUID.dump!(exchange_id), else: nil),
          routing_rule_id: dump_uuid(execution_data[:routing_rule_id]),
          request_id: execution_data[:request_id],
          method: execution_data[:method],
          original_url: execution_data[:original_url],
          transformed_url: execution_data[:transformed_url],
          conditions_matched: execution_data[:conditions_matched],
          transformations_applied: execution_data[:transformations_applied] || %{},
          execution_time_us: execution_data[:execution_time_us],
          success: execution_data[:success],
          error_message: execution_data[:error_message],
          inserted_at: now
        }

        # Build a map for broadcasting (with string UUIDs for JSON serialization)
        broadcast_record = %{
          id: execution_id,
          tenant_id: tenant_id,
          exchange_id: exchange_id,
          routing_rule_id: execution_data[:routing_rule_id],
          request_id: execution_data[:request_id],
          method: execution_data[:method],
          original_url: execution_data[:original_url],
          transformed_url: execution_data[:transformed_url],
          conditions_matched: execution_data[:conditions_matched],
          transformations_applied: execution_data[:transformations_applied] || %{},
          execution_time_us: execution_data[:execution_time_us],
          success: execution_data[:success],
          error_message: execution_data[:error_message],
          inserted_at: now
        }

        {db_record, broadcast_record}
    end
  end

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  defp broadcast_rule_execution(execution, tenant_id) do
    tenant_id_str = ReactiveProxy.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = ReactiveProxy.StreamTypes.rule_executions(tenant_id_str)

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:rule_execution, execution},
      %{tenant_id: tenant_id_str}
    )
  end
end
