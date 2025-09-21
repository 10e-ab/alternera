defmodule ReactiveProxy.Proxy.RoutingRuleEngine do
  @moduledoc """
  GenServer that processes routing rules for incoming proxy requests.
  Manages rule evaluation, caching, and transformation application.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.RoutingRules
  alias ReactiveProxy.Proxy.RoutingRuleMatcher
  alias ReactiveProxy.Proxy.RoutingRuleTransformer
  alias ReactiveProxy.Proxy.HttpUtils

  # 1 second cache TTL
  @cache_ttl_ms 1_000

  # Client API

  @doc """
  Starts the routing rule engine.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Applies routing rules to a request for a given tenant.
  Returns {:ok, transformed_request} or {:ok, original_request} if no rules apply.
  """
  def apply_rules(request, tenant_id) do
    GenServer.call(__MODULE__, {:apply_rules, request, tenant_id})
  catch
    :exit, {:timeout, _} ->
      Logger.error("Routing rule engine timeout for tenant #{tenant_id}")
      {:ok, request}
  end

  @doc """
  Applies response transformations based on previously matched rules.
  """
  def apply_response_transformations(response, request_id, tenant_id) do
    GenServer.call(__MODULE__, {:apply_response_transformations, response, request_id, tenant_id})
  catch
    :exit, {:timeout, _} ->
      Logger.error("Response transformation timeout for request #{request_id}")
      {:ok, response}
  end

  @doc """
  Clears the cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all) do
    GenServer.cast(__MODULE__, {:clear_cache, tenant_id})
  end

  @doc """
  Gets statistics about rule processing.
  """
  def get_stats do
    GenServer.call(__MODULE__, :get_stats)
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    state = %{
      stats: %{
        requests_processed: 0,
        rules_applied: 0,
        cache_hits: 0,
        cache_misses: 0,
        errors: 0
      },
      # Maps request_id to applied rules
      request_rules: %{},
      # Track cache age per tenant
      cache_timestamps: %{}
    }

    # Schedule periodic cleanup every 5 minutes
    schedule_cleanup()

    {:ok, state}
  end

  @impl true
  def handle_call({:apply_rules, request, tenant_id}, _from, state) do
    start_time = System.monotonic_time(:microsecond)

    # Get rules from cache or database
    {rules, cache_hit?, state} = get_tenant_rules(tenant_id, state)

    # Update cache stats
    state = update_cache_stats(state, cache_hit?)

    # Find matching rules and apply transformations
    case process_request(request, rules, tenant_id, start_time) do
      {:ok, transformed_request, applied_rules} ->
        # Store applied rules for response transformation
        state =
          if applied_rules != [] do
            put_in(
              state.request_rules[request[:request_id] || generate_request_id()],
              applied_rules
            )
          else
            state
          end

        state = update_in(state.stats.requests_processed, &(&1 + 1))

        state =
          if applied_rules != [], do: update_in(state.stats.rules_applied, &(&1 + 1)), else: state

        {:reply, {:ok, transformed_request, applied_rules}, state}

      {:error, reason} ->
        Logger.error("Error processing routing rules: #{inspect(reason)}")
        state = update_in(state.stats.errors, &(&1 + 1))
        {:reply, {:ok, request}, state}
    end
  end

  @impl true
  def handle_call(
        {:apply_response_transformations, response, request_id, _tenant_id},
        _from,
        state
      ) do
    case Map.get(state.request_rules, request_id) do
      nil ->
        # No rules were applied to this request
        {:reply, {:ok, response}, state}

      applied_rules ->
        start_time = System.monotonic_time(:microsecond)

        # Apply response transformations from the matched rules
        transformed_response =
          RoutingRuleTransformer.apply_response_transformations(
            response,
            applied_rules
          )

        # Log response transformation execution for audit
        execution_time_ms = (System.monotonic_time(:microsecond) - start_time) / 1000

        # Log response transformations asynchronously
        Task.start(fn ->
          Enum.each(applied_rules, fn rule ->
            if rule.response_transformations && rule.response_transformations != [] do
              Logger.debug(
                "Applied response transformations for rule #{rule.name} (#{rule.id}), " <>
                  "request_id: #{request_id}, transformations: #{inspect(rule.response_transformations)}, " <>
                  "execution_time: #{execution_time_ms}ms"
              )
            end
          end)
        end)

        # Clean up stored rules for this request
        state = Map.update!(state, :request_rules, &Map.delete(&1, request_id))

        {:reply, {:ok, transformed_response}, state}
    end
  end

  @impl true
  def handle_call(:get_stats, _from, state) do
    {:reply, state.stats, state}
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

  @impl true
  def handle_info(:cleanup, state) do
    # Clean up old request rules (older than 10 minutes)
    cutoff_time = System.system_time(:millisecond) - 600_000

    cleaned_request_rules =
      state.request_rules
      |> Enum.filter(fn {request_id, _rules} ->
        # Parse timestamp from request_id format: "req-X-timestamp"
        case String.split(request_id, "-") do
          [_prefix, _unique, timestamp_str] ->
            case Integer.parse(timestamp_str) do
              {timestamp, ""} -> timestamp > cutoff_time
              # Keep if we can't parse timestamp
              _ -> true
            end

          # Keep if format doesn't match
          _ ->
            true
        end
      end)
      |> Map.new()

    # Clean up stale cache timestamps (older than 1 hour)
    stale_cutoff = System.system_time(:millisecond) - 3_600_000

    cleaned_cache_timestamps =
      state.cache_timestamps
      |> Enum.filter(fn {_tenant_id, timestamp} -> timestamp > stale_cutoff end)
      |> Map.new()

    # Schedule next cleanup
    schedule_cleanup()

    new_state = %{
      state
      | request_rules: cleaned_request_rules,
        cache_timestamps: cleaned_cache_timestamps
    }

    Logger.debug(
      "Cleaned up routing rule engine state: " <>
        "#{map_size(state.request_rules) - map_size(cleaned_request_rules)} old request rules, " <>
        "#{map_size(state.cache_timestamps) - map_size(cleaned_cache_timestamps)} stale cache timestamps"
    )

    {:noreply, new_state}
  end

  # Private Functions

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
      case RoutingRules.list_enabled_rules_by_tenant(tenant_id, actor: %{admin: true}) do
        {:ok, rules} -> rules
        {:error, _} -> []
        rules when is_list(rules) -> rules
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

    # Convert struct to map and add compiled pattern
    rule
    |> Map.from_struct()
    |> Map.put(:compiled_pattern, compiled_pattern)
  end

  defp process_request(request, rules, tenant_id, start_time) do
    # Find all matching rules
    matching_rules =
      rules
      |> Enum.filter(&RoutingRuleMatcher.matches?(&1, request))
      # Lower number = higher priority
      |> Enum.sort_by(& &1.priority)

    if matching_rules == [] do
      {:ok, request, []}
    else
      # Apply transformations from only the highest priority matching rule
      highest_priority_rule = List.first(matching_rules)

      transformed =
        RoutingRuleTransformer.apply_request_transformations(request, [highest_priority_rule])

      applied_rules = [highest_priority_rule]

      # Calculate execution time for later logging
      execution_time_ms = (System.monotonic_time(:microsecond) - start_time) / 1000

      # Prepare rule execution data for deferred saving (after exchange is created)
      # This data will be attached to the request and saved later with the exchange ID
      # Note: request_id is kept for internal routing engine tracking (request/response correlation)
      # while exchange_id will be added when the exchange is saved for database correlation
      rule_execution_data = %{
        routing_rule_id: highest_priority_rule.id,
        tenant_id: tenant_id,
        request_id: request[:request_id],
        method: request[:method],
        original_url: build_url(request),
        transformed_url: build_url(transformed),
        conditions_matched: true,
        transformations_applied: %{
          transformations: highest_priority_rule.request_transformations || []
        },
        execution_time_ms: execution_time_ms,
        success: true
      }

      # Save the execution record
      # In test mode, save synchronously to avoid connection issues
      # In production, save asynchronously for better performance
      save_execution = fn ->
        try do
          Ash.create(
            ReactiveProxy.RoutingRules.RuleExecution,
            rule_execution_data,
            actor: %{admin: true}
          )
        rescue
          error ->
            Logger.error("Failed to save rule execution: #{inspect(error)}")
        end
      end

      case Mix.env() do
        :test ->
          # Synchronous in test to avoid connection issues
          save_execution.()

        _ ->
          # Asynchronous in production for better performance
          Task.start(save_execution)
      end

      # Attach execution data to the applied rules for later processing
      applied_rules_with_execution =
        Enum.map(applied_rules, fn rule ->
          Map.put(rule, :execution_data, rule_execution_data)
        end)

      {:ok, transformed, applied_rules_with_execution}
    end
  rescue
    error ->
      Logger.error("Error in process_request: #{inspect(error)}")
      {:error, error}
  end

  defp build_url(request) do
    HttpUtils.build_url(request)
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
  """
  def save_rule_executions(matching_rules, exchange_id, tenant_id) when is_list(matching_rules) do
    # Process rule executions asynchronously
    Task.start(fn ->
      Enum.each(matching_rules, fn rule ->
        if execution_data = Map.get(rule, :execution_data) do
          # Add the exchange_id to the execution data
          execution_attrs = Map.put(execution_data, :exchange_id, exchange_id)

          case RoutingRules.create_execution(execution_attrs, actor: %{admin: true}) do
            {:ok, execution} ->
              # Broadcast for real-time updates
              Phoenix.PubSub.broadcast(
                ReactiveProxy.PubSub,
                "proxy:#{tenant_id}:rule_executions",
                {:rule_execution, execution}
              )

              :ok

            {:error, error} ->
              Logger.warning(
                "Failed to create execution log for exchange #{exchange_id}: #{inspect(error)}"
              )
          end
        end
      end)
    end)

    :ok
  end

  def save_rule_executions(_, _, _), do: :ok
end
