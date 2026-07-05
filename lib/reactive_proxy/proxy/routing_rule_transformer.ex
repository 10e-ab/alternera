defmodule ReactiveProxy.Proxy.RoutingRuleTransformer do
  @moduledoc """
  Applies transformations to requests and responses based on routing rules.
  Handles URL rewriting, header manipulation, and other transformations.
  """

  require Logger
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.RoutingRules.Transformation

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
    # Determine if we're working with a Response struct
    is_response_struct = match?(%Response{}, response)

    # Convert Response struct to map format for transformations
    response_map =
      case response do
        %Response{} = resp ->
          %{
            headers: resp.headers,
            status: resp.status,
            body: resp.body
          }

        other ->
          other
      end

    # Apply transformations, passing the response type
    transformed =
      Enum.reduce(rules, response_map, fn rule, acc_response ->
        transformations = rule.response_transformations || %{}
        response_type = if is_response_struct, do: :response_struct, else: :response
        apply_transformations(acc_response, transformations, response_type)
      end)

    # Convert back to Response struct if needed
    case response do
      %Response{} ->
        Logger.debug(
          "Converting back to Response struct. Transformed headers: #{inspect(transformed.headers)}"
        )

        updated_response = %{response | headers: transformed.headers}
        Logger.debug("Final Response struct headers: #{inspect(updated_response.headers)}")
        updated_response

      _ ->
        transformed
    end
  end

  # Private Functions

  defp apply_transformations(data, transformations, _type) when transformations == %{}, do: data

  defp apply_transformations(data, transformations, type) when is_list(transformations) do
    apply_list_transformations(data, transformations, type)
  rescue
    error ->
      Logger.error("Error applying transformations: #{inspect(error)}")
      data
  end

  defp apply_transformations(data, transformations, type) when is_map(transformations) do
    apply_map_transformations(data, transformations, type)
  rescue
    error ->
      Logger.error("Error applying transformations: #{inspect(error)}")
      data
  end

  defp apply_transformations(data, _, _), do: data

  defp apply_list_transformations(data, transformations, type) do
    Enum.reduce(transformations, data, fn transformation, acc ->
      apply_single_transformation(acc, transformation, type)
    end)
  end

  defp apply_single_transformation(data, transformation, type) do
    transformation_type = transformation["type"] || transformation[:type]
    dispatch_transformation(data, transformation_type, transformation, type)
  end

  defp dispatch_transformation(data, "url", transformation, _type),
    do: apply_url_transformations(data, transformation)

  defp dispatch_transformation(data, "headers", transformation, type),
    do: apply_header_transformations(data, transformation, type)

  defp dispatch_transformation(data, "path", transformation, _type),
    do: apply_path_transformations(data, transformation)

  defp dispatch_transformation(data, "rewrite", transformation, _type),
    do: apply_path_transformations(data, transformation)

  defp dispatch_transformation(data, "query", transformation, _type),
    do: apply_query_transformations(data, transformation)

  defp dispatch_transformation(data, "body", transformation, _type),
    do: apply_body_transformations(data, transformation)

  defp dispatch_transformation(data, "rewrite_host", transformation, _type),
    do: apply_url_transformations(data, transformation)

  defp dispatch_transformation(data, "protocol", transformation, _type),
    do: apply_protocol_transformation(data, transformation)

  defp dispatch_transformation(data, _unknown_type, _transformation, _type), do: data

  defp apply_map_transformations(data, transformations, type) do
    data
    |> apply_url_transformations(transformations["url"] || transformations[:url])
    |> apply_header_transformations(transformations["headers"] || transformations[:headers], type)
    |> apply_path_transformations(transformations["path"] || transformations[:path])
    |> apply_query_transformations(transformations["query"] || transformations[:query])
    |> apply_body_transformations(transformations["body"] || transformations[:body])
  end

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

  # Protocol Transformations

  defp apply_protocol_transformation(request, %{
         "type" => "protocol",
         "target_protocol" => target_protocol
       }) do
    rewrite_protocol(request, target_protocol)
  end

  defp apply_protocol_transformation(request, %{
         type: "protocol",
         target_protocol: target_protocol
       }) do
    rewrite_protocol(request, target_protocol)
  end

  defp apply_protocol_transformation(request, _), do: request

  defp rewrite_protocol(request, target_protocol) when target_protocol in ["http", "https"] do
    current_host = request[:host] || HttpUtils.get_host_from_request(request)
    current_path = request[:path] || extract_path_from_url(request[:url]) || "/"
    current_query = request[:query_string] || extract_query_from_url(request[:url])
    current_port = request[:port] || HttpUtils.extract_port_from_request(request)

    new_port = adjust_port_for_protocol(target_protocol, current_port)

    updated_request =
      request
      |> Map.put(:scheme, target_protocol)
      |> Map.put(:port, new_port)
      |> Map.put(:path, current_path)
      |> Map.put(:query_string, current_query)
      |> Map.put(:host, current_host)

    new_url = HttpUtils.build_url(updated_request)
    Map.put(updated_request, :url, new_url)
  end

  defp rewrite_protocol(request, _), do: request

  defp adjust_port_for_protocol("https", 80), do: 443
  defp adjust_port_for_protocol("http", 443), do: 80
  defp adjust_port_for_protocol(_protocol, port), do: port

  defp rewrite_host(request, target_host) do
    current_scheme = request[:scheme] || extract_scheme_from_url(request[:url]) || "http"
    current_path = request[:path] || extract_path_from_url(request[:url]) || "/"
    current_query = request[:query_string] || extract_query_from_url(request[:url])

    {new_hostname, new_port} = HttpUtils.parse_host_port(target_host)
    new_scheme = determine_scheme_for_host(new_hostname, new_port, current_scheme)
    host_value = if new_port, do: target_host, else: new_hostname
    # Replace the Host header's value, preserving whatever case the client
    # sent (e.g. lowercase "host"). A plain `Map.put(headers, "Host", _)`
    # leaves the pre-existing key in place (map keys are case-sensitive; HTTP
    # header names are not) AND rewrites the casing — the two keys then coalesce
    # on the wire into `Host: old, new` (RFC 7230 §3.2.2). We never manipulate
    # header casing, so reuse the existing key.
    updated_headers = put_header_preserving_case(request[:headers] || %{}, "Host", target_host)

    updated_request =
      request
      |> Map.put(:host, host_value)
      |> Map.put(:port, new_port)
      |> Map.put(:scheme, new_scheme)
      |> Map.put(:path, current_path)
      |> Map.put(:query_string, current_query)
      |> Map.put(:headers, updated_headers)

    new_url = HttpUtils.build_url(updated_request)
    Map.put(updated_request, :url, new_url)
  end

  # Decide the upstream scheme after a host rewrite.
  #
  # An unambiguous TLS port (443 or an `x443` port like 8443) always implies
  # HTTPS. Otherwise PRESERVE the inbound scheme rather than guessing. The
  # previous behaviour forced internal hosts on non-443 ports to plaintext
  # `http`, which silently downgraded an inbound-HTTPS request and broke TLS
  # listeners on ports like 8112 (e.g. a local Mule HTTPS listener) — the
  # connection would succeed at TCP level then be closed when the proxy spoke
  # plaintext to a TLS port. Preserving the scheme keeps `https` for
  # `localhost:8112` while a genuinely plaintext local server still works: an
  # inbound `http` request keeps `http`. External hosts are unchanged.
  defp determine_scheme_for_host(hostname, port, current_scheme) do
    if internal_host?(hostname) do
      if https_port?(port), do: "https", else: current_scheme
    else
      current_scheme
    end
  end

  defp internal_host?(hostname) do
    hostname == "localhost" or
      String.ends_with?(hostname, ".internal") or
      String.ends_with?(hostname, ".local")
  end

  defp https_port?(nil), do: false
  defp https_port?(443), do: true
  defp https_port?(port) when port > 8000, do: rem(port, 1000) == 443
  defp https_port?(_port), do: false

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

  defp apply_header_transformations(data, header_transforms, type) do
    headers = data[:headers] || %{}

    Logger.debug("Applying header transformations. Original headers: #{inspect(headers)}")
    Logger.debug("Header transforms: #{inspect(header_transforms)}")

    headers =
      headers
      |> add_headers(header_transforms["add"] || header_transforms[:add], data, type)
      # "set" is like "add" but explicitly sets the header (add also overwrites, so same behavior)
      |> set_headers(header_transforms["set"] || header_transforms[:set], data, type)
      |> remove_headers(header_transforms["remove"] || header_transforms[:remove])
      |> modify_headers(header_transforms["modify"] || header_transforms[:modify], data, type)

    Logger.debug("Headers after transformation: #{inspect(headers)}")

    Map.put(data, :headers, headers)
  end

  defp add_headers(headers, nil, _data, _type), do: headers

  defp add_headers(headers, additions, data, type) when is_map(additions) do
    Enum.reduce(additions, headers, fn {name, value}, acc ->
      resolved_value = HttpUtils.resolve_variables(value, data)
      # For Response struct headers, wrap in list to match expected header format
      # For plain response or request headers, keep as string
      header_value = if type == :response_struct, do: [resolved_value], else: resolved_value
      Map.put(acc, name, header_value)
    end)
  end

  # "set" unconditionally sets a header value (same as "add" but more explicit semantically)
  # Unlike "modify" which only changes existing headers, "set" creates the header if it doesn't exist
  defp set_headers(headers, nil, _data, _type), do: headers

  defp set_headers(headers, settings, data, type) when is_map(settings) do
    Enum.reduce(settings, headers, fn {name, value}, acc ->
      resolved_value = HttpUtils.resolve_variables(value, data)
      header_value = if type == :response_struct, do: [resolved_value], else: resolved_value
      # Case-insensitive: remove any existing header with this name before setting
      normalized_name = String.downcase(to_string(name))

      key_to_remove =
        acc
        |> Map.keys()
        |> Enum.find(fn k -> String.downcase(to_string(k)) == normalized_name end)

      acc = if key_to_remove, do: Map.delete(acc, key_to_remove), else: acc
      Map.put(acc, name, header_value)
    end)
  end

  # Replace a header's VALUE while preserving the original header-name case
  # the client sent — we never rewrite header casing. If a header of this name
  # already exists (matched case-insensitively) reuse its EXACT key; only when
  # none exists do we add it under `name`. This avoids leaving BOTH "host" and
  # "Host" in the map (which coalesce on the wire into `Host: old, new`,
  # RFC 7230 §3.2.2) without touching the casing.
  defp put_header_preserving_case(headers, name, value) do
    normalized = String.downcase(to_string(name))

    case Enum.find(Map.keys(headers), fn k -> String.downcase(to_string(k)) == normalized end) do
      nil -> Map.put(headers, name, value)
      existing_key -> Map.put(headers, existing_key, value)
    end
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

  defp modify_headers(headers, nil, _data, _type), do: headers

  defp modify_headers(headers, modifications, data, type) when is_map(modifications) do
    Enum.reduce(modifications, headers, fn {name, new_value}, acc ->
      # Find existing header (case-insensitive)
      existing_key =
        acc
        |> Map.keys()
        |> Enum.find(fn k -> String.downcase(to_string(k)) == String.downcase(name) end)

      if existing_key do
        resolved_value = HttpUtils.resolve_variables(new_value, data)

        # For Response struct headers, wrap in list; for plain response or request headers, keep as string
        header_value = if type == :response_struct, do: [resolved_value], else: resolved_value

        acc
        |> Map.delete(existing_key)
        |> Map.put(name, header_value)
      else
        acc
      end
    end)
  end

  # Path Transformations - all clauses grouped together

  defp apply_path_transformations(request, nil), do: request

  # New format with action parameter
  defp apply_path_transformations(
         request,
         %{"type" => "path", "action" => action} = transformation
       ) do
    apply_path_action(request, action, transformation["value"])
  end

  # Legacy format for backward compatibility
  defp apply_path_transformations(request, %{"type" => "prefix", "add" => prefix}) do
    current_path = request[:path] || "/"
    new_path = "#{prefix}#{current_path}"

    request
    |> Map.put(:path, new_path)
    |> update_url_with_path(new_path)
  end

  defp apply_path_transformations(request, %{"type" => "strip", "remove" => prefix}) do
    current_path = request[:path] || "/"

    new_path =
      if String.starts_with?(current_path, prefix) do
        String.replace_prefix(current_path, prefix, "") || "/"
      else
        current_path
      end

    request
    |> Map.put(:path, new_path)
    |> update_url_with_path(new_path)
  end

  defp apply_path_transformations(request, %{"type" => "rewrite", "new_path" => new_path}) do
    # Ensure the new path starts with /
    normalized_new_path =
      if String.starts_with?(new_path, "/") do
        new_path
      else
        "/" <> new_path
      end

    # Update both path and URL to ensure the change is reflected
    updated_request = Map.put(request, :path, normalized_new_path)

    # Rebuild the URL with the new path
    if updated_request[:url] do
      uri = URI.parse(updated_request.url)
      new_url = %{uri | path: normalized_new_path} |> URI.to_string()
      Map.put(updated_request, :url, new_url)
    else
      updated_request
    end
  end

  defp apply_path_transformations(request, _), do: request

  # Path transformation helper functions
  defp apply_path_action(request, "prefix", value) do
    prefix = value || ""
    current_path = request[:path] || "/"
    new_path = "#{prefix}#{current_path}"
    update_request_path(request, new_path)
  end

  defp apply_path_action(request, "strip_prefix", value) do
    prefix = value || ""
    current_path = request[:path] || "/"

    new_path =
      if String.starts_with?(current_path, prefix) do
        String.replace_prefix(current_path, prefix, "") || "/"
      else
        current_path
      end

    update_request_path(request, new_path)
  end

  defp apply_path_action(request, "rewrite", value) do
    new_path = value || "/"
    normalized_new_path = normalize_path(new_path)
    update_request_path(request, normalized_new_path)
  end

  defp apply_path_action(request, _action, _value), do: request

  defp normalize_path(path) when is_binary(path) do
    if String.starts_with?(path, "/"), do: path, else: "/" <> path
  end

  defp update_request_path(request, new_path) do
    request
    |> Map.put(:path, new_path)
    |> update_url_with_path(new_path)
  end

  # Helper to update URL when path changes
  defp update_url_with_path(request, new_path) do
    if request[:url] do
      uri = URI.parse(request.url)
      new_url = %{uri | path: new_path} |> URI.to_string()
      Map.put(request, :url, new_url)
    else
      request
    end
  end

  # Query Transformations

  defp apply_query_transformations(request, nil), do: request

  defp apply_query_transformations(request, query_transforms) do
    current_query = HttpUtils.parse_query_string(request[:query_string] || "")

    new_query =
      current_query
      |> add_query_params(query_transforms["add"] || query_transforms[:add])
      |> remove_query_params(query_transforms["remove"] || query_transforms[:remove])
      |> modify_query_params(query_transforms["modify"] || query_transforms[:modify])

    query_string = HttpUtils.build_query_string(new_query)

    # Update both query_string and URL to reflect changes
    updated_request = Map.put(request, :query_string, query_string)

    if updated_request[:url] do
      uri = URI.parse(updated_request.url)

      new_url =
        %{uri | query: if(query_string == "", do: nil, else: query_string)} |> URI.to_string()

      Map.put(updated_request, :url, new_url)
    else
      updated_request
    end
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

  # Body Transformations

  defp apply_body_transformations(data, nil), do: data

  defp apply_body_transformations(data, body_transforms) do
    body = Map.get(data, :body, "")
    body_string = normalize_body_to_string(body)
    action = body_transforms["action"] || body_transforms[:action]
    updated_body = apply_body_action(action, body_string, body_transforms)
    Map.put(data, :body, updated_body)
  end

  # Dispatch body transformation actions to specific handlers
  defp apply_body_action("replace", _body, transforms), do: get_transform_value(transforms)
  defp apply_body_action("append", body, transforms), do: body <> get_transform_value(transforms)
  defp apply_body_action("prepend", body, transforms), do: get_transform_value(transforms) <> body

  defp apply_body_action("regex_replace", body, transforms),
    do: apply_regex_replace(body, transforms)

  defp apply_body_action("json_set", body, transforms), do: apply_json_set(body, transforms)
  defp apply_body_action("json_remove", body, transforms), do: apply_json_remove(body, transforms)
  defp apply_body_action("json_merge", body, transforms), do: apply_json_merge(body, transforms)
  defp apply_body_action("xml_set", body, transforms), do: apply_xml_set(body, transforms)
  defp apply_body_action("xml_remove", body, transforms), do: apply_xml_remove(body, transforms)

  defp apply_body_action("xml_add_element", body, transforms),
    do: apply_xml_add_element(body, transforms)

  defp apply_body_action("xml_set_attribute", body, transforms),
    do: apply_xml_set_attribute(body, transforms)

  defp apply_body_action(_, body, _transforms), do: body

  defp apply_regex_replace(body_string, transforms) do
    pattern = transforms["pattern"] || transforms[:pattern]
    replacement = transforms["replacement"] || transforms[:replacement] || ""

    case ReactiveProxy.RegexCache.compile(pattern) do
      {:ok, regex} -> Regex.replace(regex, body_string, replacement)
      {:error, _} -> body_string
    end
  end

  defp get_transform_value(transforms) do
    transforms["value"] || transforms[:value] || ""
  end

  defp normalize_body_to_string(body) when is_binary(body), do: body
  defp normalize_body_to_string(body) when is_map(body), do: Jason.encode!(body)
  defp normalize_body_to_string(body) when is_list(body), do: Jason.encode!(body)
  defp normalize_body_to_string(nil), do: ""
  defp normalize_body_to_string(body), do: to_string(body)

  # A body transform that raises must not fail silently — otherwise the operator's
  # rule appears to do nothing with no trace. Log it (the body is left unchanged so
  # the failure stays isolated to this one transform) instead of swallowing it.
  defp log_body_transform_failure(transform, error) do
    Logger.warning("Body transform #{transform} raised; body left unchanged: #{inspect(error)}")
  end

  defp apply_json_set(body_string, transforms) do
    field = transforms["field"] || transforms[:field]
    value = transforms["value"] || transforms[:value]

    case Jason.decode(body_string) do
      {:ok, json} when is_map(json) ->
        # Handle nested fields with dot notation (e.g., "user.name")
        updated_json = set_nested_field(json, field, value)
        Jason.encode!(updated_json)

      _ ->
        # Not valid JSON, return unchanged
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("json_set", error)
      body_string
  end

  defp apply_json_remove(body_string, transforms) do
    field = transforms["field"] || transforms[:field]

    case Jason.decode(body_string) do
      {:ok, json} when is_map(json) ->
        # Handle nested fields with dot notation
        updated_json = remove_nested_field(json, field)
        Jason.encode!(updated_json)

      _ ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("json_remove", error)
      body_string
  end

  defp apply_json_merge(body_string, transforms) do
    value = transforms["value"] || transforms[:value]

    merge_data =
      cond do
        is_map(value) -> value
        is_binary(value) -> decode_merge_value(value)
        true -> %{}
      end

    case Jason.decode(body_string) do
      {:ok, json} when is_map(json) ->
        # Deep merge the two maps
        merged = deep_merge(json, merge_data)
        Jason.encode!(merged)

      _ ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("json_merge", error)
      body_string
  end

  # The merge value is operator-supplied. Decode it with the non-bang API and
  # handle failure explicitly (log + merge nothing) rather than letting an
  # invalid string raise into the catch-all rescue above.
  defp decode_merge_value(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) ->
        decoded

      {:ok, _non_map} ->
        %{}

      {:error, reason} ->
        Logger.warning("json_merge value is not valid JSON; merging nothing: #{inspect(reason)}")

        %{}
    end
  end

  defp set_nested_field(map, field, value) when is_binary(field) do
    keys = String.split(field, ".")
    set_nested_field(map, keys, value)
  end

  defp set_nested_field(map, [key], value) do
    Map.put(map, key, value)
  end

  defp set_nested_field(map, [key | rest], value) do
    nested = Map.get(map, key, %{})

    updated_nested =
      if is_map(nested) do
        set_nested_field(nested, rest, value)
      else
        # Overwrite non-map values
        set_nested_field(%{}, rest, value)
      end

    Map.put(map, key, updated_nested)
  end

  defp remove_nested_field(map, field) when is_binary(field) do
    keys = String.split(field, ".")
    remove_nested_field(map, keys)
  end

  defp remove_nested_field(map, [key]) do
    Map.delete(map, key)
  end

  defp remove_nested_field(map, [key | rest]) do
    case Map.get(map, key) do
      nested when is_map(nested) ->
        Map.put(map, key, remove_nested_field(nested, rest))

      _ ->
        map
    end
  end

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn
      _key, left_val, right_val when is_map(left_val) and is_map(right_val) ->
        deep_merge(left_val, right_val)

      _key, _left_val, right_val ->
        right_val
    end)
  end

  defp deep_merge(_left, right), do: right

  # XML Transformations
  # Uses Erlang's :xmerl for parsing and modifying XML content.
  # Path format: "root/child/element" for nested elements

  defp apply_xml_set(body_string, transforms) do
    path = transforms["path"] || transforms[:path]
    value = transforms["value"] || transforms[:value] || ""

    case parse_xml(body_string) do
      {:ok, xml_doc} ->
        updated_doc = xml_set_text_at_path(xml_doc, path, value)
        xml_to_string(updated_doc)

      :error ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("xml_set", error)
      body_string
  end

  defp apply_xml_remove(body_string, transforms) do
    path = transforms["path"] || transforms[:path]

    case parse_xml(body_string) do
      {:ok, xml_doc} ->
        updated_doc = xml_remove_at_path(xml_doc, path)
        xml_to_string(updated_doc)

      :error ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("xml_remove", error)
      body_string
  end

  defp apply_xml_add_element(body_string, transforms) do
    path = transforms["path"] || transforms[:path]
    element_name = transforms["element"] || transforms[:element]
    value = transforms["value"] || transforms[:value]

    case parse_xml(body_string) do
      {:ok, xml_doc} ->
        updated_doc = xml_add_child_at_path(xml_doc, path, element_name, value)
        xml_to_string(updated_doc)

      :error ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("xml_add_element", error)
      body_string
  end

  defp apply_xml_set_attribute(body_string, transforms) do
    path = transforms["path"] || transforms[:path]
    attr_name = transforms["attribute"] || transforms[:attribute]
    value = transforms["value"] || transforms[:value] || ""

    case parse_xml(body_string) do
      {:ok, xml_doc} ->
        updated_doc = xml_set_attr_at_path(xml_doc, path, attr_name, value)
        xml_to_string(updated_doc)

      :error ->
        body_string
    end
  rescue
    error ->
      log_body_transform_failure("xml_set_attribute", error)
      body_string
  end

  defp parse_xml(xml_string) when is_binary(xml_string) do
    charlist = String.to_charlist(xml_string)

    case :xmerl_scan.string(charlist, quiet: true) do
      {xml_element, _rest} -> {:ok, xml_element}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp xml_to_string(xml_doc) do
    # Export XML back to string using xmerl's export
    # We need to use export/2 with the xml callback module
    result = :xmerl.export([xml_doc], :xmerl_xml)
    :erlang.iolist_to_binary(result)
  rescue
    error ->
      # Recoverable: xmerl export failed, fall back to manual string building.
      Logger.debug("xmerl export failed, using manual XML serialization: #{inspect(error)}")
      xml_element_to_string(xml_doc)
  end

  defp xml_element_to_string(
         {:xmlElement, name, _expanded, _nsinfo, _namespace, _parents, _pos, attributes, content,
          _language, _xmlbase, _elementdef}
       ) do
    tag = to_string(name)

    attrs_str =
      Enum.map_join(attributes, "", fn
        {:xmlAttribute, attr_name, _expanded, _nsinfo, _namespace, _parents, _pos, _lang,
         attr_value, _normalized} ->
          " #{attr_name}=\"#{escape_xml_attr(to_string(attr_value))}\""

        _ ->
          ""
      end)

    children_str = Enum.map_join(content, "", &xml_element_to_string/1)

    if children_str == "" and Enum.empty?(content) do
      "<#{tag}#{attrs_str}/>"
    else
      "<#{tag}#{attrs_str}>#{children_str}</#{tag}>"
    end
  end

  defp xml_element_to_string({:xmlText, _parents, _pos, _lang, text_value, _type}) do
    to_string(text_value)
  end

  defp xml_element_to_string(_), do: ""

  defp escape_xml_attr(str) do
    str
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp xml_set_text_at_path(xml_doc, path, value) when is_binary(path) do
    path_parts = String.split(path, "/")
    xml_set_text_at_path(xml_doc, path_parts, value)
  end

  defp xml_set_text_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef},
         [tag_name],
         value
       ) do
    if to_string(name) == tag_name do
      # This is the target element - replace its text content
      new_content = [
        {:xmlText, parents ++ [{name, pos}], 1, [], String.to_charlist(value), :text}
      ]

      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, new_content,
       language, xmlbase, elementdef}
    else
      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
       language, xmlbase, elementdef}
    end
  end

  defp xml_set_text_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef} = element,
         [current | rest],
         value
       ) do
    if to_string(name) == current do
      # We're at the right path level, continue searching in children
      updated_content =
        Enum.map(content, fn child ->
          xml_set_text_at_path(child, rest, value)
        end)

      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, updated_content,
       language, xmlbase, elementdef}
    else
      element
    end
  end

  defp xml_set_text_at_path(other, _path, _value), do: other

  defp xml_remove_at_path(xml_doc, path) when is_binary(path) do
    path_parts = String.split(path, "/")
    xml_remove_at_path(xml_doc, path_parts)
  end

  defp xml_remove_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef} = element,
         [current | rest]
       ) do
    if to_string(name) == current do
      if rest == [] do
        # Remove this element entirely - return nil to be filtered
        nil
      else
        # Continue to children
        updated_content =
          content
          |> Enum.map(fn child -> xml_remove_at_path(child, rest) end)
          |> Enum.reject(&is_nil/1)

        {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes,
         updated_content, language, xmlbase, elementdef}
      end
    else
      element
    end
  end

  defp xml_remove_at_path(other, _path), do: other

  defp xml_add_child_at_path(xml_doc, path, element_name, value) when is_binary(path) do
    path_parts = String.split(path, "/")
    xml_add_child_at_path(xml_doc, path_parts, element_name, value)
  end

  defp xml_add_child_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef},
         [tag_name],
         element_name,
         value
       ) do
    if to_string(name) == tag_name do
      # Validate element name before converting to atom (defense in depth)
      case Transformation.validate_xml_name_to_atom(element_name) do
        {:ok, new_element_name} ->
          new_pos = length(content) + 1
          new_parents = parents ++ [{name, pos}]

          text_content =
            if value do
              [
                {:xmlText, new_parents ++ [{new_element_name, new_pos}], 1, [],
                 String.to_charlist(to_string(value)), :text}
              ]
            else
              []
            end

          new_child =
            {:xmlElement, new_element_name, new_element_name, [], namespace, new_parents, new_pos,
             [], text_content, language, xmlbase, :undeclared}

          updated_content = content ++ [new_child]

          {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes,
           updated_content, language, xmlbase, elementdef}

        {:error, reason} ->
          Logger.warning(
            "Skipping XML add_element: invalid element name '#{inspect(element_name)}': #{reason}"
          )

          {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
           language, xmlbase, elementdef}
      end
    else
      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
       language, xmlbase, elementdef}
    end
  end

  defp xml_add_child_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef} = element,
         [current | rest],
         element_name,
         value
       ) do
    if to_string(name) == current do
      updated_content =
        Enum.map(content, fn child ->
          xml_add_child_at_path(child, rest, element_name, value)
        end)

      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, updated_content,
       language, xmlbase, elementdef}
    else
      element
    end
  end

  defp xml_add_child_at_path(other, _path, _element_name, _value), do: other

  defp xml_set_attr_at_path(xml_doc, path, attr_name, value) when is_binary(path) do
    path_parts = String.split(path, "/")
    xml_set_attr_at_path(xml_doc, path_parts, attr_name, value)
  end

  defp xml_set_attr_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef},
         [tag_name],
         attr_name,
         value
       ) do
    if to_string(name) == tag_name do
      # Validate attribute name before converting to atom (defense in depth)
      case Transformation.validate_xml_name_to_atom(attr_name) do
        {:ok, attr_atom} ->
          # Find and update existing attribute or add new one
          # map_reduce returns {mapped_list, accumulator}
          {updated_attrs, found} =
            Enum.map_reduce(attributes, false, fn
              {:xmlAttribute, ^attr_atom, attr_expanded, attr_nsinfo, attr_namespace,
               attr_parents, attr_pos, attr_lang, _old_value, normalized},
              _acc ->
                new_attr =
                  {:xmlAttribute, attr_atom, attr_expanded, attr_nsinfo, attr_namespace,
                   attr_parents, attr_pos, attr_lang, String.to_charlist(value), normalized}

                {new_attr, true}

              attr, acc ->
                {attr, acc}
            end)

          final_attrs =
            if found do
              updated_attrs
            else
              # Add new attribute
              new_pos = length(attributes) + 1

              new_attr =
                {:xmlAttribute, attr_atom, attr_atom, [], [], parents ++ [{name, pos}], new_pos,
                 [], String.to_charlist(value), false}

              attributes ++ [new_attr]
            end

          {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, final_attrs, content,
           language, xmlbase, elementdef}

        {:error, reason} ->
          Logger.warning(
            "Skipping XML set_attribute: invalid attribute name '#{inspect(attr_name)}': #{reason}"
          )

          {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
           language, xmlbase, elementdef}
      end
    else
      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
       language, xmlbase, elementdef}
    end
  end

  defp xml_set_attr_at_path(
         {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, content,
          language, xmlbase, elementdef} = element,
         [current | rest],
         attr_name,
         value
       ) do
    if to_string(name) == current do
      updated_content =
        Enum.map(content, fn child ->
          xml_set_attr_at_path(child, rest, attr_name, value)
        end)

      {:xmlElement, name, expanded, nsinfo, namespace, parents, pos, attributes, updated_content,
       language, xmlbase, elementdef}
    else
      element
    end
  end

  defp xml_set_attr_at_path(other, _path, _attr_name, _value), do: other

  # Helper Functions - delegated to HttpUtils

  defp extract_path_from_url(nil), do: nil

  defp extract_path_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  defp extract_query_from_url(nil), do: nil

  defp extract_query_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{query: query} -> query
      _ -> nil
    end
  end

  defp extract_scheme_from_url(nil), do: nil

  defp extract_scheme_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when is_binary(scheme) -> scheme
      _ -> "http"
    end
  end
end
