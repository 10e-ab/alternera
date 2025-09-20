defmodule ReactiveProxy.Proxy.RoutingRuleTransformer do
  @moduledoc """
  Applies transformations to requests and responses based on routing rules.
  Handles URL rewriting, header manipulation, and other transformations.
  """

  require Logger

  @doc """
  Applies request transformations from matching rules to the request.
  Rules are applied in order (by priority).
  """
  def apply_request_transformations(request, rules) do
    Enum.reduce(rules, request, fn rule, acc_request ->
      transformations = rule.request_transformations || %{}
      apply_transformations(acc_request, transformations, :request)
    end)
  end

  @doc """
  Applies response transformations from matching rules to the response.
  """
  def apply_response_transformations(response, rules) do
    Enum.reduce(rules, response, fn rule, acc_response ->
      transformations = rule.response_transformations || %{}
      apply_transformations(acc_response, transformations, :response)
    end)
  end

  # Private Functions

  defp apply_transformations(data, transformations, _type) when transformations == %{}, do: data

  defp apply_transformations(data, transformations, type) when is_list(transformations) do
    # Handle array of transformation objects
    Enum.reduce(transformations, data, fn transformation, acc ->
      case transformation["type"] || transformation[:type] do
        "url" -> apply_url_transformations(acc, transformation)
        "headers" -> apply_header_transformations(acc, transformation, type)
        "path" -> apply_path_transformations(acc, transformation)
        "query" -> apply_query_transformations(acc, transformation)
        "body" -> apply_body_transformations(acc, transformation)
        "rewrite_host" -> apply_url_transformations(acc, transformation)
        _ -> acc
      end
    end)
  rescue
    error ->
      Logger.error("Error applying transformations: #{inspect(error)}")
      data
  end

  defp apply_transformations(data, transformations, type) when is_map(transformations) do
    # Handle legacy map format
    data
    |> apply_url_transformations(transformations["url"] || transformations[:url])
    |> apply_header_transformations(transformations["headers"] || transformations[:headers], type)
    |> apply_path_transformations(transformations["path"] || transformations[:path])
    |> apply_query_transformations(transformations["query"] || transformations[:query])
    |> apply_body_transformations(transformations["body"] || transformations[:body])
  rescue
    error ->
      Logger.error("Error applying transformations: #{inspect(error)}")
      data
  end

  defp apply_transformations(data, _, _), do: data

  # URL Transformations

  defp apply_url_transformations(request, nil), do: request

  defp apply_url_transformations(request, %{
         "type" => "rewrite_host",
         "target_host" => target_host
       }) do
    rewrite_host(request, target_host)
  end

  defp apply_url_transformations(request, %{type: "rewrite_host", target_host: target_host}) do
    rewrite_host(request, target_host)
  end

  defp apply_url_transformations(request, %{"type" => "rewrite_url", "target_url" => target_url}) do
    rewrite_url(request, target_url)
  end

  defp apply_url_transformations(request, %{type: "rewrite_url", target_url: target_url}) do
    rewrite_url(request, target_url)
  end

  defp apply_url_transformations(request, _), do: request

  defp rewrite_host(request, target_host) do
    # Parse current URL
    current_url = build_url(request)
    uri = URI.parse(current_url)

    # Parse target host (may include port)
    {new_host, new_port} = parse_host_port(target_host)

    # Build new URL with target host
    new_uri = %{uri | host: new_host, port: new_port}

    new_url = URI.to_string(new_uri)

    request
    |> Map.put(:url, new_url)
    |> Map.put(:host, new_host)
    |> Map.put(:port, new_port)
    |> update_in([:headers], fn headers ->
      Map.put(headers || %{}, "Host", target_host)
    end)
  end

  defp rewrite_url(request, target_url) do
    uri = URI.parse(target_url)

    request
    |> Map.put(:url, target_url)
    |> Map.put(:scheme, uri.scheme || "http")
    |> Map.put(:host, uri.host)
    |> Map.put(:port, uri.port)
    |> Map.put(:path, uri.path || "/")
    |> Map.put(:query_string, uri.query)
    |> update_in([:headers], fn headers ->
      host_with_port =
        if uri.port && uri.port not in [80, 443] do
          "#{uri.host}:#{uri.port}"
        else
          uri.host
        end

      Map.put(headers || %{}, "Host", host_with_port)
    end)
  end

  # Header Transformations

  defp apply_header_transformations(data, nil, _type), do: data

  defp apply_header_transformations(data, header_transforms, _type) do
    headers = data[:headers] || %{}

    headers =
      headers
      |> add_headers(header_transforms["add"] || header_transforms[:add], data)
      |> remove_headers(header_transforms["remove"] || header_transforms[:remove])
      |> modify_headers(header_transforms["modify"] || header_transforms[:modify], data)

    Map.put(data, :headers, headers)
  end

  defp add_headers(headers, nil, _data), do: headers

  defp add_headers(headers, additions, data) when is_map(additions) do
    Enum.reduce(additions, headers, fn {name, value}, acc ->
      resolved_value = resolve_variables(value, data)
      Map.put(acc, name, resolved_value)
    end)
  end

  defp remove_headers(headers, nil), do: headers

  defp remove_headers(headers, removals) when is_list(removals) do
    Enum.reduce(removals, headers, fn name, acc ->
      # Case-insensitive removal
      key_to_remove =
        acc
        |> Map.keys()
        |> Enum.find(fn k -> String.downcase(to_string(k)) == String.downcase(name) end)

      if key_to_remove, do: Map.delete(acc, key_to_remove), else: acc
    end)
  end

  defp modify_headers(headers, nil, _data), do: headers

  defp modify_headers(headers, modifications, data) when is_map(modifications) do
    Enum.reduce(modifications, headers, fn {name, new_value}, acc ->
      # Find existing header (case-insensitive)
      existing_key =
        acc
        |> Map.keys()
        |> Enum.find(fn k -> String.downcase(to_string(k)) == String.downcase(name) end)

      if existing_key do
        resolved_value = resolve_variables(new_value, data)

        acc
        |> Map.delete(existing_key)
        |> Map.put(name, resolved_value)
      else
        acc
      end
    end)
  end

  # Path Transformations

  defp apply_path_transformations(request, nil), do: request

  defp apply_path_transformations(request, %{"type" => "prefix", "add" => prefix}) do
    current_path = request[:path] || "/"
    new_path = "#{prefix}#{current_path}"
    Map.put(request, :path, new_path)
  end

  defp apply_path_transformations(request, %{"type" => "strip", "remove" => prefix}) do
    current_path = request[:path] || "/"

    new_path =
      if String.starts_with?(current_path, prefix) do
        String.replace_prefix(current_path, prefix, "") || "/"
      else
        current_path
      end

    Map.put(request, :path, new_path)
  end

  defp apply_path_transformations(request, %{"type" => "rewrite", "new_path" => new_path}) do
    Map.put(request, :path, new_path)
  end

  defp apply_path_transformations(request, _), do: request

  # Query Transformations

  defp apply_query_transformations(request, nil), do: request

  defp apply_query_transformations(request, query_transforms) do
    current_query = parse_query_string(request[:query_string] || "")

    new_query =
      current_query
      |> add_query_params(query_transforms["add"] || query_transforms[:add])
      |> remove_query_params(query_transforms["remove"] || query_transforms[:remove])
      |> modify_query_params(query_transforms["modify"] || query_transforms[:modify])

    query_string = build_query_string(new_query)
    Map.put(request, :query_string, query_string)
  end

  defp add_query_params(params, nil), do: params

  defp add_query_params(params, additions) when is_map(additions) do
    Map.merge(params, additions)
  end

  defp remove_query_params(params, nil), do: params

  defp remove_query_params(params, removals) when is_list(removals) do
    Enum.reduce(removals, params, &Map.delete(&2, &1))
  end

  defp modify_query_params(params, nil), do: params

  defp modify_query_params(params, modifications) when is_map(modifications) do
    Map.merge(params, modifications)
  end

  # Body Transformations (placeholder for future implementation)

  defp apply_body_transformations(data, nil), do: data

  defp apply_body_transformations(data, _body_transforms) do
    # TODO: Implement body transformations (JSON manipulation, etc.)
    data
  end

  # Helper Functions

  defp build_url(request) do
    scheme = request[:scheme] || "http"
    host = request[:headers]["Host"] || request[:host] || "localhost"
    path = request[:path] || "/"
    query = request[:query_string]

    url = "#{scheme}://#{host}#{path}"
    if query && query != "", do: "#{url}?#{query}", else: url
  end

  defp parse_host_port(host_string) do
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

  defp build_query_string(params) when params == %{}, do: ""

  defp build_query_string(params) do
    params
    |> Enum.map(fn {k, v} -> "#{URI.encode_www_form(k)}=#{URI.encode_www_form(v)}" end)
    |> Enum.join("&")
  end

  defp resolve_variables(value, data) when is_binary(value) do
    value
    |> String.replace("${client_ip}", fn _ -> data[:client_ip] || "unknown" end)
    |> String.replace("${request_id}", fn _ -> data[:request_id] || generate_request_id() end)
    |> String.replace("${timestamp}", fn _ -> to_string(System.system_time(:second)) end)
    |> String.replace("${method}", fn _ -> data[:method] || "GET" end)
    |> String.replace("${path}", fn _ -> data[:path] || "/" end)
  end

  defp resolve_variables(value, _data), do: value

  defp generate_request_id do
    "req-#{System.unique_integer([:positive])}"
  end
end
