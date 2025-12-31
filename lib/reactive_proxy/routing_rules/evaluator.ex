defmodule ReactiveProxy.RoutingRules.Evaluator do
  @moduledoc """
  Evaluates routing rules against incoming requests.

  This module handles:
  - Host pattern matching using cached regex
  - Condition evaluation for various request attributes
  - Operator implementations (equals, contains, regex, etc.)
  """

  alias ReactiveProxy.RegexCache

  @doc """
  Checks if a rule matches a given host pattern.
  """
  def rule_matches_host?(rule, host) do
    RegexCache.match?(rule.host_pattern, host)
  end

  @doc """
  Checks if all conditions of a rule match the request attributes.
  """
  def rule_conditions_match?(rule, request_attrs) do
    case rule.conditions do
      [] ->
        true

      conditions when is_list(conditions) ->
        Enum.all?(conditions, &condition_matches?(&1, request_attrs))

      _ ->
        false
    end
  end

  @doc """
  Evaluates a single condition against request attributes.
  """
  def condition_matches?(condition, request_attrs) do
    # Convert condition map to struct for easier access
    condition = struct(ReactiveProxy.RoutingRules.Condition, condition)

    value = get_request_value(condition, request_attrs)
    result = evaluate_condition(condition, value)

    if condition.negate, do: not result, else: result
  end

  # Get the value from request based on condition type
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

  # Evaluate condition using operator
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

  # String comparison helpers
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
end
