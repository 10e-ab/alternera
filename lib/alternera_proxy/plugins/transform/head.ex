defmodule AlterneraProxy.Plugins.Transform.Head do
  @moduledoc """
  The head transformations of the Rewrite plugin (`Plugins.Rewrite`): URL,
  host, protocol, path, query and header rewriting.
  """

  alias AlterneraProxy.HttpUtils
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Proxy.Response

  @protocols ~w(http https)
  @path_actions ~w(prefix strip_prefix rewrite)

  @doc "The schemes a `protocol` rewrite switches to (`target_protocol`)."
  @spec protocols() :: [String.t()]
  def protocols, do: @protocols

  @doc "The actions of a `path` rewrite."
  @spec path_actions() :: [String.t()]
  def path_actions, do: @path_actions

  @typedoc """
  A rewrite as `prepare/1` leaves it: a `headers` rewrite split into its
  four lists, any other type with the stored map it is applied from. Plain
  data, so a compiled pipelines module embeds it as a literal.
  """
  @type prepared ::
          {:headers, add :: term(), set :: term(), remove :: term(), modify :: term()}
          | {:other, type :: term(), transformation :: term()}

  @doc """
  Prepares a Rewrite step's rewrites for `apply_request/2` and
  `apply_response/2`, once, when the step is prepared (`Plugins.Rewrite`
  `init/1`). Keys may be strings (editor, API) or atoms (code); a string
  key wins, as it did when each request looked both up.
  """
  @spec prepare(term()) :: [prepared()]
  def prepare(transformations) when is_list(transformations),
    do: Enum.map(transformations, &prepare_one/1)

  def prepare(_transformations), do: []

  defp prepare_one(transformation) when is_map(transformation) do
    case field(transformation, "type", :type) do
      "headers" ->
        {:headers, field(transformation, "add", :add), field(transformation, "set", :set),
         field(transformation, "remove", :remove), field(transformation, "modify", :modify)}

      type ->
        {:other, type, transformation}
    end
  end

  defp prepare_one(transformation), do: {:other, nil, transformation}

  defp field(transformation, key, atom_key),
    do: transformation[key] || transformation[atom_key]

  @doc """
  Applies prepared rewrites (`prepare/1`) to the request, in list order.
  """
  @spec apply_request(map(), [prepared()]) :: map()
  def apply_request(request, prepared), do: apply_transformations(request, prepared, :request)

  @doc """
  Applies prepared rewrites (`prepare/1`) to the response: a
  `AlterneraProxy.Proxy.Response` struct, whose header values are lists, or
  a plain map. `vars` are the exchange's variables, for `${var.<name>}` in
  a value, `error` the error a catch or On error handles, for
  `${error.<name>}` (`HttpUtils.resolve_variables/2`), `tenant_vars`
  the tenant's variables, for `{{NAME}}` and `{{secret.NAME}}`
  (`Pipelines.TenantVars`), and `request` the request as forwarded, for
  `${path}`, `${method}`, `${request_id}`, `${client_ip}`,
  `${client_cert.<field>}` and `${caller.<field>}`: without it
  they read `HttpUtils.request_fact/2`'s fallbacks.
  """
  @spec apply_response(map(), [prepared()], map(), term(), map() | nil, map() | nil) :: map()
  def apply_response(
        response,
        prepared,
        vars \\ %{},
        error \\ nil,
        tenant_vars \\ nil,
        request \\ nil
      )

  def apply_response(%Response{} = response, prepared, vars, error, tenant_vars, request) do
    transformed =
      apply_transformations(
        %{
          headers: response.headers,
          status: response.status,
          body: response.body,
          pipeline_vars: vars,
          pipeline_error: error,
          tenant_vars: tenant_vars,
          # A response header goes to the client: never a secret.
          allow_secret?: false
        }
        |> Map.merge(request_facts(request)),
        prepared,
        :response_struct
      )

    %{response | headers: transformed.headers}
  end

  def apply_response(response, prepared, vars, nil, nil, nil) when map_size(vars) == 0,
    do: apply_transformations(response, prepared, :response)

  def apply_response(response, prepared, vars, error, tenant_vars, request) do
    facts = request_facts(request)

    response
    |> Map.merge(facts)
    |> Map.put(:pipeline_vars, vars)
    |> Map.put(:pipeline_error, error)
    |> Map.put(:tenant_vars, tenant_vars)
    |> Map.put(:allow_secret?, false)
    |> apply_transformations(prepared, :response)
    |> Map.drop([:pipeline_vars, :pipeline_error, :tenant_vars, :allow_secret?])
    |> Map.drop(Map.keys(facts))
    |> Map.merge(Map.take(response, Map.keys(facts)))
  end

  # The request facts a response value may name, from the request as
  # forwarded, the pipeline's path values (`${path.<name>}`), the
  # client certificate and the caller (`${client_cert.<field>}`,
  # `${caller.<field>}`, the latter read from `auth_info`) and the
  # context the pipeline sees (`${context.<name>}`, spec 063, which
  # `Plugins.Rewrite` puts with them); `${timestamp}` needs none.
  @response_facts [
    :path,
    :method,
    :request_id,
    :client_ip,
    :client_cert,
    :auth_info,
    :path_params,
    :pipeline_context
  ]

  defp request_facts(request) when is_map(request), do: Map.take(request, @response_facts)
  defp request_facts(nil), do: %{}

  # Private Functions

  # No rescue here: a rewrite that raises is the step's failure. The runner
  # (`Pipelines.Runner`, the only caller of a plugin phase) catches it,
  # records the step `crashed` with the pipeline, the step and the
  # exchange, and hands it to the step's error policy, a `try` or On error.
  # Rescuing it here returned the message unchanged and the step was then
  # recorded as applied with every rewrite listed: a `rewrite_host` that
  # crashed sent the request to the original host and the record said
  # otherwise.
  defp apply_transformations(data, prepared, type) when is_list(prepared) do
    Enum.reduce(prepared, data, fn transformation, acc ->
      apply_prepared(acc, transformation, type)
    end)
  end

  defp apply_transformations(data, _, _), do: data

  defp apply_prepared(data, {:headers, add, set, remove, modify}, type) do
    headers =
      (data[:headers] || %{})
      |> add_headers(add, data, type)
      # "set" is like "add" but explicitly sets the header (add also overwrites, so same behavior)
      |> set_headers(set, data, type)
      |> remove_headers(remove)
      |> modify_headers(modify, data, type)

    Map.put(data, :headers, headers)
  end

  defp apply_prepared(data, {:other, transformation_type, transformation}, _type),
    do: dispatch_transformation(data, transformation_type, transformation)

  defp dispatch_transformation(data, "path", transformation),
    do: apply_path_transformations(data, transformation)

  defp dispatch_transformation(data, "rewrite", transformation),
    do: apply_path_transformations(data, transformation)

  defp dispatch_transformation(data, "query", transformation),
    do: apply_query_transformations(data, transformation)

  defp dispatch_transformation(data, "rewrite_host", transformation),
    do: apply_url_transformations(data, transformation)

  defp dispatch_transformation(data, "rewrite_url", transformation),
    do: apply_url_transformations(data, transformation)

  defp dispatch_transformation(data, "protocol", transformation),
    do: apply_protocol_transformation(data, transformation)

  defp dispatch_transformation(data, _unknown_type, _transformation), do: data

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

  defp rewrite_protocol(request, target_protocol) when target_protocol in @protocols do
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
  # listeners on ports like 8112 (e.g. a local gateway HTTPS listener) — the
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

  # Sends the request to another URL: scheme, host, port, path and query all
  # come from `target_url`, and the Host header follows the host (with the
  # port unless it is the scheme's default), replacing the client's in
  # whatever case it was sent. `Plugins.Rewrite` refuses a target that is
  # not an absolute http(s) URL with a host, so one that reaches here is.
  defp rewrite_url(request, target_url) do
    uri = URI.parse(target_url)
    scheme = uri.scheme || "http"
    default_port? = uri.port == URI.default_port(scheme)
    host_value = if default_port?, do: uri.host, else: "#{uri.host}:#{uri.port}"

    updated_request =
      request
      |> Map.put(:scheme, scheme)
      |> Map.put(:host, host_value)
      |> Map.put(:port, uri.port)
      |> Map.put(:path, if(uri.path in [nil, ""], do: "/", else: uri.path))
      |> Map.put(:query_string, uri.query)
      |> Map.put(
        :headers,
        put_header_preserving_case(request[:headers] || %{}, "Host", host_value)
      )

    Map.put(updated_request, :url, HttpUtils.build_url(updated_request))
  end

  # Header Transformations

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

    tenant_vars = request[:tenant_vars]

    new_query =
      current_query
      |> add_query_params(
        resolve_refs(query_transforms["add"] || query_transforms[:add], tenant_vars)
      )
      |> remove_query_params(query_transforms["remove"] || query_transforms[:remove])
      |> modify_query_params(
        resolve_refs(query_transforms["modify"] || query_transforms[:modify], tenant_vars)
      )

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

  # A query value takes the tenant's variables (`{{NAME}}`,
  # `{{secret.NAME}}`), not the `${…}` placeholders a header value takes.
  defp resolve_refs(values, tenant_vars) when is_map(values) do
    Map.new(values, fn
      {name, value} when is_binary(value) -> {name, TenantVars.resolve!(value, tenant_vars)}
      pair -> pair
    end)
  end

  defp resolve_refs(values, _tenant_vars), do: values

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
    %URI{query: query} = URI.parse(url)
    query
  end

  defp extract_scheme_from_url(nil), do: nil

  defp extract_scheme_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when is_binary(scheme) -> scheme
      _ -> "http"
    end
  end
end
