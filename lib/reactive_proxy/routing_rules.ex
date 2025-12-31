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
    extensions: [AshAdmin.Domain, AshJsonApi.Domain]

  admin do
    show? true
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

  # ETS table for caching rules per tenant
  @rules_cache_table :routing_rules_cache

  alias ReactiveProxy.RegexCache

  @doc """
  Starts the ETS cache for routing rules.
  """
  def start_cache do
    case :ets.whereis(@rules_cache_table) do
      :undefined ->
        :ets.new(@rules_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])

      _ ->
        :ok
    end
  end

  @doc """
  Clears the rules cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all) do
    case tenant_id do
      :all ->
        :ets.delete_all_objects(@rules_cache_table)

      tenant_id when is_binary(tenant_id) ->
        :ets.delete(@rules_cache_table, tenant_id)
    end

    :ok
  end

  @doc """
  Caches routing rules for a tenant.
  """
  def cache_rules(tenant_id, rules) do
    :ets.insert(@rules_cache_table, {tenant_id, rules, DateTime.utc_now()})
    :ok
  end

  @doc """
  Gets cached routing rules for a tenant, or fetches and caches them if not present.
  """
  def get_cached_rules(tenant_id, opts \\ []) do
    force_refresh = Keyword.get(opts, :force_refresh, false)

    if force_refresh do
      fetch_and_cache_rules(tenant_id)
    else
      case :ets.lookup(@rules_cache_table, tenant_id) do
        [{^tenant_id, rules, _cached_at}] ->
          rules

        [] ->
          fetch_and_cache_rules(tenant_id)
      end
    end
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
        Enum.any?(rules, &rule_matches_host?(&1, host))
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
      rule_matches_host?(rule, host) and rule_conditions_match?(rule, request_attrs)
    end)
    |> Enum.sort_by(& &1.priority)
  end

  @doc """
  Applies transformations from a rule to a request or response.

  Returns the transformed data structure.
  """
  def apply_transformations(data, transformations, type \\ :request) do
    Enum.reduce(transformations, data, fn transformation, acc_data ->
      apply_single_transformation(acc_data, transformation, type)
    end)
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

    # Single pass through executions to collect all stats (instead of 5 separate passes)
    {total, successful, time_sum, time_count, rule_ids} =
      Enum.reduce(recent_executions, {0, 0, 0.0, 0, MapSet.new()}, fn exec,
                                                                      {tot, succ, t_sum, t_cnt,
                                                                       ids} ->
        new_succ = if exec.success, do: succ + 1, else: succ

        {new_t_sum, new_t_cnt} =
          if exec.execution_time_ms,
            do: {t_sum + exec.execution_time_ms, t_cnt + 1},
            else: {t_sum, t_cnt}

        {tot + 1, new_succ, new_t_sum, new_t_cnt, MapSet.put(ids, exec.routing_rule_id)}
      end)

    avg_time = if time_count > 0, do: time_sum / time_count, else: 0.0

    stats = %{
      total_executions: total,
      successful_executions: successful,
      failed_executions: total - successful,
      avg_execution_time: avg_time,
      rules_hit: MapSet.size(rule_ids)
    }

    if rule_id do
      # Single pass for rule-specific stats
      {rule_total, rule_successful, rule_time_sum, rule_time_count} =
        Enum.reduce(recent_executions, {0, 0, 0.0, 0}, fn exec, {tot, succ, t_sum, t_cnt} ->
          if exec.routing_rule_id == rule_id do
            new_succ = if exec.success, do: succ + 1, else: succ

            {new_t_sum, new_t_cnt} =
              if exec.execution_time_ms,
                do: {t_sum + exec.execution_time_ms, t_cnt + 1},
                else: {t_sum, t_cnt}

            {tot + 1, new_succ, new_t_sum, new_t_cnt}
          else
            {tot, succ, t_sum, t_cnt}
          end
        end)

      rule_avg_time = if rule_time_count > 0, do: rule_time_sum / rule_time_count, else: 0.0

      Map.merge(stats, %{
        rule_total_executions: rule_total,
        rule_successful_executions: rule_successful,
        rule_failed_executions: rule_total - rule_successful,
        rule_avg_execution_time: rule_avg_time
      })
    else
      stats
    end
  end

  # Private functions

  defp fetch_and_cache_rules(tenant_id) do
    rules =
      case list_enabled_rules_by_tenant(tenant_id, tenant: tenant_id) do
        {:ok, rules} -> rules
        {:error, _} -> []
        rules when is_list(rules) -> rules
      end

    cached_at = System.system_time(:millisecond)
    :ets.insert(@rules_cache_table, {tenant_id, rules, cached_at})
    rules
  end

  defp rule_matches_host?(rule, host) do
    RegexCache.match?(rule.host_pattern, host)
  end

  defp rule_conditions_match?(rule, request_attrs) do
    case rule.conditions do
      [] ->
        true

      conditions when is_list(conditions) ->
        Enum.all?(conditions, &condition_matches?(&1, request_attrs))

      _ ->
        false
    end
  end

  defp condition_matches?(condition, request_attrs) do
    # Convert condition map to struct for easier access
    condition = struct(ReactiveProxy.RoutingRules.Condition, condition)

    value = get_request_value(condition, request_attrs)
    result = evaluate_condition(condition, value)

    if condition.negate, do: not result, else: result
  end

  defp get_request_value(condition, request_attrs) do
    get_request_value_by_type(condition.type, condition.field, request_attrs)
  end

  defp get_request_value_by_type("method", _field, attrs), do: Map.get(attrs, :method)
  defp get_request_value_by_type("path", _field, attrs), do: Map.get(attrs, :path)
  defp get_request_value_by_type("host", _field, attrs), do: Map.get(attrs, :host)
  defp get_request_value_by_type("scheme", _field, attrs), do: Map.get(attrs, :scheme)
  defp get_request_value_by_type("port", _field, attrs), do: Map.get(attrs, :port)

  defp get_request_value_by_type("user_agent", _field, attrs),
    do: get_header_value(attrs, "user-agent")

  defp get_request_value_by_type("content_type", _field, attrs),
    do: get_header_value(attrs, "content-type")

  defp get_request_value_by_type("header", field, attrs), do: get_header_value(attrs, field)

  defp get_request_value_by_type("query_param", field, attrs),
    do: get_query_param_value(attrs, field)

  defp get_request_value_by_type("request_size", _field, attrs),
    do: Map.get(attrs, :content_length)

  defp get_request_value_by_type(_type, _field, _attrs), do: nil

  defp get_header_value(request_attrs, header_name) do
    headers = Map.get(request_attrs, :headers, %{})
    headers[String.downcase(header_name)]
  end

  defp get_query_param_value(request_attrs, param_name) do
    query_params = Map.get(request_attrs, :query_params, %{})
    query_params[param_name]
  end

  defp evaluate_condition(condition, value) do
    evaluate_operator(condition.operator, value, condition.value, condition.case_sensitive)
  end

  defp evaluate_operator("equals", value, expected, case_sensitive),
    do: compare_values(value, expected, case_sensitive) == :eq

  defp evaluate_operator("not_equals", value, expected, case_sensitive),
    do: compare_values(value, expected, case_sensitive) != :eq

  defp evaluate_operator("contains", value, expected, case_sensitive),
    do: string_contains?(value, expected, case_sensitive)

  defp evaluate_operator("not_contains", value, expected, case_sensitive),
    do: not string_contains?(value, expected, case_sensitive)

  defp evaluate_operator("starts_with", value, expected, case_sensitive),
    do: string_starts_with?(value, expected, case_sensitive)

  defp evaluate_operator("ends_with", value, expected, case_sensitive),
    do: string_ends_with?(value, expected, case_sensitive)

  defp evaluate_operator("regex_match", value, expected, _case_sensitive),
    do: regex_matches?(value, expected)

  defp evaluate_operator("exists", value, _expected, _case_sensitive),
    do: not is_nil(value) and value != ""

  defp evaluate_operator("not_exists", value, _expected, _case_sensitive),
    do: is_nil(value) or value == ""

  defp evaluate_operator("greater_than", value, expected, _case_sensitive),
    do: numeric_compare(value, expected) == :gt

  defp evaluate_operator("less_than", value, expected, _case_sensitive),
    do: numeric_compare(value, expected) == :lt

  defp evaluate_operator("in_list", value, expected, case_sensitive),
    do: value_in_list?(value, expected, case_sensitive)

  defp evaluate_operator(_operator, _value, _expected, _case_sensitive), do: false

  defp compare_values(val1, val2, case_sensitive) do
    val1 = if case_sensitive, do: val1, else: String.downcase(to_string(val1 || ""))
    val2 = if case_sensitive, do: val2, else: String.downcase(to_string(val2 || ""))

    cond do
      val1 == val2 -> :eq
      val1 > val2 -> :gt
      true -> :lt
    end
  end

  defp string_contains?(haystack, needle, case_sensitive) do
    if is_nil(haystack) or is_nil(needle) do
      false
    else
      haystack_str =
        if case_sensitive, do: to_string(haystack), else: String.downcase(to_string(haystack))

      needle_str =
        if case_sensitive, do: to_string(needle), else: String.downcase(to_string(needle))

      String.contains?(haystack_str, needle_str)
    end
  end

  defp string_starts_with?(string, prefix, case_sensitive) do
    if is_nil(string) or is_nil(prefix) do
      false
    else
      string_str =
        if case_sensitive, do: to_string(string), else: String.downcase(to_string(string))

      prefix_str =
        if case_sensitive, do: to_string(prefix), else: String.downcase(to_string(prefix))

      String.starts_with?(string_str, prefix_str)
    end
  end

  defp string_ends_with?(string, suffix, case_sensitive) do
    if is_nil(string) or is_nil(suffix) do
      false
    else
      string_str =
        if case_sensitive, do: to_string(string), else: String.downcase(to_string(string))

      suffix_str =
        if case_sensitive, do: to_string(suffix), else: String.downcase(to_string(suffix))

      String.ends_with?(string_str, suffix_str)
    end
  end

  defp regex_matches?(string, pattern) do
    if is_nil(string) or is_nil(pattern) do
      false
    else
      RegexCache.match?(pattern, to_string(string))
    end
  end

  defp numeric_compare(val1, val2) do
    with {num1, ""} <- Float.parse(to_string(val1 || "0")),
         {num2, ""} <- Float.parse(to_string(val2 || "0")) do
      cond do
        num1 > num2 -> :gt
        num1 < num2 -> :lt
        true -> :eq
      end
    else
      _ -> :eq
    end
  end

  defp value_in_list?(value, list_string, case_sensitive) do
    if is_nil(value) or is_nil(list_string) do
      false
    else
      list = String.split(list_string, ",") |> Enum.map(&String.trim/1)
      value_str = if case_sensitive, do: to_string(value), else: String.downcase(to_string(value))

      Enum.any?(list, fn item ->
        item_str = if case_sensitive, do: item, else: String.downcase(item)
        value_str == item_str
      end)
    end
  end

  defp apply_single_transformation(data, transformation, _type) do
    # Convert transformation map to struct for easier access
    transformation = struct(ReactiveProxy.RoutingRules.Transformation, transformation)

    case transformation.type do
      "header" -> apply_header_transformation(data, transformation)
      "query_param" -> apply_query_param_transformation(data, transformation)
      "path" -> apply_path_transformation(data, transformation)
      "host" -> apply_host_transformation(data, transformation)
      "scheme" -> apply_scheme_transformation(data, transformation)
      "port" -> apply_port_transformation(data, transformation)
      "method" -> apply_method_transformation(data, transformation)
      "body" -> apply_body_transformation(data, transformation)
      _ -> data
    end
  end

  defp apply_header_transformation(data, transformation) do
    headers = Map.get(data, :headers, %{})
    field = String.downcase(transformation.field)

    updated_headers =
      case transformation.action do
        "add" ->
          Map.put(headers, field, transformation.value)

        "remove" ->
          Map.delete(headers, field)

        "replace" ->
          Map.put(headers, field, transformation.value)

        "append" ->
          existing = Map.get(headers, field, "")
          Map.put(headers, field, existing <> transformation.value)

        "prepend" ->
          existing = Map.get(headers, field, "")
          Map.put(headers, field, transformation.value <> existing)

        "regex_replace" ->
          existing = Map.get(headers, field, "")

          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} ->
              new_value = Regex.replace(regex, existing, transformation.replacement)
              Map.put(headers, field, new_value)

            {:error, _} ->
              headers
          end

        _ ->
          headers
      end

    Map.put(data, :headers, updated_headers)
  end

  defp apply_query_param_transformation(data, transformation) do
    query_params = Map.get(data, :query_params, %{})
    field = transformation.field

    updated_params =
      case transformation.action do
        "add" -> Map.put(query_params, field, transformation.value)
        "remove" -> Map.delete(query_params, field)
        "replace" -> Map.put(query_params, field, transformation.value)
        _ -> query_params
      end

    Map.put(data, :query_params, updated_params)
  end

  defp apply_path_transformation(data, transformation) do
    path = Map.get(data, :path, "")

    updated_path =
      case transformation.action do
        "replace" ->
          transformation.value

        "append" ->
          path <> transformation.value

        "prepend" ->
          transformation.value <> path

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, path, transformation.replacement)
            {:error, _} -> path
          end

        _ ->
          path
      end

    Map.put(data, :path, updated_path)
  end

  defp apply_host_transformation(data, transformation) do
    host = Map.get(data, :host, "")

    updated_host =
      case transformation.action do
        "replace" ->
          transformation.value

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, host, transformation.replacement)
            {:error, _} -> host
          end

        _ ->
          host
      end

    Map.put(data, :host, updated_host)
  end

  defp apply_scheme_transformation(data, transformation) do
    case transformation.action do
      "replace" -> Map.put(data, :scheme, transformation.value)
      _ -> data
    end
  end

  defp apply_port_transformation(data, transformation) do
    case transformation.action do
      "replace" ->
        case Integer.parse(transformation.value) do
          {port, ""} -> Map.put(data, :port, port)
          _ -> data
        end

      _ ->
        data
    end
  end

  defp apply_method_transformation(data, transformation) do
    case transformation.action do
      "replace" -> Map.put(data, :method, String.upcase(transformation.value))
      _ -> data
    end
  end

  defp apply_body_transformation(data, transformation) do
    body = Map.get(data, :body, "")

    updated_body =
      case transformation.action do
        "replace" ->
          transformation.value

        "append" ->
          body <> transformation.value

        "prepend" ->
          transformation.value <> body

        "regex_replace" ->
          case RegexCache.compile(transformation.pattern) do
            {:ok, regex} -> Regex.replace(regex, body, transformation.replacement)
            {:error, _} -> body
          end

        _ ->
          body
      end

    Map.put(data, :body, updated_body)
  end
end
