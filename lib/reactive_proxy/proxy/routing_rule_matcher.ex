defmodule ReactiveProxy.Proxy.RoutingRuleMatcher do
  @moduledoc """
  Pattern matching logic for routing rules.
  Handles wildcard patterns, regex compilation, and condition evaluation.
  """

  require Logger
  alias ReactiveProxy.Proxy.HttpUtils

  @doc """
  Compiles a host pattern into a regex for efficient matching.
  Supports wildcards (*) and exact matches.
  Uses ETS cache to avoid recompilation.
  """
  def compile_pattern(pattern) when is_binary(pattern) do
    # Try to get from cache first
    case :ets.lookup(:routing_rules_cache, {:pattern, pattern}) do
      [{{:pattern, ^pattern}, compiled_regex}] ->
        compiled_regex

      [] ->
        # Compile and cache
        compiled = do_compile_pattern(pattern)
        :ets.insert(:routing_rules_cache, {{:pattern, pattern}, compiled})
        compiled
    end
  end

  def compile_pattern(_), do: nil

  @doc """
  Checks if a rule matches the given request.
  Evaluates both host pattern and additional conditions.
  """
  def matches?(rule, request) do
    host_match = host_matches?(rule, request)
    conditions_match = conditions_match?(rule, request)

    if not host_match do
      rule_name = if is_map(rule) and not is_struct(rule), do: rule[:name], else: rule.name

      Logger.debug(
        "Rule #{rule_name} - host mismatch: pattern=#{rule.host_pattern}, request_host=#{get_request_host(request)}:#{request[:port]}"
      )
    end

    if host_match and not conditions_match do
      rule_name = if is_map(rule) and not is_struct(rule), do: rule[:name], else: rule.name
      Logger.debug("Rule #{rule_name} - conditions mismatch")
    end

    host_match && conditions_match
  end

  @doc """
  Checks if the host pattern matches the request host.
  Handles patterns with explicit ports (e.g., "example.com:443").
  """
  def host_matches?(rule, request) do
    pattern = rule.host_pattern

    # Check if the pattern includes a port
    {pattern_host, pattern_port} = split_host_port(pattern)

    # Get request host (without port) and port separately
    request_host = get_request_host(request)
    request_port = request[:port] || HttpUtils.extract_port_from_request(request)

    # First check if the host part matches
    # Note: Don't use the pre-compiled pattern if we split off a port,
    # as it was compiled from the full pattern including port
    host_pattern_matches =
      if pattern_port do
        # Pattern had a port, so compile just the host part
        case compile_pattern(pattern_host) do
          %Regex{} = regex ->
            Regex.match?(regex, request_host)

          nil ->
            false
        end
      else
        # No port in pattern, can use the pre-compiled pattern
        case rule[:compiled_pattern] || compile_pattern(pattern_host) do
          %Regex{} = regex ->
            Regex.match?(regex, request_host)

          nil ->
            false
        end
      end

    # If host matches and pattern had a port, also check port
    if host_pattern_matches && pattern_port do
      request_port == pattern_port
    else
      host_pattern_matches
    end
  end

  # Helper to split host:port pattern
  defp split_host_port(pattern) when is_binary(pattern) do
    # Don't split if it's a regex pattern or wildcard without port
    if String.starts_with?(pattern, "^") || String.contains?(pattern, "*") do
      # For wildcards and regex, check if there's a port at the end
      case Regex.run(~r/^(.+):(\d+)$/, pattern) do
        [_, host, port_str] ->
          case Integer.parse(port_str) do
            {port, ""} -> {host, port}
            _ -> {pattern, nil}
          end

        _ ->
          {pattern, nil}
      end
    else
      # For exact matches, use the utility function
      HttpUtils.parse_host_port(pattern)
    end
  end

  defp split_host_port(_), do: {nil, nil}

  @doc """
  Evaluates all conditions in the rule against the request.
  """
  def conditions_match?(rule, request) do
    conditions = rule.conditions || []

    # Handle both array format (new) and map format (legacy)
    case conditions do
      conditions when is_list(conditions) ->
        # New format: array of condition objects
        Enum.all?(conditions, fn condition ->
          evaluate_condition_object(condition, request)
        end)

      conditions when is_map(conditions) ->
        # Legacy format: map with condition types as keys
        Enum.all?(conditions, fn {condition_type, condition_value} ->
          evaluate_condition(condition_type, condition_value, request)
        end)

      _ ->
        # No conditions means it matches
        true
    end
  end

  # Private Functions

  defp evaluate_condition_object(
         %{"type" => "path", "pattern" => pattern} = condition,
         request
       ) do
    request_path = request[:path] || "/"
    # Support both "operator" (from database) and "comparison" (legacy) fields
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    case comparison do
      "matches" ->
        # "matches" means wildcard matching
        pattern_regex = compile_wildcard_pattern(pattern)
        pattern_regex && Regex.match?(pattern_regex, request_path)

      "equals" ->
        # Normalize paths - ensure both have or don't have leading slash for comparison
        normalized_request_path = String.trim_leading(request_path, "/")
        normalized_pattern = String.trim_leading(pattern, "/")
        request_path == pattern || normalized_request_path == normalized_pattern

      "starts_with" ->
        normalized_request_path = String.trim_leading(request_path, "/")
        normalized_pattern = String.trim_leading(pattern, "/")

        String.starts_with?(request_path, pattern) ||
          String.starts_with?(normalized_request_path, normalized_pattern)

      "contains" ->
        String.contains?(request_path, pattern)

      "regex" ->
        case Regex.compile(pattern) do
          {:ok, regex} -> Regex.match?(regex, request_path)
          {:error, _} -> false
        end

      _ ->
        # Default to equals for unknown operators
        normalized_request_path = String.trim_leading(request_path, "/")
        normalized_pattern = String.trim_leading(pattern, "/")
        request_path == pattern || normalized_request_path == normalized_pattern
    end
  end

  defp evaluate_condition_object(
         %{"type" => "method", "value" => allowed_methods} = condition,
         request
       ) do
    # Handle both "value" and "comparison" fields
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")
    request_method = String.upcase(to_string(request[:method] || ""))
    methods = if is_list(allowed_methods), do: allowed_methods, else: [allowed_methods]

    case comparison do
      "equals" ->
        request_method in Enum.map(methods, &String.upcase/1)

      _ ->
        request_method in Enum.map(methods, &String.upcase/1)
    end
  end

  defp evaluate_condition_object(
         %{"type" => "headers"} = condition,
         request
       ) do
    # Support both "headers" and "header" type names
    pattern = Map.get(condition, "pattern") || Map.get(condition, "name")
    expected_value = Map.get(condition, "value")
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    request_headers = normalize_headers(request[:headers] || %{})

    case comparison do
      "exists" ->
        # Check if any header matching the pattern exists
        if String.contains?(pattern, "*") do
          # Wildcard pattern - check if any header matches
          pattern_prefix = String.replace(pattern, "*", "")
          normalized_prefix = String.downcase(pattern_prefix)

          Enum.any?(request_headers, fn {key, _value} ->
            String.starts_with?(key, normalized_prefix)
          end)
        else
          # Exact header name
          normalized_name = String.downcase(pattern)
          Map.has_key?(request_headers, normalized_name)
        end

      "equals" ->
        # Check if header matches pattern and has expected value
        if String.contains?(pattern, "*") do
          # Wildcard pattern - check if any matching header has the expected value
          pattern_prefix = String.replace(pattern, "*", "")
          normalized_prefix = String.downcase(pattern_prefix)

          Enum.any?(request_headers, fn {key, value} ->
            String.starts_with?(key, normalized_prefix) && value == expected_value
          end)
        else
          # Exact header name
          normalized_name = String.downcase(pattern)
          actual_value = Map.get(request_headers, normalized_name)
          actual_value == expected_value
        end

      _ ->
        # Default behavior
        if expected_value == nil do
          # Just check existence
          normalized_name = String.downcase(pattern)
          Map.has_key?(request_headers, normalized_name)
        else
          # Check value
          normalized_name = String.downcase(pattern)
          actual_value = Map.get(request_headers, normalized_name)
          actual_value == expected_value
        end
    end
  end

  defp evaluate_condition_object(
         %{"type" => "header"} = condition,
         request
       ) do
    # Delegate to headers handler
    evaluate_condition_object(Map.put(condition, "type", "headers"), request)
  end

  defp evaluate_condition_object(
         %{"type" => "query"} = condition,
         request
       ) do
    pattern = Map.get(condition, "pattern") || Map.get(condition, "name")
    expected_value = Map.get(condition, "value")
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    query_params = parse_query_string(request[:query_string] || "")

    case comparison do
      "exists" ->
        # Check if parameter exists
        Map.has_key?(query_params, pattern)

      "equals" ->
        # Check if parameter has expected value
        actual_value = Map.get(query_params, pattern)
        actual_value == expected_value

      _ ->
        # Default behavior
        actual_value = Map.get(query_params, pattern)

        case expected_value do
          nil -> Map.has_key?(query_params, pattern)
          value -> actual_value == value
        end
    end
  end

  defp evaluate_condition_object(
         %{"type" => "protocol", "value" => expected_protocol} = condition,
         request
       ) do
    comparison = Map.get(condition, "operator") || Map.get(condition, "comparison", "equals")

    # Try to extract scheme from URL if scheme field is not present
    request_scheme =
      if request[:scheme] do
        String.downcase(to_string(request[:scheme]))
      else
        # Try to extract from URL
        case request[:url] do
          url when is_binary(url) ->
            cond do
              String.starts_with?(url, "https://") -> "https"
              String.starts_with?(url, "http://") -> "http"
              true -> "http"
            end

          _ ->
            "http"
        end
      end

    case comparison do
      "equals" ->
        String.downcase(expected_protocol) == request_scheme

      _ ->
        String.downcase(expected_protocol) == request_scheme
    end
  end

  defp evaluate_condition_object(%{"type" => "port", "value" => expected_port}, request) do
    request_port = extract_port_from_request(request)

    case {expected_port, request_port} do
      {port, port} when is_integer(port) ->
        true

      {port_str, port} when is_binary(port_str) and is_integer(port) ->
        String.to_integer(port_str) == port

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp evaluate_condition_object(condition, _request) do
    Logger.debug("Unknown condition format: #{inspect(condition)}")
    # Unknown conditions don't block matching
    true
  end

  defp do_compile_pattern(pattern) do
    # Check if pattern is already in regex format (starts with ^)
    if String.starts_with?(pattern, "^") do
      case Regex.compile(pattern) do
        {:ok, regex} -> regex
        {:error, _} -> compile_wildcard_pattern(pattern)
      end
    else
      compile_wildcard_pattern(pattern)
    end
  end

  defp compile_wildcard_pattern(pattern) do
    # Escape special regex characters except *
    escaped =
      pattern
      |> String.replace(~r/([.+?^${}()|[\]\\])/, "\\\\\\1")
      # Convert * to regex .*
      |> String.replace("*", ".*")

    # Add anchors to ensure full match
    regex_pattern = "^#{escaped}$"

    # Case insensitive
    case Regex.compile(regex_pattern, "i") do
      {:ok, regex} ->
        regex

      {:error, reason} ->
        Logger.warning("Failed to compile pattern #{pattern}: #{inspect(reason)}")
        nil
    end
  end

  defp get_request_host(request) do
    HttpUtils.get_host_from_request(request)
  end

  defp evaluate_condition("method", allowed_methods, request) when is_list(allowed_methods) do
    request_method = String.upcase(to_string(request[:method] || ""))
    request_method in Enum.map(allowed_methods, &String.upcase/1)
  end

  defp evaluate_condition("method", allowed_method, request) when is_binary(allowed_method) do
    request_method = String.upcase(to_string(request[:method] || ""))
    request_method == String.upcase(allowed_method)
  end

  defp evaluate_condition("path", %{"pattern" => pattern, "type" => "regex"}, request) do
    request_path = request[:path] || "/"

    case Regex.compile(pattern) do
      {:ok, regex} -> Regex.match?(regex, request_path)
      {:error, _} -> false
    end
  end

  defp evaluate_condition("path", %{"pattern" => pattern, "type" => "prefix"}, request) do
    request_path = request[:path] || "/"
    String.starts_with?(request_path, pattern)
  end

  defp evaluate_condition("path", %{"pattern" => pattern, "type" => "exact"}, request) do
    request_path = request[:path] || "/"
    request_path == pattern
  end

  defp evaluate_condition("path", pattern, request) when is_binary(pattern) do
    # Default to prefix matching for backward compatibility
    request_path = request[:path] || "/"
    String.starts_with?(request_path, pattern)
  end

  defp evaluate_condition("headers", required_headers, request) when is_map(required_headers) do
    request_headers = normalize_headers(request[:headers] || %{})

    Enum.all?(required_headers, fn {header_name, expected_value} ->
      normalized_name = String.downcase(header_name)
      actual_value = Map.get(request_headers, normalized_name)

      case expected_value do
        nil -> Map.has_key?(request_headers, normalized_name)
        value -> actual_value == value
      end
    end)
  end

  defp evaluate_condition("query", required_params, request) when is_map(required_params) do
    query_params = parse_query_string(request[:query_string] || "")

    Enum.all?(required_params, fn {param_name, expected_value} ->
      actual_value = Map.get(query_params, param_name)

      case expected_value do
        nil -> Map.has_key?(query_params, param_name)
        value -> actual_value == value
      end
    end)
  end

  defp evaluate_condition("port", allowed_ports, request) when is_list(allowed_ports) do
    request_port = extract_port_from_request(request)
    request_port in allowed_ports
  end

  defp evaluate_condition("port", allowed_port, request) do
    request_port = extract_port_from_request(request)
    request_port == allowed_port
  end

  defp evaluate_condition("protocol", allowed_protocols, request)
       when is_list(allowed_protocols) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))
    request_scheme in Enum.map(allowed_protocols, &String.downcase/1)
  end

  defp evaluate_condition("protocol", allowed_protocol, request) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))
    String.downcase(allowed_protocol) == request_scheme
  end

  # Keep backward compatibility with "scheme"
  defp evaluate_condition("scheme", allowed_schemes, request) when is_list(allowed_schemes) do
    evaluate_condition("protocol", allowed_schemes, request)
  end

  defp evaluate_condition("scheme", allowed_scheme, request) do
    evaluate_condition("protocol", allowed_scheme, request)
  end

  # Catch-all for unknown conditions - log and skip
  defp evaluate_condition(condition_type, _value, _request) do
    Logger.debug("Unknown condition type: #{condition_type}")
    # Unknown conditions don't block matching
    true
  end

  defp normalize_headers(headers) do
    HttpUtils.normalize_headers(headers)
  end

  defp parse_query_string(query_string) do
    HttpUtils.parse_query_string(query_string)
  end

  defp extract_port_from_request(request) do
    HttpUtils.extract_port_from_request(request)
  end
end
