defmodule ReactiveProxy.Proxy.HttpUtils do
  @moduledoc """
  Shared HTTP utility functions for URL building, query parsing, and request handling.
  Consolidates duplicate code patterns across the routing rules system.
  """

  @doc """
  Builds a URL from request components with consistent formatting.
  """
  def build_url(request) when is_map(request) do
    scheme = request[:scheme] || "http"
    host = get_host_from_request(request)
    port = extract_port_from_request(request)
    path = request[:path] || "/"
    query = request[:query_string]

    # Include port in URL if it's non-standard
    host_with_port =
      cond do
        scheme == "https" && port == 443 -> host
        scheme == "http" && port == 80 -> host
        port -> "#{host}:#{port}"
        true -> host
      end

    url = "#{scheme}://#{host_with_port}#{path}"
    if query && query != "", do: "#{url}?#{query}", else: url
  end

  @doc """
  Extracts host from various request formats with consistent priority.
  Returns only the hostname part, without port.
  """
  def get_host_from_request(request) do
    host_with_port =
      cond do
        host = request[:headers]["Host"] -> host
        host = request[:headers]["host"] -> host
        host = request[:host] -> host
        url = request[:url] -> extract_host_from_url(url)
        true -> "unknown"
      end

    # Strip port if present (e.g., "example.com:8080" -> "example.com")
    case parse_host_port(host_with_port) do
      {hostname, _port} when is_binary(hostname) -> hostname
      _ -> host_with_port
    end
  end

  @doc """
  Extracts host from URL string, handling ports appropriately.
  """
  def extract_host_from_url(url) when is_binary(url) do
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

  def extract_host_from_url(_), do: "unknown"

  @doc """
  Parses query string into a map with consistent URL decoding.
  """
  def parse_query_string(""), do: %{}

  def parse_query_string(query_string) when is_binary(query_string) do
    query_string
    |> String.split("&")
    |> Enum.reduce(%{}, fn param, acc ->
      case String.split(param, "=", parts: 2) do
        [key, value] ->
          Map.put(acc, URI.decode_www_form(key), URI.decode_www_form(value))

        [key] ->
          Map.put(acc, URI.decode_www_form(key), "")

        _ ->
          acc
      end
    end)
  end

  def parse_query_string(_), do: %{}

  @doc """
  Builds query string from parameter map.
  """
  def build_query_string(params) when params == %{}, do: ""

  def build_query_string(params) when is_map(params) do
    params
    |> Enum.map(fn {k, v} -> "#{URI.encode_www_form(k)}=#{URI.encode_www_form(v)}" end)
    |> Enum.join("&")
  end

  @doc """
  Normalizes headers to lowercase keys for consistent comparison.
  """
  def normalize_headers(headers) when is_map(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), v} end)
    |> Map.new()
  end

  def normalize_headers(headers) when is_list(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), v} end)
    |> Map.new()
  end

  def normalize_headers(_), do: %{}

  @doc """
  Parses host:port string into {host, port} tuple.
  """
  def parse_host_port(host_string) when is_binary(host_string) do
    case String.split(host_string, ":") do
      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} -> {host, port}
          _ -> {host_string, nil}
        end

      [host] ->
        {host, nil}
    end
  end

  def parse_host_port(_), do: {nil, nil}

  @doc """
  Extracts port from request with fallback hierarchy.
  Returns default port based on scheme if no port is explicitly provided.
  """
  def extract_port_from_request(request) do
    cond do
      # Explicit port in request takes precedence
      port = request[:port] ->
        port

      # Try to extract from Host header directly (before stripping)
      host_header = request[:headers]["Host"] || request[:headers]["host"] ->
        case extract_port_from_host(host_header) do
          nil ->
            # No port in host string, use default based on scheme
            case request[:scheme] do
              "https" -> 443
              "http" -> 80
              _ -> nil
            end

          port ->
            port
        end

      # Try to extract from URL if present
      url = request[:url] ->
        case URI.parse(url) do
          %URI{port: port} when is_integer(port) -> port
          %URI{scheme: "https"} -> 443
          %URI{scheme: "http"} -> 80
          _ -> nil
        end

      # Last resort: check scheme for defaults
      scheme = request[:scheme] ->
        case scheme do
          "https" -> 443
          "http" -> 80
          _ -> nil
        end

      true ->
        nil
    end
  end

  @doc """
  Extracts port from host string (e.g., "example.com:8080" -> 8080).
  """
  def extract_port_from_host(host) when is_binary(host) do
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

  def extract_port_from_host(_), do: nil

  @doc """
  Generates a unique request ID with timestamp for tracking.
  """
  def generate_request_id do
    "req-#{System.unique_integer([:positive])}-#{System.system_time(:millisecond)}"
  end

  @doc """
  Resolves variable placeholders in strings with request data.
  """
  def resolve_variables(value, data) when is_binary(value) do
    value
    |> String.replace("${client_ip}", fn _ -> data[:client_ip] || "unknown" end)
    |> String.replace("${request_id}", fn _ -> data[:request_id] || generate_request_id() end)
    |> String.replace("${timestamp}", fn _ -> to_string(System.system_time(:second)) end)
    |> String.replace("${method}", fn _ -> data[:method] || "GET" end)
    |> String.replace("${path}", fn _ -> data[:path] || "/" end)
  end

  def resolve_variables(value, _data), do: value
end
