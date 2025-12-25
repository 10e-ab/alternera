defmodule ReactiveProxyWeb.TestsLive.Editor do
  use ReactiveProxyWeb, :live_component
  require Logger

  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing
  alias ReactiveProxy.Testing.TestMatcher
  alias ReactiveProxy.Testing.Variable
  alias ReactiveProxy.Testing.Environment

  # Helper functions for JSONPath and XPath extraction

  defp extract_json_path_value(body, json_path) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, json_data} ->
        case Warpath.query(json_data, json_path) do
          {:ok, []} ->
            {:ok, nil}

          {:ok, [value | _]} ->
            {:ok, value_to_string(value)}

          {:ok, value} when not is_list(value) ->
            {:ok, value_to_string(value)}

          {:error, reason} ->
            {:error, "JSONPath error: #{inspect(reason)}"}
        end

      {:error, reason} ->
        {:error, "JSON parse error: #{inspect(reason)}"}
    end
  rescue
    e -> {:error, "JSONPath extraction failed: #{inspect(e)}"}
  end

  defp extract_json_path_value(_, _), do: {:error, "No request body"}

  # Convert extracted value to string - handles simple types and complex objects
  defp value_to_string(value) when is_binary(value), do: value
  defp value_to_string(value) when is_number(value), do: to_string(value)
  defp value_to_string(value) when is_boolean(value), do: to_string(value)
  defp value_to_string(value) when is_atom(value) and not is_nil(value), do: to_string(value)
  defp value_to_string(nil), do: nil

  defp value_to_string(value) when is_map(value) or is_list(value) do
    # For complex objects, convert to JSON string
    case Jason.encode(value) do
      {:ok, json_string} -> json_string
      {:error, _} -> inspect(value)
    end
  end

  defp value_to_string(value), do: inspect(value)

  defp extract_xpath_value(body, xpath) when is_binary(body) do
    import SweetXml, only: [parse: 1]

    try do
      # Check for unsupported namespace wildcard syntax
      if String.contains?(xpath, "*:") do
        {:error,
         "Namespace wildcard syntax (e.g., //*:identifier) is not supported. Use: //*[local-name()='identifier']"}
      else
        xml_doc = parse(body)

        # Use :xmerl_xpath directly for runtime XPath evaluation
        # Convert XPath string to charlist for Erlang
        xpath_charlist = String.to_charlist(xpath)

        result = :xmerl_xpath.string(xpath_charlist, xml_doc)

        # Check if XPath found any elements
        case result do
          # No elements found
          [] ->
            {:ok, nil}

          # Elements found - serialize to XML string
          [first_match | _] ->
            extracted_value =
              case first_match do
                # XML Element - serialize the entire element to XML string
                {:xmlElement, _, _, _, _, _, _, _, _, _, _, _} ->
                  serialize_xml_element(first_match)

                # Attribute value
                {:xmlAttribute, _, _, _, _, _, _, _, value, _} when is_list(value) ->
                  List.to_string(value)

                # Text node
                {:xmlText, _, _, _, value, _} when is_list(value) ->
                  List.to_string(value)

                # Other cases
                _ ->
                  nil
              end

            {:ok, extracted_value}
        end
      end
    rescue
      error -> {:error, "XPath extraction failed: #{inspect(error)}"}
    catch
      :exit, reason -> {:error, "XML parse error: #{inspect(reason)}"}
      :throw, reason -> {:error, "XPath error: #{inspect(reason)}"}
    end
  end

  defp extract_xpath_value(_, _), do: {:error, "No request body"}

  # Serialize an XML element to a string
  defp serialize_xml_element(xml_element) do
    # Use xmerl to export the element to an iolist, then convert to string
    [xml_element]
    |> :xmerl.export_simple(:xmerl_xml)
    |> IO.iodata_to_binary()
  rescue
    error ->
      Logger.warning("[TestEditor] Failed to serialize XML element: #{inspect(error)}")
      nil
  end

  # Evaluate a single condition against the source request
  # Returns {:match, details} or {:no_match, details}
  defp evaluate_condition_against_request(condition, exchange_data) do
    # Build a request map from exchange_data
    # Use host and scheme from exchange URL, not from request headers
    # NOTE: TestMatcher expects :scheme not :protocol
    request = %{
      method: Map.get(exchange_data, :method, ""),
      path: Map.get(exchange_data, :path, ""),
      host: Map.get(exchange_data, :host, ""),
      scheme: Map.get(exchange_data, :scheme, "https"),
      protocol: Map.get(exchange_data, :scheme, "https"),
      port: Map.get(exchange_data, :port),
      headers: Map.get(exchange_data, :request_headers, %{}),
      query_params: Map.get(exchange_data, :query_params, %{}),
      body: Map.get(exchange_data, :request_body, "")
    }

    # Use TestMatcher to evaluate with details
    TestMatcher.evaluate_condition_with_details(condition, request)
  end

  # Helper functions for update_condition event handler

  # Extract condition params from various event patterns
  defp extract_condition_params(params) do
    extract_direct_params(params) ||
      extract_select_change_params(params) ||
      extract_target_params(params) ||
      {nil, nil, nil}
  end

  # Pattern 1: Direct key/field/value from phx-value-*
  defp extract_direct_params(%{"key" => key, "field" => field, "value" => value})
       when not is_nil(key) and not is_nil(field) and not is_nil(value),
       do: {key, field, value}

  defp extract_direct_params(_), do: nil

  # Pattern 2: Select change with phx-value-key and phx-value-field
  defp extract_select_change_params(%{"key" => key, "field" => field} = params)
       when not is_nil(key) and not is_nil(field),
       do: {key, field, params[field]}

  defp extract_select_change_params(_), do: nil

  # Pattern 3: Select with name="condition-{key}-{field}"
  defp extract_target_params(%{"_target" => [target_name | _]} = params)
       when is_binary(target_name) do
    case Regex.run(~r/^condition-(.+)-(.+)$/, target_name) do
      [_, extracted_key, extracted_field] ->
        {extracted_key, extracted_field, params[target_name]}

      _ ->
        nil
    end
  end

  defp extract_target_params(_), do: nil

  # Auto-populate value from exchange data when field name changes
  defp auto_populate_field_value(condition, "field", value, exchange_data) do
    condition_type = Map.get(condition, "type")

    auto_value =
      case condition_type do
        "header" ->
          Enum.find_value(Map.get(exchange_data, :request_headers, %{}), "", fn {key, val} ->
            if String.downcase(key) == String.downcase(value), do: val
          end)

        "query" ->
          Map.get(Map.get(exchange_data, :query_params, %{}), value, "")

        _ ->
          nil
      end

    if auto_value, do: Map.put(condition, "value", auto_value), else: condition
  end

  defp auto_populate_field_value(condition, _field, _value, _exchange_data), do: condition

  # Process path extraction (JSONPath or XPath) and return updated condition with validation error
  defp process_path_extraction(condition, "json_path", value, exchange_data) when value != "" do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_json_path_value(request_body, value) do
      {:ok, extracted_value} when extracted_value != nil ->
        Logger.info(
          "[TestEditor] Auto-populated expected_value from JSONPath: #{inspect(extracted_value)}"
        )

        {Map.put(condition, "expected_value", extracted_value), nil}

      {:ok, nil} ->
        {condition, nil}

      {:error, reason} ->
        Logger.warning("[TestEditor] JSONPath extraction failed: #{reason}")
        {condition, reason}
    end
  end

  defp process_path_extraction(condition, "xpath", value, exchange_data) when value != "" do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_xpath_value(request_body, value) do
      {:ok, extracted_value} when extracted_value != nil ->
        Logger.info(
          "[TestEditor] Auto-populated expected_value from XPath (#{byte_size(extracted_value)} bytes)"
        )

        {Map.put(condition, "expected_value", extracted_value), nil}

      {:ok, nil} ->
        {condition, nil}

      {:error, reason} ->
        Logger.warning("[TestEditor] XPath extraction failed: #{reason}")
        {condition, reason}
    end
  end

  defp process_path_extraction(condition, _field, _value, _exchange_data), do: {condition, nil}

  # Update condition match status and validation errors
  defp update_condition_status(socket, key, condition, validation_error) do
    exchange_data = socket.assigns.exchange_data
    condition_match_status = socket.assigns[:condition_match_status] || %{}
    condition_validation_errors = socket.assigns[:condition_validation_errors] || %{}

    match_result = evaluate_condition_against_request(condition, exchange_data)
    updated_match_status = Map.put(condition_match_status, key, match_result)

    updated_validation_errors =
      if validation_error do
        Map.put(condition_validation_errors, key, validation_error)
      else
        Map.delete(condition_validation_errors, key)
      end

    socket
    |> assign(:condition_match_status, updated_match_status)
    |> assign(:condition_validation_errors, updated_validation_errors)
  end

  # Get request and response data from the linked exchange
  defp get_exchange_data(test, tenant_id, current_user) do
    exchange_id = Map.get(test, :created_from_request_id)

    if exchange_id do
      fetch_exchange_data(exchange_id, test, tenant_id, current_user)
    else
      Logger.debug("[TestEditor] No created_from_request_id on test")
      build_data_from_test(test)
    end
  rescue
    e ->
      Logger.error("[TestEditor] Error fetching exchange data: #{inspect(e)}")
      empty_exchange_data()
  end

  defp fetch_exchange_data(exchange_id, test, tenant_id, current_user) do
    case Ash.get(HttpExchange, exchange_id,
           actor: current_user,
           authorize?: false,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        build_data_from_exchange(exchange, test)

      error ->
        Logger.warning("[TestEditor] Failed to load exchange #{exchange_id}: #{inspect(error)}")
        build_data_from_test(test)
    end
  end

  defp build_data_from_exchange(exchange, test) do
    request_headers = Map.get(exchange, :request_headers) || %{}
    response_headers = Map.get(exchange, :response_headers) || %{}
    query_params = Map.get(exchange, :query_params) || %{}
    {path, host, scheme, port} = extract_url_components(exchange)
    response_body = determine_response_body(test, exchange)

    %{
      request_body: Map.get(exchange, :request_text_body) || "",
      response_body: response_body,
      status_code: Map.get(exchange, :status_code),
      method: Map.get(exchange, :method),
      path: path,
      host: host,
      scheme: scheme,
      port: port,
      response_time_ms: Map.get(exchange, :response_time_ms),
      request_headers: request_headers,
      response_headers: response_headers,
      query_params: query_params,
      request_header_names: Map.keys(request_headers),
      response_header_names: Map.keys(response_headers),
      query_param_names: Map.keys(query_params)
    }
  end

  defp extract_url_components(exchange) do
    case Map.get(exchange, :url) do
      nil ->
        {Map.get(exchange, :path, ""), "", "https", nil}

      url ->
        case URI.parse(url) do
          %URI{path: p, host: h, scheme: s, port: port} ->
            {p || "/", h || "", s || "https", port}

          _ ->
            {Map.get(exchange, :path, ""), "", "https", nil}
        end
    end
  end

  defp determine_response_body(test, exchange) do
    test_type = Map.get(test, :type)
    test_response_body = Map.get(test, :response_text_body, "") || ""

    if test_type == :probe and test_response_body != "" do
      test_response_body
    else
      Map.get(exchange, :response_text_body) || ""
    end
  end

  defp build_data_from_test(test) do
    test_response_body = Map.get(test, :response_text_body, "") || ""
    test_request_body = Map.get(test, :request_text_body, "") || ""
    request_headers = Map.get(test, :request_headers, %{}) || %{}
    response_headers = Map.get(test, :response_headers, %{}) || %{}

    %{
      request_body: test_request_body,
      response_body: test_response_body,
      status_code: Map.get(test, :status_code),
      method: Map.get(test, :target_method),
      path: "",
      host: "",
      scheme: "https",
      port: nil,
      response_time_ms: nil,
      request_headers: request_headers,
      response_headers: response_headers,
      query_params: %{},
      request_header_names: Map.keys(request_headers),
      response_header_names: Map.keys(response_headers),
      query_param_names: []
    }
  end

  defp empty_exchange_data do
    %{
      request_body: "",
      response_body: "",
      status_code: nil,
      method: nil,
      path: "",
      host: "",
      scheme: "https",
      port: nil,
      response_time_ms: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_header_names: [],
      response_header_names: [],
      query_param_names: []
    }
  end

  # Convert list to map for UI editing
  defp list_to_map_for_ui(nil), do: %{}
  defp list_to_map_for_ui([]), do: %{}

  defp list_to_map_for_ui(list) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.into(%{}, fn {item, idx} -> {"item_#{idx}", item} end)
  end

  defp list_to_map_for_ui(map) when is_map(map), do: map

  # Ensure assertions have the proper group structure for AssertionBuilder
  defp ensure_assertions_structure(test) do
    assertions = Map.get(test, :assertions, %{})

    cond do
      # If assertions is empty or nil, create default structure
      assertions == %{} or assertions == nil or assertions == [] ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => [],
          "groups" => []
        }

      # If already has the proper structure (has combinator key)
      is_map(assertions) and Map.has_key?(assertions, "combinator") ->
        assertions

      # If it's a map but old format, convert it
      is_map(assertions) ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => [],
          "groups" => []
        }

      # If it's a list (old format), convert to new structure
      is_list(assertions) ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => assertions,
          "groups" => []
        }

      true ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => [],
          "groups" => []
        }
    end
  end

  # Ensure request assertions have the proper group structure for AssertionBuilder
  defp ensure_request_assertions_structure(test) do
    assertions_map = Map.get(test, :assertions, %{})
    request_assertions = Map.get(assertions_map, "request", [])

    # Convert list to AssertionBuilder structure
    cond do
      # If request assertions is empty or nil, create default structure
      request_assertions == [] or request_assertions == nil ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => [],
          "groups" => []
        }

      # If already has the proper structure (has combinator key)
      is_map(request_assertions) and Map.has_key?(request_assertions, "combinator") ->
        request_assertions

      # If it's a map with "assertions" key but missing structure keys
      is_map(request_assertions) and Map.has_key?(request_assertions, "assertions") ->
        Map.merge(
          %{
            "combinator" => "and",
            "not" => false,
            "enabled" => true,
            "groups" => []
          },
          request_assertions
        )

      # If it's a list, convert to new structure
      is_list(request_assertions) ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => request_assertions,
          "groups" => []
        }

      true ->
        %{
          "combinator" => "and",
          "not" => false,
          "enabled" => true,
          "assertions" => [],
          "groups" => []
        }
    end
  end

  # Convert old-style headers map to new structured format
  defp normalize_headers_for_ui(headers) when is_map(headers) do
    # Check if already in structured format (has "name" and "value" keys)
    if Enum.any?(headers, fn {_k, v} -> is_map(v) && Map.has_key?(v, "name") end) do
      headers
    else
      # Convert from old %{"header-name" => "value"} to new structured format
      headers
      |> Enum.with_index()
      |> Enum.map(fn {{name, value}, idx} ->
        {Integer.to_string(idx),
         %{
           "name" => name,
           "value" => value,
           "enabled" => true,
           "auto_managed" => false
         }}
      end)
      |> Map.new()
    end
  end

  defp normalize_headers_for_ui(_), do: %{}

  # List of illegal/reserved headers that should never be set manually
  @illegal_headers [
    "content-length",
    "transfer-encoding",
    "date",
    "connection",
    "keep-alive",
    "host",
    "upgrade",
    "te",
    "trailer",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization"
  ]

  # Filter out illegal headers from normalized header map
  defp filter_illegal_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {_key, header} ->
      header_name = Map.get(header, "name", "")
      downcased = String.downcase(header_name)
      # Filter out illegal headers and any reactive-proxy-* headers
      downcased in @illegal_headers || String.starts_with?(downcased, "reactive-proxy-")
    end)
    |> Map.new()
  end

  defp filter_illegal_headers(_), do: %{}

  # Check if a header name is valid
  defp valid_header_name?(name) when is_binary(name) do
    trimmed = String.trim(name)
    downcased = String.downcase(trimmed)
    # Must not be empty
    # Must not be in illegal headers list (case-insensitive)
    # Must not start with reactive-proxy- (case-insensitive)
    # Must contain only valid characters (RFC 7230)
    trimmed != "" &&
      downcased not in @illegal_headers &&
      !String.starts_with?(downcased, "reactive-proxy-") &&
      Regex.match?(~r/^[a-zA-Z0-9!#$%&'*+\-.^_`|~]+$/, trimmed)
  end

  defp valid_header_name?(_), do: false

  # Convert structured headers back to flat map for storage
  # Only include headers that are enabled and valid
  defp convert_headers_to_flat_map(headers) when is_map(headers) do
    headers
    |> Map.values()
    |> Enum.filter(fn header ->
      Map.get(header, "enabled", true) == true
    end)
    |> Enum.map(fn header ->
      {Map.get(header, "name", ""), Map.get(header, "value", "")}
    end)
    |> Enum.reject(fn {name, _value} ->
      name == "" || !valid_header_name?(name)
    end)
    |> Map.new()
  end

  defp convert_headers_to_flat_map(_), do: %{}

  # Validate all response headers
  # Returns :ok if all headers are valid, or {:error, [invalid_header_names]} if any are invalid
  defp validate_response_headers(headers) when is_map(headers) do
    invalid_headers =
      headers
      |> Map.values()
      |> Enum.filter(fn header ->
        # Only validate enabled headers (disabled headers won't be saved anyway)
        Map.get(header, "enabled", true) == true
      end)
      |> Enum.map(fn header -> Map.get(header, "name", "") end)
      |> Enum.reject(fn name ->
        name == "" || valid_header_name?(name)
      end)

    if invalid_headers == [] do
      :ok
    else
      {:error, invalid_headers}
    end
  end

  defp validate_response_headers(_), do: :ok

  @impl true
  def update(%{test: test} = assigns, socket) do
    Logger.debug("[TestEditor.update] ===== UPDATE CALLED =====")
    log_incoming_test(test)

    local_test = Process.get({__MODULE__, :local_test})
    log_local_test(local_test)

    current_test = local_test || Map.get(socket.assigns, :test)
    {should_update_test, current_test} = determine_should_update(current_test, test)

    test = prepare_test_for_display(test, current_test, should_update_test)
    socket = update_socket_for_test(socket, assigns, test, local_test, should_update_test)

    exchange_data =
      get_exchange_data(socket.assigns.test, assigns.tenant_id, assigns.current_user)

    condition_match_status =
      build_condition_match_status(socket, exchange_data, should_update_test)

    # Load variables for autocomplete
    available_variables = load_available_variables(assigns.tenant_id, test)

    # Load available environments for the environment selector
    available_environments = load_available_environments(assigns.tenant_id)

    socket =
      socket
      |> assign(:exchange_data, exchange_data)
      |> assign(:condition_match_status, condition_match_status)
      |> assign(:available_variables, available_variables)
      |> assign(:available_environments, available_environments)
      |> assign_new(:condition_validation_errors, fn -> %{} end)
      |> assign_new(:show_ignore_rules, fn -> false end)

    Logger.debug("[TestEditor.update] ===== UPDATE END =====")
    {:ok, socket}
  end

  defp load_available_variables(tenant_id, test) do
    # Load selected environment's variables (if any) and global variables
    environment_id = Map.get(test, :environment_id)
    env_variables = load_env_variables(tenant_id, environment_id)
    global_variables = load_global_variables(tenant_id)

    # Combine and format for the variable_input component
    # Environment variables override global variables with the same key
    (env_variables ++ global_variables)
    |> Enum.uniq_by(& &1.key)
    |> Enum.map(fn var ->
      %{
        key: var.key,
        description: var.description,
        is_secret: var.is_secret,
        value: if(var.is_secret, do: nil, else: var.value)
      }
    end)
  end

  defp load_available_environments(tenant_id) do
    case Environment.by_tenant(tenant_id, tenant: tenant_id, authorize?: false) do
      {:ok, environments} ->
        Enum.map(environments, fn env ->
          %{id: env.id, name: env.name}
        end)

      {:error, _} ->
        []
    end
  end

  defp load_env_variables(_tenant_id, nil), do: []

  defp load_env_variables(tenant_id, environment_id) do
    case Variable.list_by_environment(environment_id, tenant: tenant_id, authorize?: false) do
      {:ok, variables} -> variables
      {:error, _} -> []
    end
  end

  defp load_global_variables(tenant_id) do
    case Variable.by_tenant(tenant_id, tenant: tenant_id, authorize?: false) do
      {:ok, variables} -> Enum.filter(variables, & &1.is_global)
      {:error, _} -> []
    end
  end

  # Check if a value contains variable placeholders
  defp has_variable?(nil), do: false
  defp has_variable?(value) when is_binary(value), do: String.contains?(value, "{{")
  defp has_variable?(_), do: false

  defp log_incoming_test(test) do
    Logger.debug(
      "[TestEditor.update] Incoming test.assertions: #{inspect(Map.get(test, :assertions), pretty: true)}"
    )
  end

  defp log_local_test(nil) do
    Logger.debug("[TestEditor.update] local_test from Process dict: nil")
  end

  defp log_local_test(local_test) do
    Logger.debug("[TestEditor.update] local_test from Process dict: EXISTS")

    Logger.debug(
      "[TestEditor.update] local_test.assertions: #{inspect(Map.get(local_test, :assertions), pretty: true)}"
    )
  end

  defp determine_should_update(nil, test) do
    Logger.debug("[TestEditor.update] No current test - will use parent test")

    Logger.info(
      "[TestEditor.update] Current: nil, New: #{inspect(Map.get(test, :id))}, Should update: true"
    )

    {true, nil}
  end

  defp determine_should_update(current_test, test) do
    current_test_id = Map.get(current_test, :id)
    new_test_id = Map.get(test, :id)

    if current_test_id != new_test_id do
      Logger.debug("[TestEditor.update] Test ID changed - will use parent test and clear local")
      Process.delete({__MODULE__, :local_test})

      Logger.info(
        "[TestEditor.update] Current: #{inspect(current_test_id)}, New: #{inspect(new_test_id)}, Should update: true"
      )

      {true, current_test}
    else
      Logger.debug("[TestEditor.update] Test ID matches - will keep local edits")

      Logger.info(
        "[TestEditor.update] Current: #{inspect(current_test_id)}, New: #{inspect(new_test_id)}, Should update: false"
      )

      {false, current_test}
    end
  end

  defp prepare_test_for_display(test, _current_test, true) do
    conditions = list_to_map_for_ui(test.conditions)
    conditions = maybe_add_default_mock_condition(conditions, test)

    %{
      test
      | conditions: conditions,
        assertions: list_to_map_for_ui(test.assertions),
        response_headers:
          test.response_headers
          |> normalize_headers_for_ui()
          |> filter_illegal_headers()
    }
  end

  defp prepare_test_for_display(_test, current_test, false), do: current_test

  defp maybe_add_default_mock_condition(conditions, test) do
    if is_nil(Map.get(test, :id)) && test.type == :mock && map_size(conditions) == 0 do
      %{
        "item_0" => %{
          "type" => "header",
          "field" => "REACTIVE-PROXY-TEST-ID",
          "operator" => "equals",
          "value" => Ecto.UUID.generate()
        }
      }
    else
      conditions
    end
  end

  defp update_socket_for_test(socket, assigns, test, _local_test, true) do
    Logger.debug("[TestEditor.update] Assigning test from parent to socket")

    socket
    |> assign(Map.delete(assigns, :test))
    |> assign(:test, test)
    |> assign(:form_error, nil)
    |> assign(:condition_types, condition_types())
    |> assign(:add_condition_select, "")
    |> assign(:add_request_assertion_select, "")
  end

  defp update_socket_for_test(socket, _assigns, _test, local_test, false) do
    socket =
      if local_test do
        Logger.debug("[TestEditor.update] Using local_test to force re-render")
        assign(socket, :test, local_test)
      else
        Logger.debug("[TestEditor.update] No local_test, keeping existing socket")
        socket
      end

    socket
    |> assign_new(:add_condition_select, fn -> "" end)
    |> assign_new(:add_request_assertion_select, fn -> "" end)
  end

  defp build_condition_match_status(socket, exchange_data, true) do
    conditions = Map.get(socket.assigns.test, :conditions, %{})

    Enum.reduce(conditions, %{}, fn {key, condition}, acc ->
      if is_map(condition) and Map.has_key?(condition, "type") do
        match_result = evaluate_condition_against_request(condition, exchange_data)
        Map.put(acc, key, match_result)
      else
        acc
      end
    end)
  end

  defp build_condition_match_status(socket, _exchange_data, false) do
    socket.assigns[:condition_match_status] || %{}
  end

  @impl true
  def handle_event("validate", %{"test" => test_params}, socket) do
    test = socket.assigns.test

    # Update basic form fields to preserve values during re-renders
    updated_test =
      test
      |> maybe_update_field(:name, test_params["name"])
      |> maybe_update_field(:description, test_params["description"])
      |> maybe_update_field(:response_text_body, test_params["response_text_body"])
      |> maybe_update_field(:request_text_body, test_params["request_text_body"])
      |> maybe_update_field(:target_url, test_params["target_url"])
      |> maybe_update_field(:target_method, test_params["target_method"])
      |> maybe_update_uuid_field(:environment_id, test_params["environment_id"])
      |> maybe_update_int_field(:status_code, test_params["status_code"])
      |> maybe_update_int_field(:response_delay_ms, test_params["response_delay_ms"])
      |> maybe_update_int_field(:timeout_ms, test_params["timeout_ms"])
      |> maybe_update_int_field(:priority, test_params["priority"])
      |> maybe_update_bool_field(:enabled, test_params["enabled"])

    socket = assign(socket, :test, updated_test)

    # Update request assertions from form if present
    socket =
      case get_in(test_params, ["assertions", "probe"]) do
        nil ->
          socket

        request_assertions_map when is_map(request_assertions_map) ->
          # Convert map to list, filtering out empty entries
          request_assertions =
            request_assertions_map
            |> Map.values()
            |> Enum.filter(fn assertion ->
              # Keep assertions that have a type
              Map.get(assertion, "type") != nil && Map.get(assertion, "type") != ""
            end)
            |> Enum.map(fn assertion ->
              # Handle special fields based on type
              assertion
              |> normalize_request_assertion()
            end)

          # Update test with new request assertions under "request" key
          # Wrap in the expected structure: %{"assertions" => [...]}
          current_test = socket.assigns.test
          assertions = Map.get(current_test, :assertions, %{})
          request_assertions_structure = %{"assertions" => request_assertions}
          updated_assertions = Map.put(assertions, "request", request_assertions_structure)
          updated_test_with_assertions = Map.put(current_test, :assertions, updated_assertions)

          assign(socket, :test, updated_test_with_assertions)

        _ ->
          socket
      end

    {:noreply, socket}
  end

  # Response header event handlers
  def handle_event("add_response_header", _, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers, %{})

    new_header = %{
      "name" => "",
      "value" => "",
      "enabled" => true,
      "auto_managed" => false
    }

    # Add new header at key "0" and shift all others down
    updated_headers =
      headers
      |> Enum.map(fn {key, header} ->
        {Integer.to_string(String.to_integer(key) + 1), header}
      end)
      |> Map.new()
      |> Map.put("0", new_header)

    updated_test = %{test | response_headers: updated_headers}

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_response_header", %{"key" => key}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers, %{})
    updated_headers = Map.delete(headers, key)
    updated_test = %{test | response_headers: updated_headers}

    # Clear form error when removing headers (might fix validation issues)
    {:noreply, socket |> assign(:test, updated_test) |> assign(:form_error, nil)}
  end

  def handle_event("toggle_response_header", %{"key" => key}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers, %{})
    header = Map.get(headers, key, %{})

    # Don't allow toggling auto-managed headers
    if Map.get(header, "auto_managed", false) do
      {:noreply, socket}
    else
      updated_header = Map.update(header, "enabled", true, &(!&1))
      updated_headers = Map.put(headers, key, updated_header)
      updated_test = %{test | response_headers: updated_headers}

      # Clear form error when toggling headers (might fix validation issues)
      {:noreply, socket |> assign(:test, updated_test) |> assign(:form_error, nil)}
    end
  end

  def handle_event(
        "update_response_header",
        %{"key" => key, "field" => field, "value" => value},
        socket
      ) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers, %{})
    header = Map.get(headers, key, %{})

    updated_header = Map.put(header, field, value)
    updated_headers = Map.put(headers, key, updated_header)
    updated_test = %{test | response_headers: updated_headers}

    # Clear form error when user updates headers (they might be fixing validation issues)
    {:noreply, socket |> assign(:test, updated_test) |> assign(:form_error, nil)}
  end

  # Request header event handlers (for request tests)
  def handle_event("add_request_header", _, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    # Add a new empty header
    updated_headers = Map.put(headers, "New-Header", "")
    updated_test = Map.put(test, :request_headers, updated_headers)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_request_header", %{"name" => name}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    updated_headers = Map.delete(headers, name)
    updated_test = Map.put(test, :request_headers, updated_headers)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event(
        "update_request_header_name",
        %{"old-name" => old_name, "value" => new_name},
        socket
      ) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    value = Map.get(headers, old_name, "")
    updated_headers = headers |> Map.delete(old_name) |> Map.put(new_name, value)
    updated_test = Map.put(test, :request_headers, updated_headers)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("update_request_header_value", %{"name" => name, "value" => value}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    updated_headers = Map.put(headers, name, value)
    updated_test = Map.put(test, :request_headers, updated_headers)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  # Request query param event handlers (for request tests)
  def handle_event("add_request_query_param", _, socket) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.put(params, "new_param", "")
    updated_test = Map.put(test, :query_params, updated_params)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_request_query_param", %{"name" => name}, socket) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.delete(params, name)
    updated_test = Map.put(test, :query_params, updated_params)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event(
        "update_request_query_param_name",
        %{"old-name" => old_name, "value" => new_name},
        socket
      ) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    value = Map.get(params, old_name, "")
    updated_params = params |> Map.delete(old_name) |> Map.put(new_name, value)
    updated_test = Map.put(test, :query_params, updated_params)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event(
        "update_request_query_param_value",
        %{"name" => name, "value" => value},
        socket
      ) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.put(params, name, value)
    updated_test = Map.put(test, :query_params, updated_params)
    Process.put({__MODULE__, :local_test}, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("save", %{"test" => test_params}, socket) do
    Logger.info("[TestEditor.save] ========== SAVE EVENT RECEIVED ==========")
    Logger.info("[TestEditor.save] test_params: #{inspect(test_params)}")

    test = socket.assigns.test
    Logger.info("[TestEditor.save] socket.assigns.test.assertions: #{inspect(test.assertions)}")
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Validate response headers before saving
    case validate_response_headers(test.response_headers) do
      {:error, invalid_headers} ->
        error_message =
          "Cannot save test with invalid headers: #{Enum.join(invalid_headers, ", ")}. " <>
            "Please fix or remove the invalid headers before saving."

        {:noreply, assign(socket, :form_error, error_message)}

      :ok ->
        # Conditions and assertions should stay as maps, not lists
        # Get conditions and assertions from the test struct (which has UI updates)
        # NOT from test_params, since the hidden field doesn't update dynamically
        conditions = test.conditions || %{}
        assertions = test.assertions || %{}

        Logger.info(
          "[TestEditor.save] assertions from socket.assigns.test: #{inspect(assertions, pretty: true)}"
        )

        # Convert structured response_headers back to flat map (only enabled headers)
        response_headers = convert_headers_to_flat_map(test.response_headers)

        # Get request_headers and query_params from socket.assigns.test (for request tests)
        request_headers = test.request_headers || %{}
        query_params = test.query_params || %{}

        # Prepare final params
        final_params =
          test_params
          |> Map.put("conditions", conditions)
          |> Map.put("assertions", assertions)
          |> Map.put("response_headers", response_headers)
          |> Map.put("request_headers", request_headers)
          |> Map.put("query_params", query_params)
          |> prepare_test_params()

        Logger.info(
          "[TestEditor.save] final_params.assertions: #{inspect(final_params["assertions"], pretty: true)}"
        )

        perform_save(test, final_params, test_params, tenant_id, current_user, socket)
    end
  end

  def handle_event("add_condition", params, socket) do
    type = params["condition_type"] || ""
    Logger.debug("[TestEditor.add_condition] Received params: #{inspect(params)}")

    if type == "" do
      {:noreply, socket}
    else
      test = socket.assigns.test
      conditions = test.conditions || %{}
      next_key = generate_next_condition_key(conditions)
      defaults = build_condition_defaults(test, socket.assigns.exchange_data)
      new_condition = build_condition_for_type(type, defaults, socket.assigns.exchange_data)

      updated_conditions = Map.put(conditions, next_key, new_condition)
      Logger.info("[TestEditor] Updated conditions: #{inspect(updated_conditions)}")

      updated_test = Map.put(test, :conditions, updated_conditions)

      socket =
        socket
        |> assign(:test, updated_test)
        |> assign(:add_condition_select, "")

      {:noreply, socket}
    end
  end

  def handle_event("remove_condition", %{"key" => key}, socket) do
    test = socket.assigns.test
    updated_conditions = Map.delete(test.conditions || %{}, key)
    updated_test = %{test | conditions: updated_conditions}

    # Also clean up validation errors and match status for this condition
    updated_validation_errors =
      Map.delete(socket.assigns[:condition_validation_errors] || %{}, key)

    updated_match_status = Map.delete(socket.assigns[:condition_match_status] || %{}, key)

    socket =
      socket
      |> assign(:test, updated_test)
      |> assign(:condition_validation_errors, updated_validation_errors)
      |> assign(:condition_match_status, updated_match_status)

    {:noreply, socket}
  end

  def handle_event("toggle_condition", %{"key" => key}, socket) do
    test = socket.assigns.test
    conditions = test.conditions || %{}

    updated_condition =
      conditions
      |> Map.get(key, %{})
      |> Map.update("enabled", true, &(!&1))

    updated_conditions = Map.put(conditions, key, updated_condition)
    updated_test = %{test | conditions: updated_conditions}

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("add_request_assertion", %{"request_assertion_type" => type}, socket)
      when type != "" do
    Logger.info("[TestEditor] Adding request assertion of type: #{type}")

    test = socket.assigns.test
    assertions = Map.get(test, :assertions, %{})

    request_assertions =
      case Map.get(assertions, "request") do
        %{"assertions" => list} when is_list(list) -> list
        list when is_list(list) -> list
        _ -> []
      end

    Logger.info("[TestEditor] Current request_assertions: #{inspect(request_assertions)}")

    # Create new assertion based on type with default operator
    new_assertion =
      case type do
        "request_header" ->
          %{
            "type" => "request_header",
            "operator" => "exists",
            "header_name" => ""
          }

        "request_body" ->
          %{
            "type" => "request_body",
            "operator" => "equals",
            "value" => ""
          }

        "request_method" ->
          %{
            "type" => "request_method",
            "operator" => "equals",
            "value" => "GET"
          }

        "request_query" ->
          %{
            "type" => "request_query",
            "operator" => "exists",
            "param_name" => ""
          }

        _ ->
          %{}
      end

    updated_request_assertions = request_assertions ++ [new_assertion]
    # Wrap in the expected structure: %{"assertions" => [...]}
    request_assertions_structure = %{"assertions" => updated_request_assertions}
    updated_assertions = Map.put(assertions, "request", request_assertions_structure)
    updated_test = Map.put(test, :assertions, updated_assertions)

    Logger.info("[TestEditor] Updated request_assertions: #{inspect(updated_request_assertions)}")
    Logger.info("[TestEditor] Updated test assertions: #{inspect(updated_test.assertions)}")

    # Store in process dictionary for persistence across updates
    Process.put({__MODULE__, :local_test}, updated_test)

    # Reset the select value
    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> assign(:add_request_assertion_select, "")}
  end

  def handle_event("add_request_assertion", _params, socket), do: {:noreply, socket}

  def handle_event("remove_request_assertion", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    test = socket.assigns.test
    assertions = Map.get(test, :assertions, %{})

    request_assertions =
      case Map.get(assertions, "request") do
        %{"assertions" => list} when is_list(list) -> list
        list when is_list(list) -> list
        _ -> []
      end

    updated_request_assertions = List.delete_at(request_assertions, index)
    # Wrap in the expected structure: %{"assertions" => [...]}
    request_assertions_structure = %{"assertions" => updated_request_assertions}
    updated_assertions = Map.put(assertions, "request", request_assertions_structure)
    updated_test = Map.put(test, :assertions, updated_assertions)

    # Store in process dictionary for persistence across updates
    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("update_url_operator", params, socket) do
    Logger.info("[TestEditor] update_url_operator params: #{inspect(params)}")

    # Extract key from the _target field: ["condition-1-operator"] -> "1"
    {key, value} =
      case params["_target"] do
        [target_name] ->
          # Parse "condition-KEY-operator" to extract KEY
          case Regex.run(~r/^condition-(.+)-operator$/, target_name) do
            [_, key] -> {key, params[target_name]}
            _ -> {nil, nil}
          end

        _ ->
          {nil, nil}
      end

    Logger.info("[TestEditor] URL operator - key: #{inspect(key)}, value: #{inspect(value)}")

    if key && value do
      test = socket.assigns.test

      Logger.info(
        "[TestEditor] Test before update - ID: #{inspect(Map.get(test, :id))}, struct?: #{is_struct(test)}"
      )

      conditions = test.conditions || %{}

      updated_condition =
        conditions
        |> Map.get(key, %{})
        |> Map.put("operator", value)

      updated_conditions = Map.put(conditions, key, updated_condition)
      # Use struct update syntax to preserve all fields including :id
      updated_test = %{test | conditions: updated_conditions}

      Logger.info("[TestEditor] Test after update - ID: #{inspect(Map.get(updated_test, :id))}")
      Logger.info("[TestEditor] Updated URL operator for condition #{key}: #{value}")

      # Store in process dictionary to persist across update/2 calls
      Process.put({__MODULE__, :local_test}, updated_test)

      # Send the updated test to the parent immediately to prevent it from being overwritten
      send(self(), {:update_test_conditions, updated_test})

      {:noreply, assign(socket, :test, updated_test)}
    else
      Logger.warning("[TestEditor] update_url_operator called with incomplete params")
      {:noreply, socket}
    end
  end

  def handle_event("update_condition", params, socket) do
    Logger.info("[TestEditor] update_condition params: #{inspect(params)}")

    {key, field, value} = extract_condition_params(params)

    Logger.info(
      "[TestEditor] Extracted - key: #{inspect(key)}, field: #{inspect(field)}, value: #{inspect(value)}"
    )

    if key && field && value do
      test = socket.assigns.test
      conditions = test.conditions || %{}
      exchange_data = socket.assigns.exchange_data

      # Build the updated condition step by step
      current_condition = Map.get(conditions, key, %{})
      updated_condition = Map.put(current_condition, field, value)

      # Auto-populate from exchange data and process path extractions
      updated_condition =
        auto_populate_field_value(updated_condition, field, value, exchange_data)

      {updated_condition, validation_error} =
        process_path_extraction(updated_condition, field, value, exchange_data)

      # Update the test with new conditions
      updated_conditions = Map.put(conditions, key, updated_condition)
      updated_test = Map.put(test, :conditions, updated_conditions)

      Logger.info("[TestEditor] Updated condition: #{inspect(updated_condition)}")

      # Store in process dictionary to persist across update/2 calls
      Process.put({__MODULE__, :local_test}, updated_test)

      # Send the updated test to the parent immediately
      send(self(), {:update_test_conditions, updated_test})

      {:noreply,
       socket
       |> assign(:test, updated_test)
       |> update_condition_status(key, updated_condition, validation_error)}
    else
      Logger.warning(
        "[TestEditor] update_condition called with incomplete params: #{inspect(params)}"
      )

      {:noreply, socket}
    end
  end

  def handle_event("update_condition_field_name", params, socket) do
    # Extract field name from the input value
    key = params["key"]
    field_name = params["value"]

    if key && field_name do
      test = socket.assigns.test
      conditions = test.conditions || %{}
      condition = Map.get(conditions, key, %{})
      condition_type = Map.get(condition, "type")

      # Update the field name
      updated_condition = Map.put(condition, "field", field_name)

      # Auto-populate value from exchange data
      exchange_data = socket.assigns.exchange_data

      auto_value =
        case condition_type do
          "header" ->
            # Look up request header (case-insensitive)
            Enum.find_value(Map.get(exchange_data, :request_headers, %{}), "", fn {k, v} ->
              if String.downcase(k) == String.downcase(field_name), do: v
            end)

          "query" ->
            # Look up query parameter (case-sensitive)
            Map.get(Map.get(exchange_data, :query_params, %{}), field_name, "")

          _ ->
            nil
        end

      updated_condition =
        if auto_value && auto_value != "" do
          Map.put(updated_condition, "value", auto_value)
        else
          updated_condition
        end

      updated_conditions = Map.put(conditions, key, updated_condition)
      updated_test = Map.put(test, :conditions, updated_conditions)

      Logger.debug(
        "[TestEditor] Auto-populated condition value for #{condition_type}: #{inspect(auto_value)}"
      )

      {:noreply, assign(socket, :test, updated_test)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  def handle_event("update_exchange_link", _params, socket) do
    exchange_id = Map.get(socket.assigns, :exchange_id_input, "") |> String.trim()

    if exchange_id == "" do
      {:noreply, socket}
    else
      # Validate UUID format
      case Ecto.UUID.cast(exchange_id) do
        {:ok, valid_uuid} ->
          test = socket.assigns.test

          # Fetch the exchange to validate it exists and user has access
          case Ash.get(
                 ReactiveProxy.Proxy.HttpExchange,
                 valid_uuid,
                 actor: socket.assigns.current_user,
                 authorize?: false,
                 tenant: socket.assigns.tenant_id
               ) do
            {:ok, _exchange} ->
              # Update test with new exchange link
              updated_test = Map.put(test, :created_from_request_id, valid_uuid)

              # Refresh exchange data for autocomplete
              exchange_data =
                get_exchange_data(
                  updated_test,
                  socket.assigns.tenant_id,
                  socket.assigns.current_user
                )

              Logger.info("[TestEditor] Updated exchange link to #{valid_uuid}")

              socket =
                socket
                |> assign(:test, updated_test)
                |> assign(:exchange_data, exchange_data)
                |> assign(:exchange_id_input, "")

              {:noreply, socket}

            {:error, _} ->
              Logger.warning("[TestEditor] Exchange not found or access denied: #{valid_uuid}")
              {:noreply, socket}
          end

        :error ->
          Logger.warning("[TestEditor] Invalid UUID format: #{exchange_id}")
          {:noreply, socket}
      end
    end
  end

  def handle_event("clear_exchange_link", _params, socket) do
    test = socket.assigns.test
    updated_test = Map.put(test, :created_from_request_id, nil)

    # Clear exchange data
    exchange_data = %{
      request_body: "",
      response_body: "",
      status_code: nil,
      method: nil,
      response_time_ms: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_header_names: [],
      response_header_names: [],
      query_param_names: []
    }

    Logger.info("[TestEditor] Cleared exchange link")

    socket =
      socket
      |> assign(:test, updated_test)
      |> assign(:exchange_data, exchange_data)

    {:noreply, socket}
  end

  def handle_event("repopulate_response", _params, socket) do
    test = socket.assigns.test
    exchange_id = Map.get(test, :created_from_request_id)

    if exchange_id do
      case Ash.get(
             ReactiveProxy.Proxy.HttpExchange,
             exchange_id,
             actor: socket.assigns.current_user,
             authorize?: false,
             tenant: socket.assigns.tenant_id
           ) do
        {:ok, exchange} ->
          # Update only response fields, keeping conditions and assertions unchanged
          # Filter out illegal headers like content-length and date
          normalized_headers =
            exchange.response_headers
            |> normalize_headers_for_ui()
            |> filter_illegal_headers()

          updated_test =
            test
            |> Map.put(:status_code, exchange.status_code)
            |> Map.put(:response_headers, normalized_headers)
            |> Map.put(:response_text_body, exchange.response_text_body)
            |> Map.put(:response_binary_body, exchange.response_binary_body)
            |> Map.put(:response_body_file_path, exchange.response_body_file_path)
            |> Map.put(:response_content_type, exchange.response_content_type)
            |> Map.put(:response_body_size, exchange.response_body_size)
            |> Map.put(:response_storage_type, exchange.response_storage_type)
            |> Map.put(:response_is_truncated, exchange.response_is_truncated)

          Logger.info("[TestEditor] Repopulated response data from exchange #{exchange_id}")

          {:noreply, assign(socket, :test, updated_test)}

        {:error, error} ->
          Logger.error(
            "[TestEditor] Failed to fetch exchange for repopulation: #{inspect(error)}"
          )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Assertion event handlers

  def handle_event("add_assertion", %{"path" => path}, socket) do
    Logger.debug("[TestEditor] ===== ADD ASSERTION START =====")
    Logger.debug("[TestEditor] Adding assertion at path: #{path}")

    test = socket.assigns.test

    Logger.debug(
      "[TestEditor] Current test.assertions: #{inspect(Map.get(test, :assertions), pretty: true)}"
    )

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)

    # Strip "probe" prefix if this is a request assertion
    local_path = strip_request_prefix(path)

    # Navigate to the group at the given path
    group = get_in_path(assertions, local_path)

    # Add new assertion with default values based on request vs response
    # Populate with actual data from the linked request/exchange
    exchange_data =
      get_exchange_data(test, socket.assigns.tenant_id, socket.assigns.current_user)

    Logger.debug(
      "[TestEditor] Exchange data loaded - request_body: #{String.length(exchange_data.request_body || "")} bytes, response_body: #{String.length(exchange_data.response_body || "")} bytes, status: #{inspect(exchange_data.status_code)}, method: #{inspect(exchange_data.method)}"
    )

    new_assertion =
      if request_assertion_path?(path) do
        # For request assertions, prefer: body > method > header
        cond do
          exchange_data.request_body != "" ->
            %{
              "id" => Ecto.UUID.generate(),
              "type" => "request_body",
              "operator" => "equals",
              "value" => exchange_data.request_body,
              "enabled" => true,
              "description" => ""
            }

          exchange_data.method ->
            %{
              "id" => Ecto.UUID.generate(),
              "type" => "request_method",
              "operator" => "equals",
              "value" => exchange_data.method,
              "enabled" => true,
              "description" => ""
            }

          true ->
            %{
              "id" => Ecto.UUID.generate(),
              "type" => "request_header",
              "operator" => "equals",
              "value" => "",
              "header_name" => "",
              "enabled" => true,
              "description" => ""
            }
        end
      else
        # For response assertions, prefer response body first
        %{
          "id" => Ecto.UUID.generate(),
          "type" => "response_body",
          "operator" => "equals",
          "value" => exchange_data.response_body || "",
          "enabled" => true,
          "description" => ""
        }
      end

    # Store exchange data in socket for later use (e.g., when user changes header name)
    socket = assign(socket, :exchange_data, exchange_data)

    current_assertions = Map.get(group, "assertions", [])

    # Ensure the group has the full structure required by AssertionBuilder
    # When adding to an empty group, we need to include all required keys
    updated_group =
      group
      |> Map.put_new("combinator", "and")
      |> Map.put_new("not", false)
      |> Map.put_new("enabled", true)
      |> Map.put_new("groups", [])
      |> Map.put("assertions", current_assertions ++ [new_assertion])

    # Update the assertions structure
    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Logger.debug(
      "[TestEditor] Updated assertions structure: #{inspect(updated_assertions, pretty: true)}"
    )

    # Store in process dictionary to persist across updates
    Process.put({__MODULE__, :local_test}, updated_test)
    Logger.debug("[TestEditor] Stored in Process dict")

    # Notify parent to update its selected_test
    send(self(), {:update_editor_test, updated_test})
    Logger.debug("[TestEditor] Sent message to parent")

    Logger.debug("[TestEditor] Successfully added assertion")
    Logger.debug("[TestEditor] ===== ADD ASSERTION END (returning with updated test) =====")

    {:noreply, assign(socket, :test, updated_test)}
  rescue
    e ->
      Logger.error("[TestEditor] Error adding assertion: #{inspect(e)}")
      Logger.error("[TestEditor] Stacktrace: #{inspect(__STACKTRACE__)}")

      socket = notify_error(socket, "Failed to add assertion. Please try again.")
      {:noreply, socket}
  end

  def handle_event("remove_assertion", %{"path" => path, "index" => index_str}, socket) do
    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    updated_assertions_list = List.delete_at(current_assertions, index)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("add_assertion_group", %{"path" => path}, socket) do
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)

    # Add new group with default structure
    new_group = %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "assertions" => [],
      "groups" => []
    }

    current_groups = Map.get(group, "groups", [])

    # Ensure the group has the full structure required by AssertionBuilder
    # When adding to an empty group, we need to include all required keys
    updated_group =
      group
      |> Map.put_new("combinator", "and")
      |> Map.put_new("not", false)
      |> Map.put_new("enabled", true)
      |> Map.put_new("assertions", [])
      |> Map.put("groups", current_groups ++ [new_group])

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_assertion_group", %{"path" => path}, socket) do
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    # Parse path to get parent path and index
    case parse_group_path(local_path) do
      {parent_path, index} ->
        parent_group = get_in_path(assertions, parent_path)
        current_groups = Map.get(parent_group, "groups", [])
        updated_groups = List.delete_at(current_groups, index)
        updated_parent = Map.put(parent_group, "groups", updated_groups)

        updated_assertions = put_in_path(assertions, parent_path, updated_parent)
        updated_test = put_assertions_for_path(test, path, updated_assertions)

        Process.put({__MODULE__, :local_test}, updated_test)

        {:noreply, assign(socket, :test, updated_test)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_assertion_combinator", %{"path" => path}, socket) do
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_combinator = Map.get(group, "combinator", "and")
    new_combinator = if current_combinator == "and", do: "or", else: "and"
    updated_group = Map.put(group, "combinator", new_combinator)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("toggle_assertion_group_not", %{"path" => path}, socket) do
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_not = Map.get(group, "not", false)
    updated_group = Map.put(group, "not", !current_not)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("toggle_assertion_enabled", %{"path" => path, "index" => index_str}, socket) do
    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)
    current_enabled = Map.get(assertion, "enabled", true)
    updated_assertion = Map.put(assertion, "enabled", !current_enabled)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("toggle_assertion_group_enabled", %{"path" => path}, socket) do
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_enabled = Map.get(group, "enabled", true)
    updated_group = Map.put(group, "enabled", !current_enabled)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("update_assertion_type", params, socket) do
    Logger.debug("[TestEditor] update_assertion_type params: #{inspect(params)}")

    # Find the field name that matches "assertion_type_*"
    field_name =
      Enum.find(Map.keys(params), fn key -> String.starts_with?(key, "assertion_type_") end)

    if field_name do
      # Extract path and index from field name: "assertion_type_{path}_{index}"
      # Example: "assertion_type__0" or "assertion_type_groups.0_1" or "assertion_type_request_0"
      parts = String.split(field_name, "_")
      # Remove "assertion" and "type" prefix
      [_assertion, _type | rest] = parts
      # Last part is index, everything else is path
      {index_str, path_parts} = List.pop_at(rest, -1)
      path = Enum.join(path_parts, "_")

      # The selected value
      type = params[field_name]

      Logger.debug(
        "[TestEditor] Extracted: path=#{inspect(path)}, index=#{inspect(index_str)}, type=#{inspect(type)}"
      )

      index = String.to_integer(index_str)
      test = socket.assigns.test

      # Get assertions for this path (request or response)
      assertions = get_assertions_for_path(test, path)
      local_path = strip_request_prefix(path)

      group = get_in_path(assertions, local_path)
      current_assertions = Map.get(group, "assertions", [])
      assertion = Enum.at(current_assertions, index)

      # Get exchange data to populate defaults with actual values
      exchange_data =
        get_exchange_data(test, socket.assigns.tenant_id, socket.assigns.current_user)

      # Update type and reset operator/value to defaults for the new type (using exchange data)
      {default_operator, default_value} = get_defaults_for_type(type, exchange_data)

      updated_assertion =
        assertion
        |> Map.put("type", type)
        |> Map.put("operator", default_operator)
        |> Map.put("value", default_value)
        |> Map.delete("header_name")

      updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
      updated_group = Map.put(group, "assertions", updated_assertions_list)

      updated_assertions = put_in_path(assertions, local_path, updated_group)
      updated_test = put_assertions_for_path(test, path, updated_assertions)

      Process.put({__MODULE__, :local_test}, updated_test)

      {:noreply, assign(socket, :test, updated_test)}
    else
      Logger.error("[TestEditor] No assertion_type field found in params")
      {:noreply, socket}
    end
  end

  def handle_event("update_assertion_operator", params, socket) do
    Logger.debug("[TestEditor] update_assertion_operator params: #{inspect(params)}")

    # Find the field name that matches "assertion_operator_*"
    field_name =
      Enum.find(Map.keys(params), fn key -> String.starts_with?(key, "assertion_operator_") end)

    if field_name do
      # Extract path and index from field name: "assertion_operator_{path}_{index}"
      # Example: "assertion_operator__0" or "assertion_operator_groups.0_1" or "assertion_operator_request_0"
      parts = String.split(field_name, "_")
      # Remove "assertion" and "operator" prefix
      [_assertion, _operator | rest] = parts
      # Last part is index, everything else is path
      {index_str, path_parts} = List.pop_at(rest, -1)
      path = Enum.join(path_parts, "_")

      # The selected value
      operator = params[field_name]

      Logger.debug(
        "[TestEditor] Extracted: path=#{inspect(path)}, index=#{inspect(index_str)}, operator=#{inspect(operator)}"
      )

      index = String.to_integer(index_str)
      test = socket.assigns.test

      # Get assertions for this path (request or response)
      assertions = get_assertions_for_path(test, path)
      local_path = strip_request_prefix(path)

      group = get_in_path(assertions, local_path)
      current_assertions = Map.get(group, "assertions", [])
      assertion = Enum.at(current_assertions, index)

      # When switching to json_path_equals, backup value and clear it
      # When switching away from json_path_equals, restore backup value
      updated_assertion =
        cond do
          operator == "json_path_equals" ->
            # Backup current value before clearing
            assertion
            |> Map.put("operator", operator)
            |> Map.put("path", "")
            |> Map.put("_value_backup", assertion["value"])
            |> Map.put("value", "")

          assertion["operator"] == "json_path_equals" ->
            # Switching away from json_path_equals - restore backup value if available
            backup_value = assertion["_value_backup"] || ""

            assertion
            |> Map.put("operator", operator)
            |> Map.delete("path")
            |> Map.delete("_value_backup")
            |> Map.put("value", backup_value)

          true ->
            Map.put(assertion, "operator", operator)
        end

      updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
      updated_group = Map.put(group, "assertions", updated_assertions_list)

      updated_assertions = put_in_path(assertions, local_path, updated_group)
      updated_test = put_assertions_for_path(test, path, updated_assertions)

      Process.put({__MODULE__, :local_test}, updated_test)

      {:noreply, assign(socket, :test, updated_test)}
    else
      Logger.error("[TestEditor] No assertion_operator field found in params")
      {:noreply, socket}
    end
  end

  def handle_event("update_assertion_value", params, socket) do
    Logger.debug("[TestEditor.update_assertion_value] params: #{inspect(params)}")

    {path, index_str, value} = extract_assertion_value_params(params)

    if index_str do
      updated_test = update_assertion_value(socket.assigns.test, path, index_str, value, params)
      Process.put({__MODULE__, :local_test}, updated_test)
      {:noreply, assign(socket, :test, updated_test)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("update_assertion_header_name", params, socket) do
    case extract_header_name_params(params) do
      {nil, _, _} ->
        {:noreply, socket}

      {_, nil, _} ->
        {:noreply, socket}

      {_, _, nil} ->
        {:noreply, socket}

      {path, index_str, header_name} ->
        updated_test = update_assertion_header(socket, path, index_str, header_name)
        Process.put({__MODULE__, :local_test}, updated_test)
        {:noreply, assign(socket, :test, updated_test)}
    end
  end

  def handle_event("update_assertion_description", params, socket) do
    # Handle both old form-based params and new phx-value params
    {path, index_str, description} =
      case params do
        %{"path" => p, "index" => i, "description" => d} -> {p, i, d}
        %{"value" => d} -> {params["path"], params["index"], d}
        _ -> {nil, nil, nil}
      end

    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)
    updated_assertion = Map.put(assertion, "description", description)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("update_assertion_json_path", params, socket) do
    # Handle JSONPath field updates for json_path_equals operator
    {path, index_str, json_path} =
      case params do
        %{"path" => p, "index" => i, "json_path" => jp} -> {p, i, jp}
        %{"value" => jp} -> {params["path"], params["index"], jp}
        _ -> {nil, nil, nil}
      end

    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)
    updated_assertion = Map.put(assertion, "path", json_path)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("update_assertion_schema", params, socket) do
    # Handle JSON Schema field updates for json_schema operator
    {path, index_str, schema_str} =
      case params do
        %{"path" => p, "index" => i, "schema" => s} -> {p, i, s}
        %{"value" => s} -> {params["path"], params["index"], s}
        _ -> {nil, nil, nil}
      end

    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)

    # Parse JSON schema string to map
    schema =
      case Jason.decode(schema_str) do
        {:ok, parsed} -> parsed
        {:error, _} -> schema_str
      end

    updated_assertion = Map.put(assertion, "schema", schema)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("toggle_normalize_json", %{"path" => path, "index" => index_str}, socket) do
    # Toggle normalize_json flag for response_body equals operator
    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)
    current_normalize = Map.get(assertion, "normalize_json", false)
    updated_assertion = Map.put(assertion, "normalize_json", !current_normalize)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event(
        "update_assertion_ignore_fields",
        %{"path" => path, "index" => index_str, "value" => ignore_fields},
        socket
      ) do
    # Update ignore_fields for response_body equals operator
    index = String.to_integer(index_str)
    test = socket.assigns.test

    # Get assertions for this path (request or response)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)
    updated_assertion = Map.put(assertion, "ignore_fields", ignore_fields)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)

    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Process.put({__MODULE__, :local_test}, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  @impl true
  def handle_event("toggle_ignore_rules", _params, socket) do
    {:noreply, assign(socket, :show_ignore_rules, !socket.assigns.show_ignore_rules)}
  end

  @impl true
  def handle_event(
        "remove_ignore_rule",
        %{"rule-type" => rule_type, "identifier" => identifier},
        socket
      ) do
    alias ReactiveProxy.Testing.IgnoreRuleMatcher
    alias ReactiveProxy.Testing.Test

    test = socket.assigns.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      # Remove the ignore rule
      updated_rules = IgnoreRuleMatcher.remove_ignore_rule(test, rule_type, identifier)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          # Update local test state
          Process.put({__MODULE__, :local_test}, updated_test)
          socket = assign(socket, :test, updated_test)
          {:noreply, socket}

        {:error, error} ->
          Logger.error("[TestEditor] Failed to remove ignore rule: #{inspect(error)}")
          socket = assign(socket, :form_error, "Failed to remove ignore rule")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("[TestEditor] Exception removing ignore rule: #{inspect(e)}")
        socket = assign(socket, :form_error, "An error occurred while removing the ignore rule")
        {:noreply, socket}
    end
  end

  # Helper functions for form field updates

  # Helper to update a field only if value is provided
  defp maybe_update_field(test, _key, nil), do: test
  defp maybe_update_field(test, key, value), do: Map.put(test, key, value)

  defp maybe_update_int_field(test, _key, nil), do: test
  defp maybe_update_int_field(test, _key, ""), do: test

  defp maybe_update_int_field(test, key, value) when is_binary(value) do
    case Integer.parse(value) do
      {int_val, _} -> Map.put(test, key, int_val)
      :error -> test
    end
  end

  defp maybe_update_int_field(test, key, value) when is_integer(value) do
    Map.put(test, key, value)
  end

  defp maybe_update_bool_field(test, _key, nil), do: test

  defp maybe_update_bool_field(test, key, value) do
    bool_val = value in ["true", true, "1", 1]
    Map.put(test, key, bool_val)
  end

  defp maybe_update_uuid_field(test, _key, nil), do: test
  defp maybe_update_uuid_field(test, _key, ""), do: Map.put(test, :environment_id, nil)

  defp maybe_update_uuid_field(test, key, value) when is_binary(value) do
    Map.put(test, key, value)
  end

  # Helper functions for conditions

  defp generate_next_condition_key(conditions) do
    max_num =
      conditions
      |> Map.keys()
      |> Enum.map(&parse_condition_key_number/1)
      |> Enum.max(fn -> -1 end)

    next_num = max_num + 1
    if next_num == 0, do: "0", else: "item_#{next_num}"
  end

  defp parse_condition_key_number("0"), do: 0
  defp parse_condition_key_number("item_" <> num), do: String.to_integer(num)
  defp parse_condition_key_number(num) when is_binary(num), do: String.to_integer(num)
  defp parse_condition_key_number(_), do: 0

  defp build_condition_defaults(test, exchange_data) do
    host = get_host_from_test(test)
    path = get_path_from_description(test)
    port = Map.get(exchange_data, :port) || ""

    %{
      url: build_url_from_test(test, host, path),
      host: host,
      path: path,
      method: get_method_from_test(test),
      protocol: guess_protocol_from_test(test),
      port: if(is_integer(port), do: Integer.to_string(port), else: port)
    }
  end

  defp build_condition_for_type("url", defaults, _),
    do: %{"type" => "url", "operator" => "equals_without_query", "pattern" => defaults.url}

  defp build_condition_for_type("host", defaults, _),
    do: %{"type" => "host", "operator" => "matches", "pattern" => defaults.host}

  defp build_condition_for_type("path", defaults, _),
    do: %{"type" => "path", "operator" => "matches", "pattern" => defaults.path}

  defp build_condition_for_type("method", defaults, _),
    do: %{"type" => "method", "value" => defaults.method}

  defp build_condition_for_type("protocol", defaults, _),
    do: %{"type" => "protocol", "value" => defaults.protocol}

  defp build_condition_for_type("header", _, _),
    do: %{"type" => "header", "field" => "", "operator" => "equals", "value" => ""}

  defp build_condition_for_type("query", _, _),
    do: %{"type" => "query", "field" => "", "operator" => "equals", "value" => ""}

  defp build_condition_for_type("port", defaults, _),
    do: %{"type" => "port", "operator" => "equals", "value" => defaults.port}

  defp build_condition_for_type("request_body", _, _),
    do: %{"type" => "request_body", "operator" => "contains", "value" => ""}

  defp build_condition_for_type("request_body_json", _, exchange_data) do
    base = %{
      "type" => "request_body_json",
      "operator" => "json_path",
      "json_path" => "$",
      "expected_value" => ""
    }

    auto_populate_json_condition(base, exchange_data)
  end

  defp build_condition_for_type("request_body_xml", _, exchange_data) do
    base = %{
      "type" => "request_body_xml",
      "operator" => "xpath",
      "xpath" => "/*",
      "expected_value" => ""
    }

    auto_populate_xml_condition(base, exchange_data)
  end

  defp build_condition_for_type(type, _, _), do: %{"type" => type}

  defp auto_populate_json_condition(base, exchange_data) do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_json_path_value(request_body, "$") do
      {:ok, extracted_value} when extracted_value != nil ->
        Map.put(base, "expected_value", extracted_value)

      _ ->
        base
    end
  end

  defp auto_populate_xml_condition(base, exchange_data) do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_xpath_value(request_body, "/*") do
      {:ok, extracted_value} when extracted_value != nil ->
        Map.put(base, "expected_value", extracted_value)

      _ ->
        base
    end
  end

  # Helper functions for assertion values

  defp extract_assertion_value_params(params) do
    case {params["path"], params["index"], params["value"]} do
      {p, i, v} when is_binary(p) and is_binary(i) ->
        {p, i, v}

      _ ->
        extract_from_encoded_field_name(params, "assertion_value_")
    end
  end

  defp extract_from_encoded_field_name(params, prefix) do
    field_name = Enum.find(Map.keys(params), &String.starts_with?(&1, prefix))

    if field_name do
      parts = String.split(field_name, "_")
      # Remove prefix parts ("assertion", "value")
      rest = Enum.drop(parts, 2)
      {idx_str, path_parts} = List.pop_at(rest, -1)
      extracted_path = Enum.join(path_parts, "_")
      {extracted_path, idx_str, params[field_name]}
    else
      {"", nil, params["value"]}
    end
  end

  defp update_assertion_value(test, path, index_str, value, params) do
    index = String.to_integer(index_str)
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)

    Logger.debug("[TestEditor.update_assertion_value] path=#{path}, index=#{index}")

    parsed_value = parse_assertion_value(assertion, value, params)
    Logger.debug("[TestEditor.update_assertion_value] parsed value: #{inspect(parsed_value)}")

    updated_assertion = Map.put(assertion, "value", parsed_value)
    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)
    updated_assertions = put_in_path(assertions, local_path, updated_group)
    updated_test = put_assertions_for_path(test, path, updated_assertions)

    Logger.debug(
      "[TestEditor.update_assertion_value] updated_test.assertions: #{inspect(Map.get(updated_test, :assertions), pretty: true)}"
    )

    updated_test
  end

  defp parse_assertion_value(%{"type" => "status_code", "operator" => "in_range"}, _value, params) do
    min = String.to_integer(params["min"] || "200")
    max = String.to_integer(params["max"] || "299")
    [min, max]
  end

  defp parse_assertion_value(%{"type" => "status_code", "operator" => "one_of"}, value, _params) do
    (value || "")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.to_integer/1)
  end

  defp parse_assertion_value(%{"type" => type}, value, _params)
       when type in ["response_time", "status_code"] do
    String.to_integer(value || "0")
  end

  defp parse_assertion_value(_assertion, value, _params), do: value || ""

  # Helper functions for assertion headers

  defp extract_header_name_params(%{"path" => p, "index" => i, "header_name" => h}), do: {p, i, h}

  defp extract_header_name_params(%{"value" => h} = params),
    do: {params["path"], params["index"], h}

  defp extract_header_name_params(_), do: {nil, nil, nil}

  defp update_assertion_header(socket, path, index_str, header_name) do
    index = String.to_integer(index_str)
    test = socket.assigns.test
    assertions = get_assertions_for_path(test, path)
    local_path = strip_request_prefix(path)

    group = get_in_path(assertions, local_path)
    current_assertions = Map.get(group, "assertions", [])
    assertion = Enum.at(current_assertions, index)

    exchange_data = get_exchange_data(test, socket.assigns.tenant_id, socket.assigns.current_user)
    lookup_value = lookup_header_value(assertion, header_name, exchange_data)

    updated_assertion =
      assertion
      |> Map.put("header_name", header_name)
      |> Map.put("value", lookup_value)

    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)
    updated_assertions = put_in_path(assertions, local_path, updated_group)
    put_assertions_for_path(test, path, updated_assertions)
  end

  defp lookup_header_value(%{"type" => "request_header"}, header_name, exchange_data) do
    lookup_header_case_insensitive(exchange_data.request_headers, header_name)
  end

  defp lookup_header_value(%{"type" => "response_header"}, header_name, exchange_data) do
    lookup_header_case_insensitive(exchange_data.response_headers, header_name)
  end

  defp lookup_header_value(%{"type" => "request_query"}, header_name, exchange_data) do
    Map.get(exchange_data.query_params, header_name, "")
  end

  defp lookup_header_value(_assertion, _header_name, _exchange_data), do: ""

  defp lookup_header_case_insensitive(headers, header_name) do
    Enum.find_value(headers, "", fn {key, value} ->
      if String.downcase(key) == String.downcase(header_name), do: value
    end)
  end

  # Helper functions for assertion path navigation

  # Normalize request assertion from form data
  defp normalize_request_assertion(assertion) do
    # Handle one_of operator value (comma-separated string to list)
    assertion =
      if Map.get(assertion, "operator") == "one_of" do
        value = Map.get(assertion, "value", "")

        list_value =
          if is_binary(value) do
            value
            |> String.split(",")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))
          else
            value
          end

        Map.put(assertion, "value", list_value)
      else
        assertion
      end

    # Handle json_schema operator (parse JSON string to map)
    assertion =
      if Map.get(assertion, "operator") == "json_schema" do
        schema = Map.get(assertion, "schema", "{}")

        parsed_schema =
          if is_binary(schema) do
            case Jason.decode(schema) do
              {:ok, decoded} -> decoded
              _ -> %{}
            end
          else
            schema
          end

        Map.put(assertion, "schema", parsed_schema)
      else
        assertion
      end

    assertion
  end

  defp get_in_path(assertions, ""), do: assertions

  defp get_in_path(assertions, path) do
    path
    |> String.split(".")
    |> Enum.reduce(assertions, fn segment, acc ->
      case segment do
        "groups" ->
          acc

        index_str ->
          index = String.to_integer(index_str)
          groups = Map.get(acc, "groups", [])
          Enum.at(groups, index, %{})
      end
    end)
  end

  defp put_in_path(_assertions, "", updated_group), do: updated_group

  defp put_in_path(assertions, path, updated_group) do
    segments = String.split(path, ".")
    do_put_in_path(assertions, segments, updated_group)
  end

  defp do_put_in_path(_current, [], updated_group), do: updated_group

  defp do_put_in_path(current, ["groups", index_str | rest], updated_group) do
    index = String.to_integer(index_str)
    groups = Map.get(current, "groups", [])

    updated_nested = do_put_in_path(Enum.at(groups, index, %{}), rest, updated_group)
    updated_groups = List.replace_at(groups, index, updated_nested)

    Map.put(current, "groups", updated_groups)
  end

  defp parse_group_path(path) do
    case String.split(path, ".") |> Enum.reverse() do
      [index_str, "groups" | rest] ->
        parent_path = rest |> Enum.reverse() |> Enum.join(".")
        {parent_path, String.to_integer(index_str)}

      _ ->
        nil
    end
  end

  # Get defaults for assertion type with exchange data
  defp get_defaults_for_type("response_time", exchange_data) do
    # Use actual response time from exchange, or default to 500ms
    default_value = exchange_data.response_time_ms || 500
    {"less_than", default_value}
  end

  defp get_defaults_for_type("response_status", exchange_data),
    do: {"equals", to_string(exchange_data.status_code || 200)}

  defp get_defaults_for_type("status_code", exchange_data),
    do: {"equals", to_string(exchange_data.status_code || 200)}

  defp get_defaults_for_type("response_header", _exchange_data), do: {"equals", ""}

  defp get_defaults_for_type("response_body", exchange_data),
    do: {"equals", exchange_data.response_body || ""}

  defp get_defaults_for_type("request_header", _exchange_data), do: {"equals", ""}

  defp get_defaults_for_type("request_body", exchange_data),
    do: {"equals", exchange_data.request_body || ""}

  defp get_defaults_for_type("request_method", exchange_data),
    do: {"equals", exchange_data.method || "GET"}

  defp get_defaults_for_type("request_query", _exchange_data), do: {"equals", ""}
  defp get_defaults_for_type(_, _exchange_data), do: {"equals", ""}

  # Helper functions for request assertion paths
  # Request assertions are stored at test.assertions.request
  # Paths from AssertionBuilder will be "probe" or "request.groups.0" etc.

  defp request_assertion_path?(path) do
    path == "probe" || String.starts_with?(path, "request.")
  end

  defp strip_request_prefix("probe"), do: ""
  defp strip_request_prefix("request." <> rest), do: rest
  defp strip_request_prefix(path), do: path

  defp get_assertions_for_path(test, path) do
    if request_assertion_path?(path) do
      # Request assertions - get from test.assertions.request
      assertions_map = Map.get(test, :assertions, %{})
      Map.get(assertions_map, "request", %{})
    else
      # Response assertions - get from test.assertions
      Map.get(test, :assertions, %{})
    end
  end

  defp put_assertions_for_path(test, path, updated_assertions) do
    if request_assertion_path?(path) do
      # Request assertions - save to test.assertions.request
      assertions_map = Map.get(test, :assertions, %{})
      updated_assertions_map = Map.put(assertions_map, "request", updated_assertions)
      Map.put(test, :assertions, updated_assertions_map)
    else
      # Response assertions - save to test.assertions
      Map.put(test, :assertions, updated_assertions)
    end
  end

  defp perform_save(test, final_params, _test_params, tenant_id, current_user, socket) do
    # Filter params to only accepted fields for the Test resource
    accepted_fields = [
      "name",
      "description",
      "type",
      "enabled",
      "priority",
      "conditions",
      "assertions",
      "response_delay_ms",
      "request_headers",
      "query_params",
      "request_text_body",
      "request_binary_body",
      "request_body_file_path",
      "request_content_type",
      "request_body_size",
      "request_storage_type",
      "request_is_truncated",
      "status_code",
      "response_headers",
      "response_text_body",
      "response_binary_body",
      "response_body_file_path",
      "response_content_type",
      "response_body_size",
      "response_storage_type",
      "response_is_truncated",
      "response_time_ms",
      "client_ip",
      "user_agent",
      "created_from_request_id"
    ]

    filtered_params = Map.take(final_params, accepted_fields)

    # Add tenant_id only for create, not for update
    final_params_with_tenant =
      if Map.get(test, :id) do
        # For update, don't include tenant_id
        filtered_params
      else
        # For create, include tenant_id
        Map.put(filtered_params, "tenant_id", tenant_id)
      end

    Logger.info(
      "[TestEditor.save] filtered_params: #{inspect(filtered_params, pretty: true, limit: :infinity)}"
    )

    Logger.info(
      "[TestEditor.save] filtered_params[assertions]: #{inspect(filtered_params["assertions"], pretty: true)}"
    )

    Logger.info(
      "[TestEditor.save] filtered_params[request_headers]: #{inspect(filtered_params["request_headers"], pretty: true)}"
    )

    result =
      if Map.get(test, :id) do
        Logger.info("[TestEditor.save] Updating existing test with id: #{test.id}")

        # CRITICAL: We must reload the test fresh from the database before updating.
        # The `test` in socket.assigns has been modified in memory (e.g., assertions, request_headers).
        # When we pass the modified test to Ash.update, Ash compares the params to the struct's
        # current values, not the database values. Since our params equal the modified struct's
        # values, Ash doesn't see any changes to apply.
        # By reloading from DB, Ash will correctly detect that the params differ from DB values.
        case Ash.get(Testing.Test, test.id, tenant: tenant_id, authorize?: false) do
          {:ok, fresh_test} ->
            Logger.info("[TestEditor.save] Reloaded fresh test from DB")

            Logger.info(
              "[TestEditor.save] Fresh test.assertions: #{inspect(fresh_test.assertions, pretty: true)}"
            )

            Logger.info(
              "[TestEditor.save] Fresh test.request_headers: #{inspect(fresh_test.request_headers, pretty: true)}"
            )

            Ash.update(fresh_test, filtered_params,
              actor: current_user,
              tenant: tenant_id,
              authorize?: true
            )

          {:error, error} ->
            Logger.error("[TestEditor.save] Failed to reload test: #{inspect(error)}")
            {:error, error}
        end
      else
        Ash.create(Testing.Test, final_params_with_tenant,
          actor: current_user,
          tenant: tenant_id,
          authorize?: true
        )
      end

    case result do
      {:ok, saved_test} ->
        Logger.info(
          "[TestEditor.save] SUCCESS! Saved test.assertions: #{inspect(saved_test.assertions, pretty: true)}"
        )

        Logger.info(
          "[TestEditor.save] SUCCESS! Saved test.request_headers: #{inspect(saved_test.request_headers, pretty: true)}"
        )

        send(self(), {:test_saved, if(Map.get(test, :id), do: :updated, else: :created)})
        {:noreply, socket}

      {:error, changeset} ->
        Logger.error("[TestEditor] Failed to save test: #{inspect(changeset)}")
        socket = assign(socket, :form_error, "Failed to save test")
        {:noreply, socket}
    end
  end

  # Helper functions

  defp count_ignore_rules(nil), do: 0
  defp count_ignore_rules(rules) when not is_map(rules), do: 0

  defp count_ignore_rules(rules) do
    body_rules = Map.get(rules, "body", %{})
    header_rules = Map.get(rules, "headers", %{})
    status_rules = Map.get(rules, "status_code", %{})

    # Count body rules including granular options
    body_count =
      if(body_rules["ignore_all"] == true, do: 1, else: 0) +
        if(body_rules["ignore_value_changes"] == true, do: 1, else: 0) +
        if(body_rules["ignore_structural_changes"] == true, do: 1, else: 0) +
        if(body_rules["ignore_array_length_changes"] == true, do: 1, else: 0) +
        length(Map.get(body_rules, "ignored_field_patterns", []))

    # Count header rules including ignore_all and ignore_value_changes
    header_count =
      if(header_rules["ignore_all"] == true, do: 1, else: 0) +
        if(header_rules["ignore_value_changes"] == true, do: 1, else: 0) +
        length(Map.get(header_rules, "ignored", [])) +
        length(Map.get(header_rules, "ignored_patterns", []))

    # Count status code rules including allowed_status_codes
    status_count =
      if(status_rules["ignore_changes"] == true, do: 1, else: 0) +
        length(Map.get(status_rules, "ignored_transitions", [])) +
        length(Map.get(status_rules, "allowed_status_codes", []))

    body_count + header_count + status_count
  end

  defp condition_types do
    [
      {"URL Pattern", "url"},
      {"Host Pattern", "host"},
      {"Path Pattern", "path"},
      {"HTTP Method", "method"},
      {"Protocol", "protocol"},
      {"Header", "header"},
      {"Query Parameter", "query"},
      {"Port", "port"},
      {"Request Body", "request_body"},
      {"Request Body JSON", "request_body_json"},
      {"Request Body XML", "request_body_xml"}
    ]
  end

  # Removed unused function map_to_list/1

  # Removed unused function atomize_keys/1

  # Helper functions for smart condition defaults

  defp get_host_from_test(test) do
    # Try to get host from request headers
    headers = test.request_headers || %{}
    host = headers["host"] || headers["Host"] || ""

    # If host includes port, keep it for now (user can edit)
    host
  end

  defp get_path_from_description(test) do
    # Try to extract path from name like "Test from GET https://example.com/api/users"
    name = test.name || ""
    description = test.description || ""

    # Try name first
    case Regex.run(~r/https?:\/\/[^\/]+(\/.*)/, name) do
      [_, path] ->
        path

      _ ->
        # Fallback to description
        case Regex.run(~r/https?:\/\/[^\/]+(\/.*)/, description) do
          [_, path] -> path
          _ -> "/"
        end
    end
  end

  @http_method_url_pattern ~r/(?:GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s+(https?:\/\/\S+)/
  @simple_url_pattern ~r/(https?:\/\/\S+)/

  defp build_url_from_test(test, host, path) do
    name = test.name || ""
    description = test.description || ""

    extract_url_from_method_pattern(name) ||
      extract_url_from_method_pattern(description) ||
      extract_simple_url(name) ||
      extract_simple_url(description) ||
      build_url_from_host(test, host, path)
  end

  defp extract_url_from_method_pattern(text) do
    case Regex.run(@http_method_url_pattern, text) do
      [_, url] -> url
      _ -> nil
    end
  end

  defp extract_simple_url(text) do
    case Regex.run(@simple_url_pattern, text) do
      [_, url] -> url
      _ -> nil
    end
  end

  defp build_url_from_host(test, host, path) when host != "" do
    protocol = guess_protocol_from_test(test)
    "#{protocol}://#{host}#{path}"
  end

  defp build_url_from_host(_test, _host, _path), do: ""

  defp guess_protocol_from_test(test) do
    # Check description for https
    description = test.description || ""

    cond do
      String.contains?(description, "https://") -> "https"
      String.contains?(description, "http://") -> "http"
      # Default to https
      true -> "https"
    end
  end

  defp get_method_from_test(test) do
    # Try to find method condition in the conditions map
    conditions = test.conditions || %{}

    method_condition =
      Enum.find_value(conditions, fn {_key, condition} ->
        if is_map(condition) && condition["type"] == "method" do
          condition["value"]
        end
      end)

    method_condition || "GET"
  end

  defp prepare_test_params(params) do
    params
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("priority", 100, &to_integer/1)
    |> Map.update("status_code", 200, &to_integer/1)
    |> Map.update("response_delay_ms", 0, &to_integer/1)
    |> decode_json_fields()
  end

  defp to_integer(value) when is_binary(value), do: String.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(_), do: 0

  defp decode_json_fields(params) do
    params
    |> Map.update("response_headers", %{}, &decode_json/1)

    # Don't decode assertions here as it's already handled in map_to_list
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> if String.contains?(value, "["), do: [], else: %{}
    end
  end

  defp decode_json(value), do: value

  # Removed unused function update_mock_id_condition/2

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mt-3">
      <%= if @form_error do %>
        <div class="bg-red-50 border border-red-400 text-red-700 px-4 py-3 rounded mb-4">
          {@form_error}
        </div>
      <% end %>

      <form phx-target={@myself} phx-change="validate" phx-submit="save">
        <%!-- Page title with column headers on same line --%>
        <div class="flex flex-wrap xl:flex-nowrap gap-4 sm:gap-6 mb-4">
          <div class="w-full xl:flex-1 xl:min-w-[300px]">
            <h2 class="text-lg font-bold text-gray-900 dark:text-white">
              <%= if Map.get(@test, :id) do %>
                {case to_string(Map.get(@test, :type)) do
                  "probe" -> "Edit Probe"
                  "spy" -> "Edit Spy"
                  "assert" -> "Edit Assert"
                  _ -> "Edit Mock"
                end}
              <% else %>
                {case to_string(Map.get(@test, :type)) do
                  "probe" -> "Create New Probe"
                  "spy" -> "Create New Spy"
                  "assert" -> "Create New Assert"
                  _ -> "Create New Mock"
                end}
              <% end %>
            </h2>
          </div>
          <div class="hidden xl:block xl:flex-1 xl:min-w-[300px]">
            <div class="flex items-center justify-between">
              <h3 class="text-lg font-bold text-gray-900 dark:text-white">
                {cond do
                  to_string(Map.get(@test, :type)) == "mock" -> "Mock Response"
                  true -> "Response Assertions"
                end}
              </h3>
              <%= if to_string(Map.get(@test, :type)) == "mock" && Map.get(@test, :created_from_request_id) do %>
                <button
                  type="button"
                  phx-click="repopulate_response"
                  phx-target={@myself}
                  data-confirm="This will replace all current mock response data with data from the linked exchange. Continue?"
                  class="inline-flex items-center gap-1 px-2 py-1 text-sm text-blue-600 hover:text-blue-700 dark:text-blue-400 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                  title="Repopulate from linked exchange"
                >
                  <.icon name="hero-arrow-path" class="w-4 h-4" />
                  <span>Repopulate</span>
                </button>
              <% end %>
            </div>
          </div>
          <div
            :if={to_string(Map.get(@test, :type)) == "mock"}
            class="hidden xl:block xl:flex-1 xl:min-w-[300px]"
          >
            <h3 class="text-lg font-bold text-gray-900 dark:text-white">
              Request Assertions
            </h3>
          </div>
        </div>

        <%!-- Three column flex layout --%>
        <div class="flex flex-wrap xl:flex-nowrap gap-4 sm:gap-6">
          <%!-- LEFT COLUMN: Basic fields and conditions --%>
          <div class="w-full xl:flex-1 xl:min-w-[300px] space-y-4 self-start">
            <%!-- Test ID (non-editable, only shown for existing tests) --%>
            <%= if Map.get(@test, :id) do %>
              <div>
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                  Test ID
                </label>
                <div class="flex items-center gap-2 w-full px-3 py-2 border border-gray-300 rounded-md bg-gray-50 dark:bg-gray-800 dark:border-gray-600">
                  <code class="flex-1 text-sm font-mono text-gray-900 dark:text-gray-100">
                    {@test.id}
                  </code>
                  <button
                    type="button"
                    phx-hook="CopyContent"
                    id={"copy-test-id-#{@test.id}"}
                    data-copy-text={@test.id}
                    class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                    title="Copy test ID to clipboard"
                  >
                    <.icon name="hero-clipboard-document" class="w-4 h-4" />
                  </button>
                </div>
              </div>
            <% end %>

            <%!-- Linked Exchange --%>
            <div class="bg-gray-50 dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                Linked Exchange
              </label>
              <%= if Map.get(@test, :created_from_request_id) do %>
                <div class="flex items-center gap-2 mb-2">
                  <span class="text-sm text-gray-600 dark:text-gray-400 font-mono flex-1 truncate">
                    {Map.get(@test, :created_from_request_id)}
                  </span>
                  <button
                    type="button"
                    phx-hook="CopyContent"
                    id={"copy-exchange-id-#{@test.id}"}
                    data-copy-text={Map.get(@test, :created_from_request_id)}
                    class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                    title="Copy exchange ID"
                  >
                    <.icon name="hero-clipboard-document" class="w-4 h-4" />
                  </button>
                </div>
              <% else %>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-2">
                  No exchange linked
                </p>
              <% end %>
              <div class="flex flex-col sm:flex-row gap-2">
                <input
                  type="text"
                  id="exchange_id_input"
                  placeholder="Paste Exchange ID"
                  value={Map.get(assigns, :exchange_id_input, "")}
                  phx-change="set_exchange_id_input"
                  phx-target={@myself}
                  name="exchange_id"
                  class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                />
                <div class="flex gap-2">
                  <button
                    type="button"
                    phx-click="update_exchange_link"
                    phx-target={@myself}
                    class="flex-1 sm:flex-none px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors"
                  >
                    Update
                  </button>
                  <%= if Map.get(@test, :created_from_request_id) do %>
                    <button
                      type="button"
                      phx-click="clear_exchange_link"
                      phx-target={@myself}
                      data-confirm="Clear the link to this exchange? Autocomplete suggestions will no longer be available."
                      class="flex-1 sm:flex-none px-3 py-1 text-sm bg-gray-500 text-white rounded hover:bg-gray-600 transition-colors"
                    >
                      Clear
                    </button>
                  <% end %>
                </div>
              </div>
            </div>

            <%!-- Environment Selection (at the top for visibility) --%>
            <div>
              <label
                for="test_environment_id"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Environment
              </label>
              <select
                id="test_environment_id"
                name="test[environment_id]"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              >
                <option value="" selected={is_nil(Map.get(@test, :environment_id))}>
                  (Global variables only)
                </option>
                <%= for env <- @available_environments do %>
                  <option
                    value={env.id}
                    selected={to_string(Map.get(@test, :environment_id)) == to_string(env.id)}
                  >
                    {env.name}
                  </option>
                <% end %>
              </select>
              <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                Select an environment to use its variables. Use
                <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-400">
                  {"{{VARIABLE}}"}
                </code>
                syntax in URLs, headers, body, conditions, and assertions.
              </p>
            </div>

            <%!-- Basic Fields --%>
            <div>
              <label
                for="test_name"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Name
              </label>
              <input
                type="text"
                id="test_name"
                name="test[name]"
                value={Map.get(@test, :name, "")}
                required
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="Enter test name"
              />
            </div>

            <%!-- Hidden type input - type is determined by the tab context --%>
            <input type="hidden" name="test[type]" value={to_string(Map.get(@test, :type, "mock"))} />

            <div>
              <label
                for="test_description"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Description
              </label>
              <textarea
                id="test_description"
                name="test[description]"
                rows="2"
                class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                placeholder="Describe what this test does"
              ><%= Map.get(@test, :description, "") %></textarea>
            </div>

            <%!-- Probe Specific Fields --%>
            <%= if to_string(Map.get(@test, :type)) == "probe" do %>
              <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">
                  Request Configuration
                </h4>

                <div class="space-y-4">
                  <div>
                    <.variable_input
                      id="test_target_url"
                      name="test[target_url]"
                      value={Map.get(@test, :target_url, "")}
                      label="Target URL"
                      placeholder="https://api.example.com/endpoint or {{BASE_URL}}/path"
                      variables={@available_variables}
                      class="w-full px-3 py-2"
                      required
                    />
                    <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                      Use
                      <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-400">
                        {"{{VARIABLE}}"}
                      </code>
                      syntax to reference environment variables
                    </p>
                  </div>

                  <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
                    <div>
                      <label
                        for="test_target_method"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        HTTP Method
                      </label>
                      <select
                        id="test_target_method"
                        name="test[target_method]"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="GET" selected={Map.get(@test, :target_method, "GET") == "GET"}>
                          GET
                        </option>
                        <option value="POST" selected={Map.get(@test, :target_method) == "POST"}>
                          POST
                        </option>
                        <option value="PUT" selected={Map.get(@test, :target_method) == "PUT"}>
                          PUT
                        </option>
                        <option value="PATCH" selected={Map.get(@test, :target_method) == "PATCH"}>
                          PATCH
                        </option>
                        <option value="DELETE" selected={Map.get(@test, :target_method) == "DELETE"}>
                          DELETE
                        </option>
                      </select>
                    </div>

                    <div>
                      <label
                        for="test_timeout_ms"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Timeout (ms)
                      </label>
                      <input
                        type="number"
                        id="test_timeout_ms"
                        name="test[timeout_ms]"
                        value={Map.get(@test, :timeout_ms, 30000)}
                        min="1000"
                        max="300000"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="30000"
                      />
                    </div>
                  </div>

                  <%!-- Request Headers --%>
                  <div>
                    <div class="flex items-center justify-between mb-2">
                      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                        Request Headers
                      </label>
                      <button
                        type="button"
                        phx-click="add_request_header"
                        phx-target={@myself}
                        class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                      >
                        <.icon name="hero-plus" class="w-3 h-3 inline mr-1" /> Add Header
                      </button>
                    </div>
                    <div class="space-y-2 max-h-48 overflow-y-auto">
                      <div
                        :for={{name, value} <- Map.get(@test, :request_headers, %{}) |> Enum.sort()}
                        class="flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-700 rounded border border-gray-200 dark:border-gray-600"
                      >
                        <input
                          type="text"
                          value={name}
                          phx-blur="update_request_header_name"
                          phx-value-old-name={name}
                          phx-target={@myself}
                          placeholder="Header-Name"
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <div class="flex-1 relative">
                          <input
                            type={if DataMasker.sensitive_key?(name), do: "password", else: "text"}
                            value={value}
                            phx-blur="update_request_header_value"
                            phx-value-name={name}
                            phx-target={@myself}
                            placeholder="value"
                            id={"header-value-#{name}"}
                            class={[
                              "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                              DataMasker.sensitive_key?(name) &&
                                "pr-8 border-amber-400 dark:border-amber-500"
                            ]}
                          />
                          <button
                            :if={DataMasker.sensitive_key?(name)}
                            type="button"
                            phx-hook="TogglePasswordVisibility"
                            id={"toggle-header-#{name}"}
                            data-target={"header-value-#{name}"}
                            class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                            title="Toggle visibility"
                          >
                            <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
                            <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
                          </button>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_request_header"
                          phx-value-name={name}
                          phx-target={@myself}
                          class="p-1 text-red-500 hover:text-red-700 hover:bg-red-50 dark:hover:bg-red-900/20 rounded"
                        >
                          <.icon name="hero-trash" class="w-4 h-4" />
                        </button>
                      </div>
                      <div
                        :if={Map.get(@test, :request_headers, %{}) == %{}}
                        class="text-sm text-gray-500 dark:text-gray-400 italic"
                      >
                        No headers configured
                      </div>
                    </div>
                  </div>

                  <%!-- Query Parameters --%>
                  <div>
                    <div class="flex items-center justify-between mb-2">
                      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                        Query Parameters
                      </label>
                      <button
                        type="button"
                        phx-click="add_request_query_param"
                        phx-target={@myself}
                        class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                      >
                        <.icon name="hero-plus" class="w-3 h-3 inline mr-1" /> Add Param
                      </button>
                    </div>
                    <div class="space-y-2 max-h-48 overflow-y-auto">
                      <div
                        :for={{name, value} <- Map.get(@test, :query_params, %{}) |> Enum.sort()}
                        class="flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-700 rounded border border-gray-200 dark:border-gray-600"
                      >
                        <input
                          type="text"
                          value={name}
                          phx-blur="update_request_query_param_name"
                          phx-value-old-name={name}
                          phx-target={@myself}
                          placeholder="param_name"
                          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <div class="flex-1 relative">
                          <input
                            type={if DataMasker.sensitive_key?(name), do: "password", else: "text"}
                            value={value}
                            phx-blur="update_request_query_param_value"
                            phx-value-name={name}
                            phx-target={@myself}
                            placeholder="value"
                            id={"query-param-value-#{name}"}
                            class={[
                              "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                              DataMasker.sensitive_key?(name) &&
                                "pr-8 border-amber-400 dark:border-amber-500"
                            ]}
                          />
                          <button
                            :if={DataMasker.sensitive_key?(name)}
                            type="button"
                            phx-hook="TogglePasswordVisibility"
                            id={"toggle-query-param-#{name}"}
                            data-target={"query-param-value-#{name}"}
                            class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                            title="Toggle visibility"
                          >
                            <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
                            <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
                          </button>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_request_query_param"
                          phx-value-name={name}
                          phx-target={@myself}
                          class="p-1 text-red-500 hover:text-red-700 hover:bg-red-50 dark:hover:bg-red-900/20 rounded"
                        >
                          <.icon name="hero-trash" class="w-4 h-4" />
                        </button>
                      </div>
                      <div
                        :if={Map.get(@test, :query_params, %{}) == %{}}
                        class="text-sm text-gray-500 dark:text-gray-400 italic"
                      >
                        No query parameters configured
                      </div>
                    </div>
                  </div>

                  <%!-- Request Body --%>
                  <div>
                    <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                      Request Body
                    </label>
                    <textarea
                      id="test_request_body"
                      name="test[request_text_body]"
                      rows="4"
                      class={[
                        "w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm",
                        has_variable?(Map.get(@test, :request_text_body)) &&
                          "border-purple-400 dark:border-purple-500 bg-purple-50 dark:bg-purple-900/20"
                      ]}
                      placeholder="Request body content (optional). Use {{VARIABLE}} for substitution."
                    ><%= Map.get(@test, :request_text_body, "") %></textarea>
                    <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                      Variables like
                      <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-400">
                        {"{{API_KEY}}"}
                      </code>
                      will be replaced at execution time
                    </p>
                  </div>
                </div>
              </div>
            <% end %>

            <%!-- Priority and Method - not shown for probe tests (probes don't match incoming requests) --%>
            <div
              :if={to_string(Map.get(@test, :type)) != "probe"}
              class="grid grid-cols-1 sm:grid-cols-2 gap-4"
            >
              <div>
                <label
                  for="test_priority"
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                >
                  Priority
                </label>
                <input
                  type="number"
                  id="test_priority"
                  name="test[priority]"
                  value={Map.get(@test, :priority, 100)}
                  min="1"
                  max="1000"
                  required
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  placeholder="100"
                />
              </div>

              <div>
                <label
                  for="test_method"
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                >
                  HTTP Method
                </label>
                <select
                  id="test_method"
                  name="test[method]"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option
                    value=""
                    selected={Map.get(@test, :method) == "" || is_nil(Map.get(@test, :method))}
                  >
                    Any Method
                  </option>
                  <option value="GET" selected={Map.get(@test, :method) == "GET"}>GET</option>
                  <option value="POST" selected={Map.get(@test, :method) == "POST"}>POST</option>
                  <option value="PUT" selected={Map.get(@test, :method) == "PUT"}>PUT</option>
                  <option value="PATCH" selected={Map.get(@test, :method) == "PATCH"}>PATCH</option>
                  <option value="DELETE" selected={Map.get(@test, :method) == "DELETE"}>
                    DELETE
                  </option>
                  <option value="HEAD" selected={Map.get(@test, :method) == "HEAD"}>HEAD</option>
                  <option value="OPTIONS" selected={Map.get(@test, :method) == "OPTIONS"}>
                    OPTIONS
                  </option>
                </select>
              </div>
            </div>

            <div>
              <label class="inline-flex items-center">
                <input
                  type="checkbox"
                  name="test[enabled]"
                  value="true"
                  checked={Map.get(@test, :enabled, true)}
                  class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                />
                <span class="ml-2 text-sm font-medium text-gray-700 dark:text-gray-300">Enabled</span>
              </label>
            </div>

            <%!-- Conditions Section (not shown for request tests) --%>
            <div
              :if={to_string(Map.get(@test, :type)) != "probe"}
              class="border-t border-gray-200 dark:border-gray-700 pt-4"
            >
              <div class="flex items-center justify-between mb-3">
                <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">Conditions</h4>
                <select
                  phx-change="add_condition"
                  phx-target={@myself}
                  name="condition_type"
                  value={@add_condition_select}
                  class="px-2 py-1 text-xs border border-gray-300 rounded focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <option value="">Add condition...</option>
                  <option value="url">URL Pattern</option>
                  <option value="host">Host Pattern</option>
                  <option value="path">Path Pattern</option>
                  <option value="method">Method</option>
                  <option value="protocol">Protocol</option>
                  <option value="header">Header</option>
                  <option value="query">Query Parameter</option>
                  <option value="port">Port</option>
                  <option value="request_body">Request Body</option>
                  <option value="request_body_json">Request Body JSON</option>
                  <option value="request_body_xml">Request Body XML</option>
                </select>
              </div>

              <div class="space-y-3">
                <div
                  :for={
                    {key, condition} <-
                      Map.get(@test, :conditions, %{})
                      |> Enum.sort_by(fn {k, _v} ->
                        # Sort by extracting number from key: "0" -> 0, "item_2" -> 2, etc.
                        case k do
                          "0" -> 0
                          "item_" <> num -> String.to_integer(num)
                          num when is_binary(num) -> String.to_integer(num)
                          _ -> 999
                        end
                      end)
                  }
                  class={[
                    "p-3 rounded-lg border-2 transition-all duration-200",
                    if(Map.get(condition, "enabled", true),
                      do:
                        "bg-white dark:bg-gray-700 border-gray-300 dark:border-gray-600 shadow-sm hover:shadow-md",
                      else:
                        "bg-gray-50 dark:bg-gray-800 border-gray-200 dark:border-gray-700 opacity-50 grayscale"
                    )
                  ]}
                >
                  <div class="flex items-center justify-between mb-2">
                    <div class="flex items-center gap-2">
                      <label class="flex items-center cursor-pointer">
                        <input
                          type="checkbox"
                          checked={Map.get(condition, "enabled", true)}
                          phx-click="toggle_condition"
                          phx-value-key={key}
                          phx-target={@myself}
                          class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                        />
                      </label>
                      <span class={[
                        "text-xs font-medium",
                        if(Map.get(condition, "enabled", true),
                          do: "text-gray-700 dark:text-gray-300",
                          else: "text-gray-400 dark:text-gray-500 line-through"
                        )
                      ]}>
                        <%= case condition["type"] do %>
                          <% "url" -> %>
                            URL Pattern
                          <% "host" -> %>
                            Host Pattern
                          <% "path" -> %>
                            Path Pattern
                          <% "method" -> %>
                            Method
                          <% "protocol" -> %>
                            Protocol
                          <% "header" -> %>
                            Header
                          <% "query" -> %>
                            Query Parameter
                          <% "port" -> %>
                            Port
                          <% "request_body" -> %>
                            Request Body
                          <% "request_body_json" -> %>
                            Request Body JSON
                          <% "request_body_xml" -> %>
                            Request Body XML
                          <% _ -> %>
                            {condition["type"] || "Condition"}
                        <% end %>
                      </span>
                      <%!-- Match indicator --%>
                      <%= if Map.get(@test, :created_from_request_id) do %>
                        <%= case Map.get(@condition_match_status, key) do %>
                          <% {:match, _details} -> %>
                            <span
                              class="inline-flex items-center text-green-600 dark:text-green-400"
                              title="Condition matches source request"
                            >
                              <.icon name="hero-check-circle" class="h-3.5 w-3.5" />
                            </span>
                          <% {:no_match, details} -> %>
                            <div class="flex flex-col gap-1">
                              <span
                                class="inline-flex items-center gap-1 text-red-600 dark:text-red-400"
                                title={"Full value: #{to_string(details[:actual] || "nil")}"}
                              >
                                <.icon name="hero-x-circle" class="h-3.5 w-3.5" />
                                <span class="text-xs font-medium">Mismatch</span>
                              </span>
                              <div class="text-xs text-gray-600 dark:text-gray-400 bg-red-50 dark:bg-red-900/20 px-2 py-1 rounded border border-red-200 dark:border-red-800">
                                <span class="font-semibold">Linked exchange has:</span>
                                <span class="font-mono">
                                  {String.slice(to_string(details[:actual] || "nil"), 0, 150)}{if String.length(
                                                                                                    to_string(
                                                                                                      details[
                                                                                                        :actual
                                                                                                      ] ||
                                                                                                        ""
                                                                                                    )
                                                                                                  ) >
                                                                                                    150,
                                                                                                  do:
                                                                                                    "..."}
                                </span>
                              </div>
                            </div>
                          <% true -> %>
                            <%!-- Legacy format support --%>
                            <span
                              class="inline-flex items-center text-green-600 dark:text-green-400"
                              title="Condition matches source request"
                            >
                              <.icon name="hero-check-circle" class="h-3.5 w-3.5" />
                            </span>
                          <% false -> %>
                            <%!-- Legacy format support --%>
                            <span
                              class="inline-flex items-center text-red-600 dark:text-red-400"
                              title="Condition does not match source request"
                            >
                              <.icon name="hero-x-circle" class="h-3.5 w-3.5" />
                            </span>
                          <% _ -> %>
                            <span
                              class="inline-flex items-center text-gray-400 dark:text-gray-500"
                              title="Evaluating..."
                            >
                              <.icon name="hero-question-mark-circle" class="h-3.5 w-3.5" />
                            </span>
                        <% end %>
                      <% end %>
                    </div>
                    <button
                      type="button"
                      phx-click="remove_condition"
                      phx-value-key={key}
                      phx-target={@myself}
                      class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                    >
                      <.icon name="hero-trash" class="h-3 w-3" />
                    </button>
                  </div>

                  <%= case condition["type"] do %>
                    <% "method" -> %>
                      <div class="flex flex-wrap gap-2">
                        <div
                          :for={
                            method <- ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
                          }
                          class="flex items-center"
                        >
                          <label class="flex items-center cursor-pointer">
                            <input
                              type="radio"
                              name={"method_condition_#{key}"}
                              value={method}
                              checked={Map.get(condition, "value") == method}
                              phx-click="update_condition"
                              phx-value-key={key}
                              phx-value-field="value"
                              phx-value-value={method}
                              phx-target={@myself}
                              class="mr-1"
                            />
                            <span class="text-sm text-gray-700 dark:text-gray-300">{method}</span>
                          </label>
                        </div>
                      </div>
                    <% "protocol" -> %>
                      <div class="flex items-center space-x-2">
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_condition_#{key}"}
                            value="http"
                            checked={Map.get(condition, "value") == "http"}
                            phx-click="update_condition"
                            phx-value-key={key}
                            phx-value-field="value"
                            phx-value-value="http"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTP
                        </label>
                        <label class="flex items-center">
                          <input
                            type="radio"
                            name={"protocol_condition_#{key}"}
                            value="https"
                            checked={Map.get(condition, "value") == "https"}
                            phx-click="update_condition"
                            phx-value-key={key}
                            phx-value-field="value"
                            phx-value-value="https"
                            phx-target={@myself}
                            class="mr-1"
                          /> HTTPS
                        </label>
                      </div>
                    <% "url" -> %>
                      <div class="space-y-2">
                        <select
                          id={"condition-#{key}-operator"}
                          name={"condition-#{key}-operator"}
                          phx-change="update_url_operator"
                          phx-value-key={key}
                          phx-target={@myself}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        >
                          <option
                            value="equals"
                            selected={Map.get(condition, "operator", "equals") == "equals"}
                          >
                            Equals (exact match)
                          </option>
                          <option
                            value="equals_without_query"
                            selected={Map.get(condition, "operator") == "equals_without_query"}
                          >
                            Equals without query params
                          </option>
                          <option
                            value="starts_with"
                            selected={Map.get(condition, "operator") == "starts_with"}
                          >
                            Starts with
                          </option>
                          <option
                            value="contains"
                            selected={Map.get(condition, "operator") == "contains"}
                          >
                            Contains
                          </option>
                          <option
                            value="wildcard"
                            selected={Map.get(condition, "operator") == "wildcard"}
                          >
                            Wildcard (use *)
                          </option>
                          <option value="regex" selected={Map.get(condition, "operator") == "regex"}>
                            Regex
                          </option>
                        </select>
                        <input
                          type="text"
                          value={Map.get(condition, "pattern", "")}
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="pattern"
                          phx-target={@myself}
                          placeholder="e.g., https://api.example.com/v1/users"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                      </div>
                    <% "host" -> %>
                      <input
                        type="text"
                        value={Map.get(condition, "pattern", "")}
                        phx-keyup="update_condition"
                        phx-debounce="300"
                        phx-value-key={key}
                        phx-value-field="pattern"
                        phx-target={@myself}
                        placeholder="e.g., *.example.com or api.example.com"
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "path" -> %>
                      <input
                        type="text"
                        value={Map.get(condition, "pattern", "")}
                        phx-keyup="update_condition"
                        phx-debounce="300"
                        phx-value-key={key}
                        phx-value-field="pattern"
                        phx-target={@myself}
                        placeholder="e.g., /api/v1/*"
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "header" -> %>
                      <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
                        <input
                          type="text"
                          value={Map.get(condition, "field", "")}
                          phx-keyup="update_condition_field_name"
                          phx-debounce="500"
                          phx-value-key={key}
                          phx-target={@myself}
                          placeholder="Header name"
                          list={"condition-header-list-#{key}"}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <datalist id={"condition-header-list-#{key}"}>
                          <option
                            :for={header_name <- Map.get(@exchange_data, :request_header_names, [])}
                            value={header_name}
                          >
                          </option>
                        </datalist>
                        <select
                          phx-change="update_condition"
                          phx-value-key={key}
                          phx-value-field="operator"
                          phx-target={@myself}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        >
                          <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                            equals
                          </option>
                          <option
                            value="contains"
                            selected={Map.get(condition, "operator") == "contains"}
                          >
                            contains
                          </option>
                          <option
                            value="matches"
                            selected={Map.get(condition, "operator") == "matches"}
                          >
                            matches regex
                          </option>
                        </select>
                        <input
                          type="text"
                          value={Map.get(condition, "value", "")}
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="Value"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                      </div>
                    <% "query" -> %>
                      <div class="grid grid-cols-1 sm:grid-cols-3 gap-2">
                        <input
                          type="text"
                          value={Map.get(condition, "field", "")}
                          phx-keyup="update_condition_field_name"
                          phx-debounce="500"
                          phx-value-key={key}
                          phx-target={@myself}
                          placeholder="Parameter name"
                          list={"condition-query-list-#{key}"}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                        <datalist id={"condition-query-list-#{key}"}>
                          <option
                            :for={param_name <- Map.get(@exchange_data, :query_param_names, [])}
                            value={param_name}
                          >
                          </option>
                        </datalist>
                        <select
                          phx-change="update_condition"
                          phx-value-key={key}
                          phx-value-field="operator"
                          phx-target={@myself}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        >
                          <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                            equals
                          </option>
                          <option
                            value="contains"
                            selected={Map.get(condition, "operator") == "contains"}
                          >
                            contains
                          </option>
                          <option
                            value="matches"
                            selected={Map.get(condition, "operator") == "matches"}
                          >
                            matches regex
                          </option>
                        </select>
                        <input
                          type="text"
                          value={Map.get(condition, "value", "")}
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="Value"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                      </div>
                    <% "port" -> %>
                      <input
                        type="text"
                        value={Map.get(condition, "value", "")}
                        phx-keyup="update_condition"
                        phx-debounce="300"
                        phx-value-key={key}
                        phx-value-field="value"
                        phx-target={@myself}
                        placeholder="e.g., 8080"
                        class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      />
                    <% "request_body" -> %>
                      <div class="space-y-2">
                        <select
                          id={"condition-#{key}-operator"}
                          name={"condition-#{key}-operator"}
                          phx-change="update_condition"
                          phx-value-key={key}
                          phx-value-field="operator"
                          phx-target={@myself}
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        >
                          <option
                            value="contains"
                            selected={Map.get(condition, "operator", "contains") == "contains"}
                          >
                            Contains
                          </option>
                          <option value="equals" selected={Map.get(condition, "operator") == "equals"}>
                            Equals (exact match)
                          </option>
                          <option value="regex" selected={Map.get(condition, "operator") == "regex"}>
                            Regex
                          </option>
                        </select>
                        <input
                          type="text"
                          value={Map.get(condition, "value", "")}
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="Text to match in request body"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        />
                      </div>
                    <% "request_body_json" -> %>
                      <div class="space-y-2">
                        <div>
                          <input
                            type="text"
                            value={Map.get(condition, "json_path", "")}
                            phx-keyup="update_condition"
                            phx-debounce="500"
                            phx-keyup="update_condition"
                            phx-debounce="300"
                            phx-value-key={key}
                            phx-value-field="json_path"
                            phx-target={@myself}
                            placeholder="JSON path (e.g., $.user.role)"
                            class={[
                              "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 dark:bg-gray-700 dark:text-white",
                              if(Map.get(@condition_validation_errors, key),
                                do: "border-red-500 focus:ring-red-500 dark:border-red-400",
                                else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                              )
                            ]}
                          />
                          <%= if error = Map.get(@condition_validation_errors, key) do %>
                            <p class="mt-1 text-xs text-red-600 dark:text-red-400">
                              <.icon name="hero-exclamation-circle" class="h-3 w-3 inline" />
                              {error}
                            </p>
                          <% end %>
                        </div>
                        <textarea
                          rows="3"
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="expected_value"
                          phx-target={@myself}
                          placeholder="Expected value (leave empty to check existence)"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                        ><%= Map.get(condition, "expected_value", "") %></textarea>
                      </div>
                    <% "request_body_xml" -> %>
                      <div class="space-y-2">
                        <div>
                          <input
                            type="text"
                            value={Map.get(condition, "xpath", "")}
                            phx-keyup="update_condition"
                            phx-debounce="500"
                            phx-keyup="update_condition"
                            phx-debounce="300"
                            phx-value-key={key}
                            phx-value-field="xpath"
                            phx-target={@myself}
                            placeholder="XPath (e.g., //user/@role or //*[local-name()='identifier'])"
                            class={[
                              "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 dark:bg-gray-700 dark:text-white",
                              if(Map.get(@condition_validation_errors, key),
                                do: "border-red-500 focus:ring-red-500 dark:border-red-400",
                                else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                              )
                            ]}
                          />
                          <%= if error = Map.get(@condition_validation_errors, key) do %>
                            <p class="mt-1 text-xs text-red-600 dark:text-red-400">
                              <.icon name="hero-exclamation-circle" class="h-3 w-3 inline" />
                              {error}
                            </p>
                          <% end %>
                        </div>
                        <textarea
                          rows="3"
                          phx-keyup="update_condition"
                          phx-debounce="300"
                          phx-value-key={key}
                          phx-value-field="expected_value"
                          phx-target={@myself}
                          placeholder="Expected value (leave empty to check existence)"
                          class="w-full px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono"
                        ><%= Map.get(condition, "expected_value", "") %></textarea>
                      </div>
                    <% _ -> %>
                      <div class="text-sm text-gray-500">Unknown condition type</div>
                  <% end %>
                </div>
              </div>
            </div>
          </div>
          <%!-- End LEFT COLUMN --%>

          <%!-- MIDDLE COLUMN: Mock Response or Response Assertions --%>
          <div class="w-full xl:flex-1 xl:min-w-[300px] space-y-4 self-start">
            <%!-- Section header for mobile (hidden on xl) --%>
            <h3 class="xl:hidden text-lg font-bold text-gray-900 dark:text-white">
              {cond do
                to_string(Map.get(@test, :type)) == "mock" -> "Mock Response"
                true -> "Response Assertions"
              end}
            </h3>
            <%!-- Mock-specific fields --%>
            <div
              :if={to_string(Map.get(@test, :type)) == "mock"}
              class="space-y-4"
            >
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div>
                  <label
                    for="test_status_code"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Status Code
                  </label>
                  <input
                    type="number"
                    id="test_status_code"
                    name="test[status_code]"
                    value={Map.get(@test, :status_code, 200)}
                    min="100"
                    max="599"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <div>
                  <label
                    for="test_response_delay"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Response Delay (ms)
                  </label>
                  <input
                    type="number"
                    id="test_response_delay"
                    name="test[response_delay_ms]"
                    value={Map.get(@test, :response_delay_ms, 0)}
                    min="0"
                    max="60000"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>
              </div>

              <div>
                <div class="flex items-center justify-between mb-2">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                    Response Headers
                  </label>
                  <button
                    type="button"
                    phx-click={
                      JS.push("add_response_header", target: @myself)
                      |> JS.dispatch("scroll-to-top", to: "#response-headers-list")
                    }
                    class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                  >
                    <.icon name="hero-plus" class="w-3 h-3 inline mr-1" /> Add Header
                  </button>
                </div>

                <div
                  id="response-headers-list"
                  phx-hook="ScrollToTop"
                  class="space-y-2 max-h-96 overflow-y-auto"
                >
                  <div
                    :for={{key, header} <- Map.get(@test, :response_headers, %{}) |> Enum.sort()}
                    class={[
                      "p-2 rounded border transition-all duration-200",
                      if(Map.get(header, "enabled", true),
                        do: "bg-white dark:bg-gray-700 border-gray-300 dark:border-gray-600",
                        else:
                          "bg-gray-50 dark:bg-gray-800 border-gray-200 dark:border-gray-700 opacity-60"
                      ),
                      if(Map.get(header, "auto_managed", false),
                        do: "border-l-4 border-l-yellow-400 dark:border-l-yellow-600"
                      )
                    ]}
                  >
                    <div class="flex items-center gap-2">
                      <%= if Map.get(header, "auto_managed", false) do %>
                        <%!-- Auto-managed headers: show disabled checkbox with lock icon --%>
                        <div
                          class="flex items-center gap-1"
                          title="Auto-managed header - cannot be enabled"
                        >
                          <input
                            type="checkbox"
                            checked={false}
                            disabled
                            class="rounded border-gray-300 text-gray-400 cursor-not-allowed"
                          />
                          <.icon
                            name="hero-lock-closed"
                            class="w-3 h-3 text-yellow-600 dark:text-yellow-500"
                          />
                        </div>
                      <% else %>
                        <%!-- Regular headers: clickable checkbox --%>
                        <input
                          type="checkbox"
                          checked={Map.get(header, "enabled", true)}
                          phx-click="toggle_response_header"
                          phx-value-key={key}
                          phx-target={@myself}
                          class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 cursor-pointer"
                        />
                      <% end %>

                      <input
                        type="text"
                        value={Map.get(header, "name", "")}
                        phx-blur="update_response_header"
                        phx-value-key={key}
                        phx-value-field="name"
                        phx-target={@myself}
                        placeholder="Header-Name"
                        class={[
                          "flex-1 px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 dark:bg-gray-700 dark:text-white",
                          if(
                            Map.get(header, "name", "") != "" &&
                              !valid_header_name?(Map.get(header, "name", "")),
                            do: "border-red-500 focus:ring-red-500 focus:border-red-500",
                            else: "border-gray-300 focus:ring-blue-500 dark:border-gray-600"
                          )
                        ]}
                        title={
                          if Map.get(header, "name", "") != "" &&
                               !valid_header_name?(Map.get(header, "name", "")),
                             do: "Invalid or illegal header name",
                             else: ""
                        }
                      />

                      <span class="text-gray-400">:</span>

                      <div class="flex-[2] relative">
                        <input
                          type={
                            if DataMasker.sensitive_key?(Map.get(header, "name", "")),
                              do: "password",
                              else: "text"
                          }
                          value={Map.get(header, "value", "")}
                          phx-blur="update_response_header"
                          phx-value-key={key}
                          phx-value-field="value"
                          phx-target={@myself}
                          placeholder="header value"
                          id={"response-header-value-#{key}"}
                          class={[
                            "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                            DataMasker.sensitive_key?(Map.get(header, "name", "")) &&
                              "pr-8 border-amber-400 dark:border-amber-500"
                          ]}
                        />
                        <button
                          :if={DataMasker.sensitive_key?(Map.get(header, "name", ""))}
                          type="button"
                          phx-hook="TogglePasswordVisibility"
                          id={"toggle-response-header-#{key}"}
                          data-target={"response-header-value-#{key}"}
                          class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                          title="Toggle visibility"
                        >
                          <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
                          <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
                        </button>
                      </div>

                      <button
                        type="button"
                        phx-click="remove_response_header"
                        phx-value-key={key}
                        phx-target={@myself}
                        class="text-red-600 hover:text-red-700 dark:text-red-400 dark:hover:text-red-300"
                        title="Remove header"
                      >
                        <.icon name="hero-trash" class="h-4 w-4" />
                      </button>
                    </div>
                  </div>

                  <%= if Map.get(@test, :response_headers, %{}) == %{} do %>
                    <div class="text-sm text-gray-500 dark:text-gray-400 text-center py-4">
                      No headers defined. Click "Add Header" to add one.
                    </div>
                  <% end %>
                </div>
              </div>

              <div>
                <div class="flex items-center justify-between mb-1">
                  <label
                    for="test_response_body"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                  >
                    Response Body
                  </label>
                  <button
                    type="button"
                    phx-click={JS.dispatch("prettify-json", to: "#test_response_body")}
                    class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
                    title="Format JSON, XML, or HTML"
                  >
                    <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
                  </button>
                </div>
                <textarea
                  id="test_response_body"
                  name="test[response_text_body]"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs h-96 overflow-y-auto resize-y"
                  placeholder="Response body content. Use {{VARIABLE}} for dynamic values."
                  phx-hook="PrettifyJson"
                ><%= Map.get(@test, :response_text_body, "") %></textarea>
                <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  Use
                  <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-400">
                    {"{{VARIABLE}}"}
                  </code>
                  syntax for dynamic values from your environment.
                </p>
              </div>
            </div>

            <%!-- Assert, Spy and Probe test fields: Response Assertions --%>
            <div
              :if={to_string(Map.get(@test, :type)) in ["assert", "spy", "probe"]}
              class="space-y-4"
            >
              <%!-- Assertion Builder Component --%>
              <ReactiveProxyWeb.Components.AssertionBuilder.assertion_builder
                assertions={ensure_assertions_structure(@test)}
                target={@myself}
                exchange_data={@exchange_data}
              />
            </div>
          </div>
          <%!-- End MIDDLE COLUMN --%>

          <%!-- THIRD COLUMN: Request Assertions (Mocks only) --%>
          <div
            :if={to_string(Map.get(@test, :type)) == "mock"}
            class="w-full xl:flex-1 xl:min-w-[300px] space-y-4 self-start"
          >
            <%!-- Section header for mobile (hidden on xl) --%>
            <h3 class="xl:hidden text-lg font-bold text-gray-900 dark:text-white">
              Request Assertions
            </h3>
            <%!-- Description text aligned with Status Code / Response Delay grid --%>
            <div>
              <p class="text-xs text-gray-500 dark:text-gray-400">
                Define validation criteria for this test with AND/OR logic and nested groups
              </p>
            </div>

            <%!-- Request Assertion Builder Component --%>
            <div>
              <ReactiveProxyWeb.Components.AssertionBuilder.assertion_builder
                assertions={ensure_request_assertions_structure(@test)}
                target={@myself}
                path="probe"
                exchange_data={@exchange_data}
                assertion_types={[
                  {"Request Header", "request_header"},
                  {"Request Body", "request_body"},
                  {"Request Method", "request_method"},
                  {"Request Query Param", "request_query"}
                ]}
              />
            </div>

            <p class="text-xs text-gray-500 dark:text-gray-400">
              Validate incoming requests and record failures. Mock response is always returned.
            </p>
          </div>
          <%!-- End THIRD COLUMN --%>
        </div>
        <%!-- End three column grid --%>

        <%!-- Ignore Rules Section (only for existing tests with type mock) --%>
        <%= if Map.get(@test, :id) && to_string(Map.get(@test, :type)) == "mock" do %>
          <div class="mt-6 border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden">
            <button
              type="button"
              phx-click="toggle_ignore_rules"
              phx-target={@myself}
              class="w-full px-4 py-3 bg-gray-50 dark:bg-gray-800 flex items-center justify-between text-left hover:bg-gray-100 dark:hover:bg-gray-700 transition-colors"
            >
              <div class="flex items-center gap-2">
                <.icon name="hero-eye-slash" class="w-5 h-5 text-gray-500 dark:text-gray-400" />
                <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Diff Ignore Rules
                </span>
                <% ignore_rules = Map.get(@test, :ignored_diff_patterns, %{}) || %{} %>
                <% rule_count = count_ignore_rules(ignore_rules) %>
                <%= if rule_count > 0 do %>
                  <span class="px-2 py-0.5 text-xs font-medium bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200 rounded-full">
                    {rule_count}
                  </span>
                <% end %>
              </div>
              <.icon
                name={if @show_ignore_rules, do: "hero-chevron-up", else: "hero-chevron-down"}
                class="w-5 h-5 text-gray-400"
              />
            </button>

            <%= if @show_ignore_rules do %>
              <div class="p-4 space-y-4 bg-white dark:bg-gray-900">
                <p class="text-xs text-gray-500 dark:text-gray-400">
                  Configure which differences to ignore when checking for stale mocks. Ignored changes won't trigger update candidates.
                </p>

                <% ignore_rules = Map.get(@test, :ignored_diff_patterns, %{}) || %{} %>

                <%!-- Body Ignore Rules --%>
                <div class="space-y-2">
                  <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                    Body Ignore Rules
                  </h4>
                  <% body_rules = Map.get(ignore_rules, "body", %{}) %>
                  <% has_any_body_rule =
                    body_rules["ignore_all"] == true or
                      body_rules["ignore_value_changes"] == true or
                      body_rules["ignore_structural_changes"] == true or
                      body_rules["ignore_array_length_changes"] == true or
                      Map.get(body_rules, "ignored_field_patterns", []) != [] %>

                  <%= if body_rules["ignore_all"] == true do %>
                    <div class="flex items-center justify-between p-2 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-200 dark:border-yellow-800 rounded">
                      <div>
                        <.icon name="hero-eye-slash" class="w-4 h-4 inline mr-1 text-yellow-600" />
                        <span class="text-sm text-yellow-800 dark:text-yellow-200">
                          All body changes ignored
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="body"
                        phx-value-identifier="ignore_all"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%= if body_rules["ignore_value_changes"] == true do %>
                    <div class="flex items-center justify-between p-2 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded">
                      <div>
                        <.icon name="hero-pencil" class="w-4 h-4 inline mr-1 text-blue-600" />
                        <span class="text-sm text-blue-800 dark:text-blue-200">
                          Value changes ignored
                        </span>
                        <span class="ml-1 text-xs text-blue-600 dark:text-blue-400">
                          (when field values change)
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="body"
                        phx-value-identifier="ignore_value_changes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%= if body_rules["ignore_structural_changes"] == true do %>
                    <div class="flex items-center justify-between p-2 bg-purple-50 dark:bg-purple-900/20 border border-purple-200 dark:border-purple-800 rounded">
                      <div>
                        <.icon name="hero-squares-plus" class="w-4 h-4 inline mr-1 text-purple-600" />
                        <span class="text-sm text-purple-800 dark:text-purple-200">
                          Structural changes ignored
                        </span>
                        <span class="ml-1 text-xs text-purple-600 dark:text-purple-400">
                          (when fields are added/removed)
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="body"
                        phx-value-identifier="ignore_structural_changes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%= if body_rules["ignore_array_length_changes"] == true do %>
                    <div class="flex items-center justify-between p-2 bg-green-50 dark:bg-green-900/20 border border-green-200 dark:border-green-800 rounded">
                      <div>
                        <.icon name="hero-queue-list" class="w-4 h-4 inline mr-1 text-green-600" />
                        <span class="text-sm text-green-800 dark:text-green-200">
                          Array length changes ignored
                        </span>
                        <span class="ml-1 text-xs text-green-600 dark:text-green-400">
                          (when arrays have different item counts)
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="body"
                        phx-value-identifier="ignore_array_length_changes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <% field_patterns = Map.get(body_rules, "ignored_field_patterns", []) %>
                  <%= if field_patterns != [] do %>
                    <%= for pattern <- field_patterns do %>
                      <div class="flex items-center justify-between p-2 bg-gray-50 dark:bg-gray-800 rounded">
                        <div>
                          <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
                            {pattern["path"]}
                          </code>
                          <%= if pattern["reason"] do %>
                            <span class="ml-2 text-xs text-gray-500">({pattern["reason"]})</span>
                          <% end %>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_ignore_rule"
                          phx-target={@myself}
                          phx-value-rule-type="body"
                          phx-value-identifier={pattern["path"]}
                          class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                        >
                          Remove
                        </button>
                      </div>
                    <% end %>
                  <% end %>

                  <%= unless has_any_body_rule do %>
                    <p class="text-xs text-gray-400 dark:text-gray-500 italic">
                      No body ignore rules configured
                    </p>
                  <% end %>
                </div>

                <%!-- Header Ignore Rules --%>
                <div class="space-y-2">
                  <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                    Header Ignore Rules
                  </h4>
                  <% header_rules = Map.get(ignore_rules, "headers", %{}) %>
                  <% header_ignore_all = header_rules["ignore_all"] == true %>
                  <% header_ignore_value_changes = header_rules["ignore_value_changes"] == true %>
                  <% ignored_headers = Map.get(header_rules, "ignored", []) %>
                  <% ignored_patterns = Map.get(header_rules, "ignored_patterns", []) %>

                  <%!-- Global header ignore rules --%>
                  <%= if header_ignore_all do %>
                    <div class="flex items-center justify-between p-2 bg-orange-50 dark:bg-orange-900/20 rounded border border-orange-200 dark:border-orange-800">
                      <div class="flex items-center gap-2">
                        <.icon
                          name="hero-eye-slash"
                          class="w-4 h-4 text-orange-600 dark:text-orange-400"
                        />
                        <span class="text-xs font-medium text-orange-700 dark:text-orange-300">
                          Ignore all header changes
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="headers"
                        phx-value-identifier="ignore_all"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%= if header_ignore_value_changes do %>
                    <div class="flex items-center justify-between p-2 bg-cyan-50 dark:bg-cyan-900/20 rounded border border-cyan-200 dark:border-cyan-800">
                      <div class="flex items-center gap-2">
                        <.icon name="hero-pencil" class="w-4 h-4 text-cyan-600 dark:text-cyan-400" />
                        <span class="text-xs font-medium text-cyan-700 dark:text-cyan-300">
                          Ignore header value changes
                        </span>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="headers"
                        phx-value-identifier="ignore_value_changes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%!-- Individual header ignore rules --%>
                  <%= if ignored_headers != [] do %>
                    <%= for header <- ignored_headers do %>
                      <div class="flex items-center justify-between p-2 bg-gray-50 dark:bg-gray-800 rounded">
                        <div>
                          <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
                            {header["name"]}
                          </code>
                          <%= if header["reason"] do %>
                            <span class="ml-2 text-xs text-gray-500">({header["reason"]})</span>
                          <% end %>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_ignore_rule"
                          phx-target={@myself}
                          phx-value-rule-type="headers"
                          phx-value-identifier={header["name"]}
                          class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                        >
                          Remove
                        </button>
                      </div>
                    <% end %>
                  <% end %>

                  <%= if ignored_patterns != [] do %>
                    <%= for pattern <- ignored_patterns do %>
                      <div class="flex items-center justify-between p-2 bg-gray-50 dark:bg-gray-800 rounded">
                        <div>
                          <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
                            {pattern["pattern"]}
                          </code>
                          <span class="ml-1 text-xs text-purple-600 dark:text-purple-400">
                            (wildcard)
                          </span>
                          <%= if pattern["reason"] do %>
                            <span class="ml-2 text-xs text-gray-500">({pattern["reason"]})</span>
                          <% end %>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_ignore_rule"
                          phx-target={@myself}
                          phx-value-rule-type="headers"
                          phx-value-identifier={pattern["pattern"]}
                          class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                        >
                          Remove
                        </button>
                      </div>
                    <% end %>
                  <% end %>

                  <%= if not header_ignore_all and not header_ignore_value_changes and ignored_headers == [] and ignored_patterns == [] do %>
                    <p class="text-xs text-gray-400 dark:text-gray-500 italic">
                      No header ignore rules configured
                    </p>
                  <% end %>
                </div>

                <%!-- Status Code Ignore Rules --%>
                <div class="space-y-2">
                  <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                    Status Code Ignore Rules
                  </h4>
                  <% status_rules = Map.get(ignore_rules, "status_code", %{})
                  allowed_status_codes = Map.get(status_rules, "allowed_status_codes", [])
                  transitions = Map.get(status_rules, "ignored_transitions", [])
                  has_ignore_changes = status_rules["ignore_changes"] == true

                  has_any_status_rules =
                    has_ignore_changes || allowed_status_codes != [] || transitions != [] %>

                  <%= if has_ignore_changes do %>
                    <div class="flex items-center justify-between p-2 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-200 dark:border-yellow-800 rounded">
                      <span class="text-sm text-yellow-800 dark:text-yellow-200">
                        All status code changes ignored
                      </span>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="status_code"
                        phx-value-identifier="ignore_changes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                      >
                        Remove
                      </button>
                    </div>
                  <% end %>

                  <%!-- Allowed Status Codes --%>
                  <%= if allowed_status_codes != [] do %>
                    <div class="flex items-center justify-between p-2 bg-green-50 dark:bg-green-900/20 border border-green-200 dark:border-green-800 rounded">
                      <div class="flex items-center gap-2 flex-wrap">
                        <span class="text-sm text-green-800 dark:text-green-200">Allowed codes:</span>
                        <%= for code <- allowed_status_codes do %>
                          <span class="inline-flex items-center gap-1 px-2 py-0.5 rounded text-xs font-mono font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200">
                            {code}
                            <button
                              type="button"
                              phx-click="remove_ignore_rule"
                              phx-target={@myself}
                              phx-value-rule-type="status_code"
                              phx-value-identifier={"allowed:#{code}"}
                              class="text-green-600 hover:text-red-600 dark:text-green-400 dark:hover:text-red-400"
                              title={"Remove #{code} from allowed list"}
                            >
                              <.icon name="hero-x-mark" class="w-3 h-3" />
                            </button>
                          </span>
                        <% end %>
                      </div>
                      <button
                        type="button"
                        phx-click="remove_ignore_rule"
                        phx-target={@myself}
                        phx-value-rule-type="status_code"
                        phx-value-identifier="allowed_status_codes"
                        class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                        title="Remove all allowed codes"
                      >
                        Clear All
                      </button>
                    </div>
                  <% end %>

                  <%!-- Ignored Transitions --%>
                  <%= if transitions != [] do %>
                    <%= for transition <- transitions do %>
                      <div class="flex items-center justify-between p-2 bg-gray-50 dark:bg-gray-800 rounded">
                        <div>
                          <span class="text-xs font-mono text-gray-700 dark:text-gray-300">
                            {transition["from"]} → {transition["to"]}
                          </span>
                          <%= if transition["reason"] do %>
                            <span class="ml-2 text-xs text-gray-500">({transition["reason"]})</span>
                          <% end %>
                        </div>
                        <button
                          type="button"
                          phx-click="remove_ignore_rule"
                          phx-target={@myself}
                          phx-value-rule-type="status_code"
                          phx-value-identifier={"#{transition["from"]}->#{transition["to"]}"}
                          class="text-xs text-red-600 hover:text-red-800 dark:text-red-400 dark:hover:text-red-200"
                        >
                          Remove
                        </button>
                      </div>
                    <% end %>
                  <% end %>

                  <%= if not has_any_status_rules do %>
                    <p class="text-xs text-gray-400 dark:text-gray-500 italic">
                      No status code ignore rules configured
                    </p>
                  <% end %>
                </div>

                <%!-- Info about adding rules --%>
                <p class="text-xs text-gray-500 dark:text-gray-400 mt-4 pt-4 border-t border-gray-200 dark:border-gray-700">
                  <.icon name="hero-information-circle" class="w-4 h-4 inline mr-1" />
                  To add ignore rules, use the "Ignore Forever" buttons in the diff view when reviewing update candidates.
                </p>
              </div>
            <% end %>
          </div>
        <% end %>

        <%!-- Form Actions --%>
        <div class="mt-6 flex items-center justify-end gap-3">
          <button
            type="button"
            phx-click="close_editor"
            class="inline-flex items-center justify-center px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md shadow-sm hover:bg-gray-50 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-gray-300 dark:border-gray-600 dark:hover:bg-gray-600"
          >
            Cancel
          </button>

          <button
            type="submit"
            class="inline-flex items-center justify-center px-4 py-2 text-sm font-medium text-white bg-blue-600 border border-transparent rounded-md shadow-sm hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500"
          >
            <.icon name="hero-check" class="w-4 h-4 sm:mr-1" />
            <span class="hidden sm:inline">
              {if Map.get(@test, :id), do: "Update Test", else: "Create Test"}
            </span>
          </button>
        </div>
      </form>
    </div>
    """
  end
end
