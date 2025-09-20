defmodule ReactiveProxy.Proxy.RoutingRuleMatcher do
  @moduledoc """
  Pattern matching logic for routing rules.
  Handles wildcard patterns, regex compilation, and condition evaluation.
  """

  require Logger

  @doc """
  Compiles a host pattern into a regex for efficient matching.
  Supports wildcards (*) and exact matches.
  """
  def compile_pattern(pattern) when is_binary(pattern) do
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

  def compile_pattern(_), do: nil

  @doc """
  Checks if a rule matches the given request.
  Evaluates both host pattern and additional conditions.
  """
  def matches?(rule, request) do
    host_matches?(rule, request) && conditions_match?(rule, request)
  end

  @doc """
  Checks if the host pattern matches the request host.
  """
  def host_matches?(rule, request) do
    request_host = get_request_host(request)

    case rule[:compiled_pattern] || compile_pattern(rule.host_pattern) do
      %Regex{} = regex ->
        Regex.match?(regex, request_host)

      nil ->
        false
    end
  end

  @doc """
  Evaluates all conditions in the rule against the request.
  """
  def conditions_match?(rule, request) do
    conditions = rule.conditions || %{}

    Enum.all?(conditions, fn {condition_type, condition_value} ->
      evaluate_condition(condition_type, condition_value, request)
    end)
  end

  # Private Functions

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
    # Try different sources for the host
    cond do
      host = request[:headers]["Host"] -> host
      host = request[:headers]["host"] -> host
      host = request[:host] -> host
      url = request[:url] -> extract_host_from_url(url)
      true -> "unknown"
    end
  end

  defp extract_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host, port: port} when not is_nil(host) ->
        if port && port not in [80, 443] do
          "#{host}:#{port}"
        else
          host
        end

      _ ->
        "unknown"
    end
  end

  defp extract_host_from_url(_), do: "unknown"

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

  defp evaluate_condition("scheme", allowed_schemes, request) when is_list(allowed_schemes) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))
    request_scheme in Enum.map(allowed_schemes, &String.downcase/1)
  end

  defp evaluate_condition("scheme", allowed_scheme, request) do
    request_scheme = String.downcase(to_string(request[:scheme] || "http"))
    String.downcase(allowed_scheme) == request_scheme
  end

  # Catch-all for unknown conditions - log and skip
  defp evaluate_condition(condition_type, _value, _request) do
    Logger.debug("Unknown condition type: #{condition_type}")
    # Unknown conditions don't block matching
    true
  end

  defp normalize_headers(headers) when is_map(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), v} end)
    |> Map.new()
  end

  defp normalize_headers(_), do: %{}

  defp parse_query_string(""), do: %{}

  defp parse_query_string(query_string) do
    query_string
    |> String.split("&")
    |> Enum.reduce(%{}, fn param, acc ->
      case String.split(param, "=", parts: 2) do
        [key, value] -> Map.put(acc, URI.decode_www_form(key), URI.decode_www_form(value))
        [key] -> Map.put(acc, URI.decode_www_form(key), "")
        _ -> acc
      end
    end)
  end

  defp extract_port_from_request(request) do
    cond do
      port = request[:port] -> port
      host = get_request_host(request) -> extract_port_from_host(host)
      true -> nil
    end
  end

  defp extract_port_from_host(host) do
    case String.split(host, ":") do
      [_hostname, port] ->
        case Integer.parse(port) do
          {port_num, ""} -> port_num
          _ -> nil
        end

      _ ->
        nil
    end
  end
end
