defmodule ReactiveProxy.Testing.TestMatcher do
  @moduledoc """
  Pattern matching logic for tests.
  Handles both header-based and condition-based matching.
  Reuses patterns from RoutingRuleMatcher for consistency.
  """

  require Logger
  alias ReactiveProxy.Proxy.HttpUtils

  # Header names (we'll normalize to uppercase for comparison)
  @test_header "REACTIVE-PROXY-TEST-ID"
  @mock_header "REACTIVE-PROXY-MOCK-ID"

  @doc """
  Checks if a request has a test/mock header.
  Returns {:test_id, test_id} if present, :no_header otherwise.
  """
  def check_test_header(headers) when is_map(headers) do
    # Normalize headers to uppercase keys for case-insensitive comparison
    normalized_headers =
      headers
      |> Enum.map(fn {k, v} -> {String.upcase(k), v} end)
      |> Map.new()

    # Check for test ID headers (both test and mock variants)
    test_id =
      Map.get(normalized_headers, @test_header) ||
        Map.get(normalized_headers, @mock_header)

    if test_id do
      {:test_id, test_id}
    else
      :no_header
    end
  end

  def check_test_header(_), do: :no_header

  @doc """
  Finds matching tests for a request.
  First checks for header-based match, then falls back to condition-based matching.
  Returns {:ok, test, match_info} or {:error, reason}
  """
  def find_matching_test(request, tenant_id) do
    case check_test_header(request[:headers] || %{}) do
      {:test_id, test_id} ->
        # Header-based match
        find_test_by_id(test_id, tenant_id)

      :no_header ->
        # Condition-based match
        find_test_by_conditions(request, tenant_id)
    end
  end

  @doc """
  Compiles test conditions for efficient matching.
  Caches compiled patterns in ETS.
  """
  def compile_conditions(conditions) when is_list(conditions) do
    Enum.map(conditions, &compile_condition/1)
  end

  def compile_conditions(_), do: []

  @doc """
  Checks if a test matches the given request.
  Evaluates all conditions - ALL must match.
  """
  def matches?(test, request) do
    conditions = test.conditions || []

    if conditions == [] do
      # No conditions means it doesn't match (unless matched by header)
      false
    else
      # All conditions must match
      Enum.all?(conditions, fn condition ->
        evaluate_condition(condition, request)
      end)
    end
  end

  # Private functions

  defp find_test_by_id(test_id, tenant_id) do
    case Ash.get(ReactiveProxy.Testing.Test, test_id,
           actor: :system,
           authorize?: false,
           tenant: tenant_id
         ) do
      {:ok, test} when not is_nil(test) and test.enabled == true ->
        {:ok, test, %{match_type: :header, matched_conditions: %{header: test_id}}}

      {:ok, test} when not is_nil(test) ->
        {:error, :test_disabled}

      _ ->
        {:error, :test_not_found}
    end
  rescue
    _ -> {:error, :test_not_found}
  end

  defp find_test_by_conditions(request, tenant_id) do
    # Get all enabled tests for the tenant, ordered by priority
    case ReactiveProxy.Testing.Test.list_enabled!(tenant: tenant_id) do
      [] ->
        {:error, :no_tests}

      tests ->
        # Find first matching test
        case find_first_match(tests, request) do
          {:ok, test, matched_conditions} ->
            {:ok, test, %{match_type: :conditions, matched_conditions: matched_conditions}}

          :no_match ->
            {:error, :no_match}
        end
    end
  rescue
    error ->
      Logger.error("Failed to list tests: #{inspect(error)}")
      {:error, :list_failed}
  end

  defp find_first_match([], _request), do: :no_match

  defp find_first_match([test | rest], request) do
    case evaluate_test_conditions(test, request) do
      {:match, matched_conditions} ->
        {:ok, test, matched_conditions}

      :no_match ->
        find_first_match(rest, request)
    end
  end

  defp evaluate_test_conditions(test, request) do
    conditions = test.conditions || []

    if conditions == [] do
      :no_match
    else
      matched =
        Enum.reduce_while(conditions, %{}, fn condition, acc ->
          case evaluate_condition(condition, request) do
            {:match, details} ->
              {:cont, Map.merge(acc, details)}

            :no_match ->
              {:halt, :no_match}
          end
        end)

      case matched do
        :no_match -> :no_match
        details -> {:match, details}
      end
    end
  end

  defp compile_condition(condition) do
    # Cache compiled patterns if needed
    # For now, just return the condition as-is
    condition
  end

  defp evaluate_condition(%{"type" => "host", "pattern" => pattern} = condition, request) do
    operator = Map.get(condition, "operator", "equals")
    request_host = HttpUtils.get_host_from_request(request)

    if match_pattern?(request_host, pattern, operator) do
      {:match, %{host: %{pattern: pattern, actual: request_host, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "path"} = condition, request) do
    pattern = Map.get(condition, "pattern", "")
    operator = Map.get(condition, "operator", "equals")
    request_path = request[:path] || "/"

    if match_pattern?(request_path, pattern, operator) do
      {:match, %{path: %{pattern: pattern, actual: request_path, operator: operator}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "method", "value" => allowed_methods}, request) do
    request_method = String.upcase(to_string(request[:method] || ""))
    methods = if is_list(allowed_methods), do: allowed_methods, else: [allowed_methods]

    if request_method in Enum.map(methods, &String.upcase/1) do
      {:match, %{method: %{allowed: methods, actual: request_method}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "header"} = condition, request) do
    # Support both "field" and "name" for backward compatibility
    header_name = Map.get(condition, "field") || Map.get(condition, "name", "")
    expected_value = Map.get(condition, "value")
    operator = Map.get(condition, "operator", "equals")

    request_headers = normalize_headers(request[:headers] || %{})
    normalized_name = String.downcase(header_name)
    actual_value = Map.get(request_headers, normalized_name)

    matched =
      case expected_value do
        nil -> Map.has_key?(request_headers, normalized_name)
        value -> match_pattern?(actual_value || "", value, operator)
      end

    if matched do
      {:match, %{header: %{name: header_name, expected: expected_value, actual: actual_value}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "query"} = condition, request) do
    # Support both "field" and "name" for backward compatibility
    param_name = Map.get(condition, "field") || Map.get(condition, "name", "")
    expected_value = Map.get(condition, "value")
    operator = Map.get(condition, "operator", "equals")

    query_params = HttpUtils.parse_query_string(request[:query_string] || "")
    actual_value = Map.get(query_params, param_name)

    matched =
      case expected_value do
        nil -> Map.has_key?(query_params, param_name)
        value -> match_pattern?(actual_value || "", value, operator)
      end

    if matched do
      {:match, %{query: %{name: param_name, expected: expected_value, actual: actual_value}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "protocol", "value" => expected_protocol}, request) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))

    if String.downcase(expected_protocol) == request_scheme do
      {:match, %{protocol: %{expected: expected_protocol, actual: request_scheme}}}
    else
      :no_match
    end
  end

  defp evaluate_condition(%{"type" => "port", "value" => expected_port}, request) do
    request_port = HttpUtils.extract_port_from_request(request)

    matched =
      case {expected_port, request_port} do
        {port, port} when is_integer(port) ->
          true

        {port_str, port} when is_binary(port_str) and is_integer(port) ->
          String.to_integer(port_str) == port

        _ ->
          false
      end

    if matched do
      {:match, %{port: %{expected: expected_port, actual: request_port}}}
    else
      :no_match
    end
  rescue
    _ -> :no_match
  end

  defp evaluate_condition(condition, _request) do
    Logger.debug("Unknown condition type: #{inspect(condition)}")
    # Unknown conditions don't match
    :no_match
  end

  defp match_pattern?(value, pattern, operator) do
    case operator do
      "equals" ->
        value == pattern

      "starts_with" ->
        String.starts_with?(value, pattern)

      "contains" ->
        String.contains?(value, pattern)

      "regex" ->
        case compile_regex(pattern) do
          {:ok, regex} -> Regex.match?(regex, value)
          {:error, _} -> false
        end

      "wildcard" ->
        match_wildcard?(value, pattern)

      _ ->
        # Default to equals
        value == pattern
    end
  end

  defp match_wildcard?(value, pattern) do
    # Convert wildcard pattern to regex
    regex_pattern =
      pattern
      # Escape special chars
      |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
      # Convert * to .*
      |> String.replace("*", ".*")

    regex_pattern = "^#{regex_pattern}$"

    case Regex.compile(regex_pattern, "i") do
      {:ok, regex} -> Regex.match?(regex, value)
      {:error, _} -> false
    end
  end

  defp compile_regex(pattern) do
    # Check cache first
    case get_cached_regex(pattern) do
      nil ->
        case Regex.compile(pattern) do
          {:ok, regex} = result ->
            cache_regex(pattern, regex)
            result

          error ->
            error
        end

      regex ->
        {:ok, regex}
    end
  end

  defp get_cached_regex(_pattern) do
    # TODO: Implement ETS caching
    nil
  end

  defp cache_regex(_pattern, _regex) do
    # TODO: Implement ETS caching
    :ok
  end

  defp normalize_headers(headers) do
    HttpUtils.normalize_headers(headers)
  end

  @doc """
  Initializes the ETS cache for compiled patterns.
  Should be called on application startup.
  """
  def init_cache do
    # Create ETS table if it doesn't exist
    case :ets.info(:test_pattern_cache) do
      :undefined ->
        :ets.new(:test_pattern_cache, [:set, :public, :named_table])
        :ok

      _ ->
        :ok
    end
  end

  @doc """
  Clears the pattern cache.
  """
  def clear_cache do
    case :ets.info(:test_pattern_cache) do
      :undefined ->
        :ok

      _ ->
        :ets.delete_all_objects(:test_pattern_cache)
        :ok
    end
  end
end
