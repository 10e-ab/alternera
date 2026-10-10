defmodule ReactiveProxyWeb.TestsLive.Editor do
  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Components.VariableInput
  require Logger

  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Compression
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.ErrorMessage
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.RewrittenBodies
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Testing
  alias ReactiveProxy.Testing.ConditionEvaluator
  alias ReactiveProxy.Testing.Environment
  alias ReactiveProxy.Testing.TestFromExchange
  alias ReactiveProxy.Testing.TestMasking
  alias ReactiveProxy.Testing.TestMatcher
  alias ReactiveProxy.Testing.Variable
  alias ReactiveProxy.Testing.VariableSubstitutor
  alias ReactiveProxyWeb.Components.ConditionEditor
  alias ReactiveProxyWeb.Components.HostPatternField
  alias ReactiveProxyWeb.Components.MaskedValue
  alias ReactiveProxyWeb.Components.ProxyUserCondition
  alias ReactiveProxyWeb.Live.Shared.TestDisplayMasking
  alias ReactiveProxyWeb.TestWriteAccess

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

  # The body is recorded traffic, so it goes through `SafeXml` like a body
  # being matched: no DOCTYPE, bounded atom creation.
  defp extract_xpath_value(body, xpath) when is_binary(body) do
    case ReactiveProxy.SafeXml.scan(body) do
      {:ok, xml_doc} -> query_xpath_value(xml_doc, xpath)
      {:error, reason} -> {:error, "XML parse error: #{inspect(reason)}"}
    end
  end

  defp extract_xpath_value(_, _), do: {:error, "No request body"}

  defp query_xpath_value(xml_doc, xpath) do
    xpath_charlist =
      xpath
      |> ReactiveProxy.XPathUtils.normalize_namespace_wildcards()
      |> String.to_charlist()

    case :xmerl_xpath.string(xpath_charlist, xml_doc) do
      [] ->
        {:ok, nil}

      [first_match | _] ->
        extracted_value =
          case first_match do
            {:xmlElement, _, _, _, _, _, _, _, _, _, _, _} ->
              serialize_xml_element(first_match)

            {:xmlAttribute, _, _, _, _, _, _, _, value, _} when is_list(value) ->
              List.to_string(value)

            {:xmlText, _, _, _, value, _} when is_list(value) ->
              List.to_string(value)

            _ ->
              nil
          end

        {:ok, extracted_value}
    end
  rescue
    error -> {:error, "XPath extraction failed: #{inspect(error)}"}
  catch
    :exit, reason -> {:error, "XML parse error: #{inspect(reason)}"}
    :throw, reason -> {:error, "XPath error: #{inspect(reason)}"}
  end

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
  defp evaluate_condition_against_request(condition, exchange_data, socket) do
    # The matcher substitutes {{VARIABLES}} for the test's environment at run
    # time; the preview has to do the same or a condition holding a
    # reference always reads as a mismatch here.
    condition =
      ConditionEvaluator.substitute_condition_variables(
        condition,
        preview_variables(socket)
      )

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
      # The evaluator reads the query from :query_string (and rebuilds the
      # URL from it), not from :query_params.
      query_string: exchange_data |> Map.get(:query_params, %{}) |> URI.encode_query(),
      body: Map.get(exchange_data, :request_body, ""),
      client_ip: Map.get(exchange_data, :client_ip, ""),
      auth_info: %{proxy_user_id: Map.get(exchange_data, :proxy_user_id)}
    }

    # Use TestMatcher to evaluate with details
    TestMatcher.evaluate_condition_with_details(condition, request)
  end

  defp preview_variables(socket) do
    case socket.assigns[:tenant_id] do
      nil ->
        %{}

      tenant_id ->
        VariableSubstitutor.load_variables(
          tenant_id,
          Map.get(socket.assigns.test, :environment_id)
        )
    end
  end

  # One field of one condition, from any of the condition editor's inputs:
  # the value is stored as typed, a header or query name fills the value
  # from the linked exchange, a JSON path or XPath fills the expected value
  # from its body, and the condition's match badge is recomputed.
  defp put_condition_field(socket, key, field, value) do
    test = socket.assigns.test
    conditions = test.conditions || %{}
    exchange_data = socket.assigns.exchange_data

    updated_condition =
      conditions
      |> Map.get(key, %{})
      |> Map.put(field, value)
      |> auto_populate_field_value(field, value, exchange_data)

    {updated_condition, validation_error} =
      process_path_extraction(updated_condition, field, value, exchange_data)

    updated_test = Map.put(test, :conditions, Map.put(conditions, key, updated_condition))

    # Send the updated test to the parent immediately, and keep the working
    # copy across parent-triggered update/2 calls.
    send(self(), {:update_test_conditions, updated_test})

    socket
    |> assign(:local_test, updated_test)
    |> assign(:test, updated_test)
    |> update_condition_status(key, updated_condition, validation_error)
    |> keep_typed_value_open(field == "value", "condition:#{key}")
  end

  # Helper functions for update_condition event handler

  # Extract condition params from various event patterns
  defp extract_condition_params(params) do
    extract_proxy_user_params(params) ||
      extract_direct_params(params) ||
      extract_select_change_params(params) ||
      extract_target_params(params) ||
      {nil, nil, nil}
  end

  # The proxy user select: a change event carries the input's own name and
  # value, so the select names itself after its condition.
  defp extract_proxy_user_params(%{"proxy_user_condition" => _} = params) do
    {key, value} = ProxyUserCondition.changed(params)
    {key, "value", value}
  end

  defp extract_proxy_user_params(_), do: nil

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

    if auto_value, do: Map.put(condition, "value", populated(auto_value)), else: condition
  end

  defp auto_populate_field_value(condition, _field, _value, _exchange_data), do: condition

  # Process path extraction (JSONPath or XPath) and return updated condition with validation error
  defp process_path_extraction(condition, "json_path", value, exchange_data) when value != "" do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_json_path_value(request_body, value) do
      {:ok, extracted_value} when extracted_value != nil ->
        Logger.info("[TestEditor] Auto-populated expected_value from JSONPath")

        {Map.put(condition, "expected_value", populated(extracted_value)), nil}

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

        {Map.put(condition, "expected_value", populated(extracted_value)), nil}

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

    match_result = evaluate_condition_against_request(condition, exchange_data, socket)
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

  # Get request and response data from the linked exchange, as the viewer may
  # see it: the editor renders it (a mismatch's "Linked exchange has", the
  # live assertion verdicts) and copies values out of it into new conditions
  # and assertions.
  defp get_exchange_data(test, tenant_id, current_user) do
    test
    |> stored_exchange_data(tenant_id, current_user)
    |> TestDisplayMasking.exchange_data(TestDisplayMasking.scope(current_user, tenant_id))
  end

  # A value copied out of the linked exchange into a condition or assertion.
  # One that holds the mask token is not copied: the token stands for what
  # the viewer may not see, and the row it would land in has no stored value
  # it could be restored to, so the row starts empty instead.
  defp populated(value) when is_binary(value) do
    if String.contains?(value, DataMasker.mask_value()), do: "", else: value
  end

  defp populated(value), do: value

  defp stored_exchange_data(test, tenant_id, current_user) do
    # First, check if we have a valid snapshot
    case Map.get(test, :source_exchange_snapshot) do
      snapshot when is_map(snapshot) and map_size(snapshot) > 0 ->
        Logger.debug("[TestEditor] Using snapshot for exchange data")

        snapshot
        |> build_data_from_snapshot(test)
        |> put_spy_client_response_body(test, tenant_id, current_user)

      _ ->
        # No snapshot, fall back to live fetch
        exchange_id = Map.get(test, :created_from_request_id)

        if exchange_id do
          fetch_exchange_data(exchange_id, test, tenant_id, current_user)
        else
          Logger.debug("[TestEditor] No created_from_request_id on test")
          build_data_from_test(test)
        end
    end
  rescue
    e ->
      Logger.error("[TestEditor] Error fetching exchange data: #{inspect(e)}")
      empty_exchange_data()
  end

  defp fetch_exchange_data(exchange_id, test, tenant_id, current_user) do
    case Ash.get(HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        build_data_from_exchange(exchange, test)

      error ->
        Logger.warning("[TestEditor] Failed to load exchange #{exchange_id}: #{inspect(error)}")
        build_data_from_test(test)
    end
  end

  defp build_data_from_snapshot(snapshot, test) do
    request_headers = Map.get(snapshot, "request_headers") || %{}
    response_headers = Map.get(snapshot, "response_headers") || %{}
    query_params = Map.get(snapshot, "query_params") || %{}
    {path, host, scheme, port} = extract_url_components_from_snapshot(snapshot)
    response_body = determine_response_body_from_snapshot(test, snapshot)

    %{
      request_body: Map.get(snapshot, "request_text_body") || "",
      response_body: response_body,
      status_code: Map.get(snapshot, "status_code"),
      method: Map.get(snapshot, "method"),
      path: path,
      host: host,
      scheme: scheme,
      port: port,
      client_ip: Map.get(snapshot, "client_ip") || "",
      proxy_user_id: Map.get(snapshot, "proxy_user_id"),
      response_time_us: Map.get(snapshot, "response_time_us"),
      request_headers: request_headers,
      response_headers: response_headers,
      query_params: query_params,
      request_header_names: Map.keys(request_headers),
      response_header_names: Map.keys(response_headers),
      query_param_names: Map.keys(query_params)
    }
  end

  defp extract_url_components_from_snapshot(snapshot) do
    case Map.get(snapshot, "url") do
      nil ->
        {"", "", "https", nil}

      url ->
        # URI.parse/1 always returns a %URI{} (never errors), so no
        # fallback clause — the type checker flags one as unreachable.
        %URI{path: p, host: h, scheme: s, port: port} = URI.parse(url)
        {p || "/", h || "", s || "https", port}
    end
  end

  defp determine_response_body_from_snapshot(test, snapshot) do
    test_type = Map.get(test, :type)
    test_response_body = Map.get(test, :response_text_body, "") || ""

    if test_type == :probe and test_response_body != "" do
      test_response_body
    else
      Map.get(snapshot, "response_text_body") || ""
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
      client_ip: Map.get(exchange, :client_ip) || "",
      proxy_user_id: Map.get(exchange, :proxy_user_id),
      response_time_us: Map.get(exchange, :response_time_us),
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
        # URI.parse/1 always returns a %URI{} (never errors), so no
        # fallback clause — the type checker flags one as unreachable.
        %URI{path: p, host: h, scheme: s, port: port} = URI.parse(url)
        {p || "/", h || "", s || "https", port}
    end
  end

  defp determine_response_body(test, exchange) do
    test_type = Map.get(test, :type)
    test_response_body = Map.get(test, :response_text_body, "") || ""

    cond do
      test_type == :probe and test_response_body != "" -> test_response_body
      spy?(test) -> TestFromExchange.client_response_text_body(exchange) || ""
      true -> Map.get(exchange, :response_text_body) || ""
    end
  end

  # A spy evaluates the response after the pipelines' response steps, so an
  # assertion it is given from the linked exchange starts from the body the
  # client got: the rewritten one when a pipeline rewrote it
  # (`TestFromExchange.client_response_text_body/1`). The snapshot keeps the
  # body as the upstream sent it, so the exchange is read for that one value.
  defp put_spy_client_response_body(data, test, tenant_id, current_user) do
    exchange_id = Map.get(test, :created_from_request_id)

    if spy?(test) and exchange_id do
      case Ash.get(HttpExchange, exchange_id, actor: current_user, tenant: tenant_id) do
        {:ok, exchange} ->
          if RewrittenBodies.rewritten?(exchange, :response),
            do: %{
              data
              | response_body: TestFromExchange.client_response_text_body(exchange) || ""
            },
            else: data

        {:error, error} ->
          Logger.warning(
            "[TestEditor] Failed to load exchange #{exchange_id} for its rewritten " <>
              "response body: #{inspect(error)}"
          )

          data
      end
    else
      data
    end
  end

  defp spy?(test), do: to_string(Map.get(test, :type)) == "spy"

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
      client_ip: "",
      proxy_user_id: nil,
      response_time_us: nil,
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
      client_ip: "",
      proxy_user_id: nil,
      response_time_us: nil,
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

  # Filter out reserved headers from normalized header map. The list of them is
  # `TestFromExchange.reserved_header?/1`, so a header dropped while building a
  # test from an exchange is the same one the editor refuses by hand.
  defp filter_illegal_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {_key, header} ->
      TestFromExchange.reserved_header?(Map.get(header, "name", ""))
    end)
    |> Map.new()
  end

  defp filter_illegal_headers(_), do: %{}

  # Only a mock's stored headers are filtered at creation; every other type
  # keeps them as recorded (see `filter_response_headers/2`).
  defp header_filter_type(test) do
    if to_string(Map.get(test, :type)) == "mock", do: :mock, else: :spy
  end

  # One row map per header or param, computed once rather than per attribute
  # that needs it — the row templates read the answers in several places and
  # `DataMasker.sensitive_key?/2` reads the settings cache per call.
  #
  # Two rules meet in a row and they are not the same one:
  #
  #   * `:state` says whether the value is on the page at all. It follows the
  #     tenant's mask lists (`MaskedValue.state/5`), the rule every surface
  #     masks by: a masked value is the token and a control, not an input.
  #   * `:sensitive?` only picks the STYLE of an input that is rendered — a
  #     password input with a visibility toggle — and also answers to the
  #     built-in sensitive-name patterns. It withholds nothing: the value of
  #     a password input is in the page.
  defp named_rows(params, kind, ref_prefix, masking, tenant_id) do
    params
    |> Enum.sort()
    |> Enum.map(fn {name, value} ->
      value_row(name, value, kind, "#{ref_prefix}:#{name}", masking, tenant_id)
      |> Map.put(:name, name)
    end)
  end

  defp header_rows(headers, masking, tenant_id) do
    headers
    |> Enum.sort()
    |> Enum.map(fn {key, header} ->
      Map.get(header, "name", "")
      |> value_row(
        Map.get(header, "value", ""),
        :header,
        "response_header:#{key}",
        masking,
        tenant_id
      )
      |> Map.merge(%{key: key, header: header})
    end)
  end

  defp value_row(name, value, kind, ref, masking, tenant_id) do
    state = MaskedValue.state(masking, kind, name, value, ref)

    %{
      ref: ref,
      state: state,
      # The mask token is never an input's value: a row that is shown masked
      # renders no input, and this is what an open one starts from.
      value: value,
      sensitive?: state == :plain and DataMasker.sensitive_key?(name, tenant_id)
    }
  end

  # The state of a condition's value: a header or query condition is about
  # the header or param its "field" names.
  defp condition_state(masking, key, condition) do
    MaskedValue.state(
      masking,
      TestMasking.keyed_kind(Map.get(condition, "type")),
      TestMasking.entry_key(condition),
      Map.get(condition, "value"),
      "condition:#{key}"
    )
  end

  # Per condition key, the state of a header or query condition's value
  # for `ConditionEditor.rows/1`; other types have no masked value.
  defp condition_value_states(masking, conditions) when is_map(conditions) do
    Map.new(conditions, fn {key, condition} ->
      state =
        if is_map(condition) and TestMasking.keyed_kind(Map.get(condition, "type")),
          do: condition_state(masking, key, condition),
          else: :plain

      {key, state}
    end)
  end

  defp condition_value_states(_masking, _conditions), do: %{}

  # The names a header or query condition's name field suggests: the linked
  # exchange's.
  defp condition_name_suggestions(exchange_data) do
    headers = Map.get(exchange_data, :request_header_names, [])

    %{
      "header" => headers,
      "headers" => headers,
      "query" => Map.get(exchange_data, :query_param_names, [])
    }
  end

  defp condition_mismatch_actual(masking, key, condition, statuses) do
    case Map.get(statuses, key) do
      {:no_match, details} -> mismatch_actual(masking, key, condition, details)
      _other -> nil
    end
  end

  # Whether a condition matches the linked exchange, beside its type: a
  # mismatch shows what the exchange has (`mismatch_actual/4`, masked as the
  # viewer would see it). `true`/`false` are the status's legacy form.
  attr :status, :any, required: true
  attr :actual, :string, default: nil

  defp condition_match_badge(assigns) do
    ~H"""
    <%= case @status do %>
      <% match when match == true or (is_tuple(match) and elem(match, 0) == :match) -> %>
        <span
          class="inline-flex items-center text-green-600 dark:text-green-400"
          title="Condition matches source request"
        >
          <.icon name="hero-check-circle" class="h-3.5 w-3.5" />
        </span>
      <% {:no_match, _details} -> %>
        <div class="flex flex-col gap-1 min-w-0">
          <span
            class="inline-flex items-center gap-1 text-red-600 dark:text-red-300"
            title={"Full value: #{@actual}"}
          >
            <.icon name="hero-x-circle" class="h-3.5 w-3.5" />
            <span class="text-xs font-medium">Mismatch</span>
          </span>
          <div class="text-xs text-gray-600 dark:text-gray-300 bg-red-50 dark:bg-red-900/20 px-2 py-1 rounded border border-red-200 dark:border-red-800">
            <span class="font-semibold">Linked exchange has:</span>
            <span class="font-mono">
              {String.slice(@actual, 0, 150)}{if String.length(@actual) > 150, do: "..."}
            </span>
          </div>
        </div>
      <% false -> %>
        <span
          class="inline-flex items-center text-red-600 dark:text-red-400"
          title="Condition does not match source request"
        >
          <.icon name="hero-x-circle" class="h-3.5 w-3.5" />
        </span>
      <% _ -> %>
        <span
          class="inline-flex items-center text-gray-600 dark:text-gray-300"
          title="Evaluating..."
        >
          <.icon name="hero-question-mark-circle" class="h-3.5 w-3.5" />
        </span>
    <% end %>
    """
  end

  # What a mismatch says the linked exchange has. For a condition on a masked
  # header or param that is the recorded value, so it is the token unless
  # the viewer has the condition's own value revealed.
  defp mismatch_actual(masking, key, condition, details) do
    actual = to_string(details[:actual] || "nil")
    kind = TestMasking.keyed_kind(Map.get(condition, "type"))
    name = TestMasking.entry_key(condition)

    if MaskedValue.masked_key?(masking, kind, name) and
         not MapSet.member?(masking.open, "condition:#{key}") and details[:actual] do
      DataMasker.mask_value()
    else
      actual
    end
  end

  # Check if a header name is valid.
  #
  # `reserved_allowed?` separates the two questions this used to answer at once:
  # whether the name is syntactically a header at all (always required), and
  # whether this test may carry it (only a mock may not — see
  # `filter_response_headers/2`).
  defp valid_header_name?(name, reserved_allowed? \\ false)

  defp valid_header_name?(name, reserved_allowed?) when is_binary(name) do
    trimmed = String.trim(name)
    # Must not be empty
    # Must not be a reserved header, unless this type may carry one
    # Must contain only valid characters (RFC 7230)
    trimmed != "" &&
      (reserved_allowed? or not TestFromExchange.reserved_header?(trimmed)) &&
      Regex.match?(~r/^[a-zA-Z0-9!#$%&'*+\-.^_`|~]+$/, trimmed)
  end

  defp valid_header_name?(_name, _reserved_allowed?), do: false

  # Convert structured headers back to flat map for storage
  # Only include headers that are enabled and valid
  defp convert_headers_to_flat_map(headers, test) when is_map(headers) do
    reserved_allowed? = Map.get(test, :type) != :mock

    headers
    |> Map.values()
    |> Enum.filter(fn header ->
      Map.get(header, "enabled", true) == true
    end)
    |> Enum.map(fn header ->
      {Map.get(header, "name", ""), Map.get(header, "value", "")}
    end)
    |> Enum.reject(fn {name, _value} ->
      name == "" || !valid_header_name?(name, reserved_allowed?)
    end)
    |> Map.new()
  end

  defp convert_headers_to_flat_map(_headers, _test), do: %{}

  # Validate all response headers
  # Returns :ok if all headers are valid, or {:error, [invalid_header_names]} if any are invalid
  defp validate_response_headers(headers, test) when is_map(headers) do
    reserved_allowed? = Map.get(test, :type) != :mock

    invalid_headers =
      headers
      |> Map.values()
      |> Enum.filter(fn header ->
        # Only validate enabled headers (disabled headers won't be saved anyway)
        Map.get(header, "enabled", true) == true
      end)
      |> Enum.map(fn header -> Map.get(header, "name", "") end)
      |> Enum.reject(fn name ->
        name == "" || valid_header_name?(name, reserved_allowed?)
      end)

    if invalid_headers == [] do
      :ok
    else
      {:error, invalid_headers}
    end
  end

  defp validate_response_headers(_headers, _test), do: :ok

  # A mock body can be tens of MB; the cap is a sanity limit, not a policy.
  @max_body_upload_bytes 100 * 1024 * 1024

  @impl true
  def mount(socket) do
    {:ok,
     allow_upload(socket, :response_body_file,
       accept: :any,
       max_entries: 1,
       max_file_size: @max_body_upload_bytes,
       auto_upload: true
     )}
  end

  @impl true
  def update(%{test: test} = assigns, socket) do
    Logger.debug("[TestEditor.update] ===== UPDATE CALLED =====")
    log_incoming_test(test)

    local_test = socket.assigns[:local_test]
    log_local_test(local_test)

    {should_update_test, current_test} =
      socket |> working_copy(assigns, local_test) |> determine_should_update(test)

    socket = maybe_assign_masking(socket, assigns, test, should_update_test)

    test =
      prepare_test_for_display(test, current_test, should_update_test, socket.assigns.masking)

    socket = update_socket_for_test(socket, assigns, test, local_test, should_update_test)

    # Only fetch DB data when the test actually changed (e.g., different test selected).
    # When should_update_test is false, the update was triggered by a local edit
    # (e.g., typing in a condition input) and re-fetching would cause unnecessary
    # re-renders that steal focus from the active input.
    {exchange_data, condition_match_status, available_variables, available_environments} =
      if should_update_test do
        ed = get_exchange_data(socket.assigns.test, assigns.tenant_id, assigns.current_user)
        cms = build_condition_match_status(socket, ed)

        {av, ae} =
          if ReactiveProxy.Licensing.feature_enabled?(:variables) do
            {load_available_variables(assigns.tenant_id, test, assigns.current_user),
             load_available_environments(assigns.tenant_id, assigns.current_user)}
          else
            {[], []}
          end

        {ed, cms, av, ae}
      else
        {socket.assigns[:exchange_data] || empty_exchange_data(),
         socket.assigns[:condition_match_status] || %{},
         socket.assigns[:available_variables] || [],
         socket.assigns[:available_environments] || []}
      end

    socket =
      socket
      |> assign(:exchange_data, exchange_data)
      |> assign(:condition_match_status, condition_match_status)
      |> assign(:available_variables, available_variables)
      |> assign(:available_environments, available_environments)
      |> assign_new(:condition_validation_errors, fn -> %{} end)
      |> assign_new(:show_ignore_rules, fn -> false end)
      |> assign_new(:show_history, fn -> false end)
      |> assign_new(:proxy_user_options, fn ->
        ProxyUserCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)

    # Reading the file head is disk I/O, so do it only when the test actually
    # changed — `update/2` also fires on every keystroke in the form.
    socket =
      if should_update_test do
        assign_response_body_file(socket)
      else
        assign_new(socket, :response_body_file, fn -> nil end)
      end

    Logger.debug("[TestEditor.update] ===== UPDATE END =====")
    {:ok, socket}
  end

  # A mock response body over the inline threshold is stored on disk
  # (`Testing.Test.maybe_store_large_response_body_to_file/1`), which leaves
  # `response_text_body` nil. The editor's textarea then rendered blank and an
  # 800 KB mock looked empty — indistinguishable from a genuinely bodyless
  # one. Describe the file instead, with a head-of-file preview.
  #
  # Returns nil for inline bodies, so the template can branch on presence.
  @body_preview_bytes 4096

  defp response_body_file_info(test) do
    path = Map.get(test, :response_body_file_path)

    if to_string(Map.get(test, :response_storage_type)) == "file" and
         is_binary(path) and path != "" do
      build_body_file_info(test, path)
    end
  end

  # The preview is a part of the stored body, so it is shown masked by the
  # tenant's body patterns until a permitted viewer reveals it (the same
  # control as the inline body's). The head of the file is masked as it
  # was read: a span the preview cuts through is not matched.
  defp assign_response_body_file(socket) do
    info = response_body_file_info(socket.assigns.test)
    masking = socket.assigns.masking

    info =
      case info do
        %{preview: preview} when is_binary(preview) ->
          masked = DataMasker.mask_body(preview, masking.tenant_id)

          info
          |> Map.put(:masked?, masked != preview)
          |> Map.put(:stored_preview, if(masking.permitted, do: preview))
          |> Map.put(:preview, masked)

        %{} ->
          info |> Map.put(:masked?, false) |> Map.put(:stored_preview, nil)

        nil ->
          nil
      end

    assign(socket, :response_body_file, info)
  end

  # The "Replace body" textarea on a file-backed mock starts EMPTY — it is a
  # replacement box, not the current value — so a plain save posts
  # `response_text_body: ""`. Writing that keeps the file path (nothing spills
  # an empty body) but parks a "" inline body next to it, and every reader
  # that prefers an inline body over the path — `ResponseDiffer.response_body/1`
  # above all — then sees the mock as bodyless: the staleness diff reports the
  # whole live response as added, and drift analysis gives up on the mock.
  # Honour the label ("Leave empty to keep it") by dropping the key instead.
  defp drop_blank_body_replacement(params, test) do
    if to_string(Map.get(test, :response_storage_type)) == "file" and
         String.trim(to_string(Map.get(params, "response_text_body") || "")) == "" do
      Map.delete(params, "response_text_body")
    else
      params
    end
  end

  # A saved test carries its tenant, and its file must sit in that tenant's
  # storage. A working copy without one falls back to the root check.
  defp body_file_readable?(test, path) do
    case Map.get(test, :tenant_id) do
      tenant_id when is_binary(tenant_id) -> BodyStorage.within_tenant_storage?(path, tenant_id)
      _none -> BodyStorage.within_storage_root?(path)
    end
  end

  defp build_body_file_info(test, path) do
    base = %{
      name: Path.basename(path),
      size: Map.get(test, :response_body_size) || 0,
      preview: nil,
      truncated?: false,
      binary?: false,
      error: nil
    }

    # `response_body_file_path` is writable over the API, so every reader
    # gates on containment before touching the file — the editor included.
    if body_file_readable?(test, path) do
      read_body_preview(base, path)
    else
      %{
        base
        | error:
            "This mock points at a file outside this tenant's body storage; refusing to read it."
      }
    end
  end

  defp read_body_preview(base, path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        try do
          build_preview(
            %{base | size: file_size(path, base.size)},
            IO.binread(file, @body_preview_bytes)
          )
        after
          File.close(file)
        end

      {:error, reason} ->
        Logger.error("[TestEditor] cannot read mock body file #{path}: #{inspect(reason)}")

        %{
          base
          | error:
              "The stored body file is missing or unreadable (#{inspect(reason)}). " <>
                "This mock would serve an empty body."
        }
    end
  end

  defp build_preview(base, head) when is_binary(head) do
    if String.valid?(head) do
      %{base | preview: head, truncated?: base.size > byte_size(head)}
    else
      # Not an error: the file is readable and downloadable, just not previewable.
      %{base | binary?: true}
    end
  end

  defp build_preview(base, :eof), do: %{base | preview: ""}

  defp build_preview(base, {:error, reason}) do
    %{base | error: "Could not read the stored body file (#{inspect(reason)})."}
  end

  defp file_size(path, fallback) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> fallback
    end
  end

  defp load_available_variables(tenant_id, test, current_user) do
    # Load selected environment's variables (if any) and global variables
    environment_id = Map.get(test, :environment_id)
    env_variables = load_env_variables(tenant_id, environment_id, current_user)
    global_variables = load_global_variables(tenant_id, current_user)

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

  defp load_available_environments(tenant_id, current_user) do
    case Environment.by_tenant(tenant_id,
           tenant: tenant_id,
           actor: current_user
         ) do
      {:ok, environments} ->
        Enum.map(environments, fn env ->
          %{id: env.id, name: env.name}
        end)

      {:error, error} ->
        Logger.warning(
          "[TestEditor] Failed to load environments for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_env_variables(_tenant_id, nil, _current_user), do: []

  defp load_env_variables(tenant_id, environment_id, current_user) do
    case Variable.list_by_environment(environment_id,
           tenant: tenant_id,
           actor: current_user
         ) do
      {:ok, variables} ->
        variables

      {:error, error} ->
        Logger.warning(
          "[TestEditor] Failed to load env variables for #{environment_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_global_variables(tenant_id, current_user) do
    case Variable.by_tenant(tenant_id, tenant: tenant_id, actor: current_user) do
      {:ok, variables} ->
        Enum.filter(variables, & &1.is_global)

      {:error, error} ->
        Logger.warning(
          "[TestEditor] Failed to load global variables for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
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
    Logger.debug("[TestEditor.update] local_test assign: nil")
  end

  defp log_local_test(local_test) do
    Logger.debug("[TestEditor.update] local_test assign: EXISTS")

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

  # The test the form is working on, which an update for the same test
  # leaves alone. There is none after a switch to another tenant under an
  # open editor: what is on the form was loaded under the other tenant's
  # masking and the viewer's role there, so it is loaded again as if the
  # editor had just opened.
  defp working_copy(socket, assigns, local_test) do
    tenant_changed? =
      Map.has_key?(socket.assigns, :tenant_id) and
        socket.assigns.tenant_id != assigns.tenant_id

    if tenant_changed?, do: nil, else: local_test || Map.get(socket.assigns, :test)
  end

  defp maybe_assign_masking(socket, assigns, test, true),
    do: assign_masking(socket, assigns, test)

  defp maybe_assign_masking(socket, _assigns, _test, false), do: socket

  # The viewer's permission, and what follows from it: the scope the test is
  # put on the form under, and the state of the rows that hold a masked
  # value. Read when the editor opens on a test and when the tenant changes.
  defp assign_masking(socket, assigns, test) do
    permitted? = MaskingAccess.unmasked?(assigns.current_user, assigns.tenant_id)
    masking = MaskedValue.new(permitted?, assigns.tenant_id)

    socket
    |> assign(:masking, masking)
    |> assign(:stored_values, stored_values(test, masking))
    |> assign(:masked_write_source, new_test_write_source(test, masking))
    |> assign(:body_masking, body_masking(test, masking.tenant_id))
    |> assign(:field_errors, %{})
  end

  @masked_fields [
    :response_headers,
    :request_headers,
    :query_params,
    :response_text_body,
    :request_text_body,
    :target_url,
    :conditions,
    :assertions,
    :source_exchange_snapshot
  ]

  # What the test holds in the fields the form shows masked, for a viewer
  # who is shown the token in their place. It stays in the editor's assigns
  # and is rendered nowhere; a write names it as the source the token is
  # restored from (`Testing.Changes.RestoreMaskedWrites`) when the record
  # itself does not hold the values.
  defp stored_values(_test, %{permitted: true}), do: nil
  defp stored_values(test, _masking), do: Map.take(test, @masked_fields)

  # A test that is not saved yet has no record to restore the token from:
  # one built from a recorded exchange holds the recorded values only here.
  defp new_test_write_source(test, masking) do
    if is_nil(Map.get(test, :id)), do: stored_values(test, masking)
  end

  @body_fields [:response_text_body, :request_text_body]

  # Per body field: whether the tenant's patterns hide any of it, and the
  # masked text the form shows.
  defp body_masking(test, tenant_id) do
    Map.new(@body_fields, fn field ->
      stored = Map.get(test, field)
      shown = TestDisplayMasking.body(stored, tenant_id)
      {field, %{masked?: is_binary(stored) and shown != stored, shown: shown}}
    end)
  end

  # How a body field is on the form:
  #
  #   * `:plain` - nothing of it is masked
  #   * `:masked` - shown masked to a viewer who may not see it; it may be
  #     saved as it is shown or replaced whole
  #   * `:locked` - shown masked and read-only to a viewer who may reveal it
  #   * `:revealed` - the stored text, editable
  defp body_state(masking, body_masking, field) do
    cond do
      not get_in(body_masking, [field, :masked?]) -> :plain
      not masking.permitted -> :masked
      MapSet.member?(masking.open, body_ref(field)) -> :revealed
      true -> :locked
    end
  end

  defp body_ref(field), do: "body:#{field}"

  # The text of a body field's textarea.
  defp body_text(test, masking, body_masking, field) do
    case body_state(masking, body_masking, field) do
      :locked -> get_in(body_masking, [field, :shown]) || ""
      _ -> Map.get(test, field) || ""
    end
  end

  defp masked_hint?(text), do: is_binary(text) and String.contains?(text, DataMasker.mask_value())

  defp prepare_test_for_display(test, _current_test, true, masking) do
    test = TestDisplayMasking.test(test, masking.scope)
    conditions = list_to_map_for_ui(test.conditions)
    conditions = maybe_add_default_mock_condition(conditions, test)

    %{
      test
      | conditions: conditions,
        assertions: list_to_map_for_ui(test.assertions),
        response_headers:
          test.response_headers
          |> normalize_headers_for_ui()
          |> filter_response_headers(test)
    }
  end

  defp prepare_test_for_display(_test, current_test, false, _masking), do: current_test

  # Only a mock serves its stored response headers, and only a mock renders them
  # (`mock_response_section/1` is gated on the type), so only a mock's are
  # filtered — the same rule, and the same reason, as
  # `TestFromExchange.response_headers/3`.
  #
  # A spy's stored headers are the reference `ResponseDiffer` compares live
  # traffic against, and the live samples come out of the same recording
  # pipeline. Dropping `content-length` from the reference and not from the
  # samples reports permanent phantom drift on that header — so for a spy these
  # pass through untouched, visible nowhere and edited by nobody.
  defp filter_response_headers(headers, test) do
    if Map.get(test, :type) == :mock, do: filter_illegal_headers(headers), else: headers
  end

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
    # A different test: the previous one's working copy must not win in the
    # next update/2.
    |> assign(:local_test, nil)
    |> assign(:form_error, nil)
    |> assign(:condition_types, condition_types())
    |> assign(:host_mode, nil)
    |> assign(:host_pattern_draft, nil)
    |> assign(:add_request_assertion_select, "")
    |> assign_body_matching(assigns.tenant_id)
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
    |> assign_new(:add_request_assertion_select, fn -> "" end)
  end

  # The tenant's body matching switch and cap, for the note under the match
  # conditions. Read when the editor opens on a test (and after a tenant
  # switch, which reloads the test), never per render: both come from the
  # settings cache, but update/2 runs on every keystroke.
  defp assign_body_matching(socket, tenant_id) do
    socket
    |> assign(:body_matching_enabled, Settings.body_matching_enabled?(tenant_id))
    |> assign(:body_match_max_bytes, Settings.get_body_match_max_bytes(tenant_id))
  end

  # Only called from the `should_update_test` branch of update/2 — the
  # skip-refetch case reuses socket.assigns[:condition_match_status] inline.
  defp build_condition_match_status(socket, exchange_data) do
    conditions = Map.get(socket.assigns.test, :conditions, %{})

    Enum.reduce(conditions, %{}, fn {key, condition}, acc ->
      if is_map(condition) and Map.has_key?(condition, "type") do
        match_result = evaluate_condition_against_request(condition, exchange_data, socket)
        Map.put(acc, key, match_result)
      else
        acc
      end
    end)
  end

  @impl true
  def handle_event("validate", %{"test" => test_params}, socket) do
    test = socket.assigns.test

    # Update basic form fields to preserve values during re-renders
    updated_test =
      test
      |> maybe_update_field(:name, test_params["name"])
      |> maybe_update_field(:description, test_params["description"])
      |> maybe_update_body(:response_text_body, test_params, socket)
      |> maybe_update_body(:request_text_body, test_params, socket)
      |> maybe_update_field(:target_url, test_params["target_url"])
      |> maybe_update_field(:target_method, test_params["target_method"])
      |> maybe_update_uuid_field(:environment_id, test_params["environment_id"])
      |> maybe_update_int_field(:status_code, test_params["status_code"])
      |> maybe_update_int_field(:response_delay_ms, test_params["response_delay_ms"])
      |> maybe_update_field(:response_content_encoding, test_params["response_content_encoding"])
      |> maybe_update_int_field(:timeout_ms, test_params["timeout_ms"])
      |> maybe_update_int_field(:priority, test_params["priority"])
      |> maybe_update_field(:host_pattern, test_params["host_pattern"])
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

  # Label event handlers
  def handle_event("add_label", %{"key" => key, "value" => value}, socket) do
    key = String.trim(key)
    value = String.trim(value)

    if key != "" and value != "" do
      test = socket.assigns.test
      labels = Map.get(test, :labels) || %{}
      updated_labels = Map.put(labels, key, value)
      updated_test = Map.put(test, :labels, updated_labels)
      {:noreply, assign(socket, :test, updated_test)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("remove_label", %{"key" => key}, socket) do
    test = socket.assigns.test
    labels = Map.get(test, :labels) || %{}
    updated_labels = Map.delete(labels, key)
    updated_test = Map.put(test, :labels, updated_labels)
    {:noreply, assign(socket, :test, updated_test)}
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

    # The rows' refs carry their key, so they shift with the rows.
    shift_ref = fn
      "response_header:" <> key -> "response_header:#{String.to_integer(key) + 1}"
      ref -> ref
    end

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> update_masking(&MaskedValue.rename(&1, shift_ref))}
  end

  def handle_event("remove_response_header", %{"key" => key}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers, %{})
    updated_headers = Map.delete(headers, key)
    updated_test = %{test | response_headers: updated_headers}

    # Clear form error when removing headers (might fix validation issues)
    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> assign(:form_error, nil)
     |> update_masking(&MaskedValue.forget(&1, "response_header:#{key}"))}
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
    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> assign(:form_error, nil)
     |> keep_typed_value_open(field == "value", "response_header:#{key}")}
  end

  # Request header event handlers (for request tests)
  def handle_event("add_request_header", _, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    # Add a new empty header
    updated_headers = Map.put(headers, "New-Header", "")
    updated_test = Map.put(test, :request_headers, updated_headers)
    socket = assign(socket, :local_test, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_request_header", %{"name" => name}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    updated_headers = Map.delete(headers, name)
    updated_test = Map.put(test, :request_headers, updated_headers)
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> update_masking(&MaskedValue.forget(&1, "request_header:#{name}"))}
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
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> rename_masking_ref("request_header:#{old_name}", "request_header:#{new_name}")}
  end

  def handle_event("update_request_header_value", %{"name" => name, "value" => value}, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    updated_headers = Map.put(headers, name, value)
    updated_test = Map.put(test, :request_headers, updated_headers)
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> keep_typed_value_open(true, "request_header:#{name}")}
  end

  # Request query param event handlers (for request tests)
  def handle_event("add_request_query_param", _, socket) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.put(params, "new_param", "")
    updated_test = Map.put(test, :query_params, updated_params)
    socket = assign(socket, :local_test, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  def handle_event("remove_request_query_param", %{"name" => name}, socket) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.delete(params, name)
    updated_test = Map.put(test, :query_params, updated_params)
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> update_masking(&MaskedValue.forget(&1, "query_param:#{name}"))}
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
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> rename_masking_ref("query_param:#{old_name}", "query_param:#{new_name}")}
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
    socket = assign(socket, :local_test, updated_test)

    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> keep_typed_value_open(true, "query_param:#{name}")}
  end

  # ---- masked values: reveal, hide, override, discard ----------------------

  # The permission is read again rather than taken from the assigns: the eye
  # is only sent to a viewer who had it when the editor opened, and an event
  # pushed by a client that was never sent one is refused here.
  def handle_event("reveal_masked_value", %{"row" => ref}, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    cond do
      parse_ref(ref) == :unknown ->
        Logger.warning("[TestEditor] Refused reveal_masked_value: unknown row #{inspect(ref)}")
        {:noreply, socket}

      not MaskingAccess.unmasked?(user, tenant_id) ->
        Logger.warning(
          "[TestEditor] Refused reveal_masked_value for #{inspect(ref)}: user " <>
            "#{inspect(user && Map.get(user, :id))} may not see unmasked data in tenant " <>
            inspect(tenant_id)
        )

        {:noreply, refuse_reveal(socket)}

      not socket.assigns.masking.permitted ->
        # Permitted now, but the form was loaded for a viewer who was not:
        # it holds the token, and there is no stored value on it to show.
        Logger.warning(
          "[TestEditor] Refused reveal_masked_value for #{inspect(ref)}: the editor was " <>
            "opened masked for user #{inspect(Map.get(user, :id))}; reopen it to reveal"
        )

        {:noreply,
         push_event(socket, "notification", %{
           type: "info",
           message: "Close and reopen the editor to see masked values"
         })}

      true ->
        {:noreply, update_masking(socket, &MaskedValue.open(&1, ref))}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    socket = update_masking(socket, &MaskedValue.close(&1, ref))

    # A revealed body may have been edited: what is shown in its place once
    # it is masked again is the masked form of what the form holds now.
    socket =
      case parse_ref(ref) do
        {:body, field} when field in @body_fields ->
          assign(
            socket,
            :body_masking,
            Map.merge(
              socket.assigns.body_masking,
              socket.assigns.test
              |> body_masking(socket.assigns.masking.tenant_id)
              |> Map.take([field])
            )
          )

        _ ->
          socket
      end

    {:noreply, socket}
  end

  def handle_event("override_masked_value", %{"row" => ref}, socket) do
    masking = socket.assigns.masking
    parsed = parse_ref(ref)

    cond do
      parsed == :unknown or match?({:body, _}, parsed) ->
        Logger.warning("[TestEditor] Refused override_masked_value: no such row #{inspect(ref)}")
        {:noreply, socket}

      masking.permitted ->
        # A viewer who may see the value edits it after revealing it; an
        # override would throw the stored value away unseen.
        Logger.warning(
          "[TestEditor] Ignored override_masked_value for #{inspect(ref)}: the viewer may reveal"
        )

        {:noreply, socket}

      true ->
        test = socket.assigns.test

        # Only a row that holds the token stands for a stored value, which
        # is what discarding the override goes back to.
        masking =
          if row_value(test, parsed) == DataMasker.mask_value(),
            do: MaskedValue.put_stored(masking, ref),
            else: masking

        updated_test = put_row_value(test, parsed, "")

        {:noreply,
         socket
         |> assign(:test, updated_test)
         |> sync_local_test(updated_test)
         |> assign(:masking, MaskedValue.open(masking, ref))}
    end
  end

  def handle_event("discard_masked_override", %{"row" => ref}, socket) do
    masking = socket.assigns.masking
    parsed = parse_ref(ref)

    if parsed != :unknown and not masking.permitted and MaskedValue.stored?(masking, ref) do
      updated_test = put_row_value(socket.assigns.test, parsed, DataMasker.mask_value())

      {:noreply,
       socket
       |> assign(:test, updated_test)
       |> sync_local_test(updated_test)
       |> assign(:masking, MaskedValue.close(masking, ref))}
    else
      Logger.warning(
        "[TestEditor] Ignored discard_masked_override for #{inspect(ref)}: no stored value " <>
          "behind that row"
      )

      {:noreply, socket}
    end
  end

  def handle_event("save", %{"test" => test_params}, socket) do
    Logger.info("[TestEditor.save] ========== SAVE EVENT RECEIVED ==========")
    Logger.info("[TestEditor.save] test_params: #{inspect(test_params)}")

    socket = assign(socket, :field_errors, %{})
    test = socket.assigns.test

    # Saving a test that has no id creates one, which needs the tenant admin
    # or test admin role. The role is read again here: the page refuses to
    # open the editor without it, and that stops nobody from pushing the event.
    case create_access(test, socket) do
      :granted ->
        save(test, test_params, socket)

      access ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        TestWriteAccess.log_refusal("TestsLive.Editor save", user, tenant_id, access)

        {:noreply,
         assign(socket, :form_error, TestWriteAccess.refusal_message(access, "create tests"))}
    end
  end

  # `cancel_upload/3` raises on a ref that is no longer in the upload — a
  # double-click on the X, or a click racing a save that consumed the entry —
  # and that raise would take the whole editor (and its unsaved edits) down.
  def handle_event("cancel_body_upload", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.response_body_file.entries, &(&1.ref == ref)) do
      {:noreply, cancel_upload(socket, :response_body_file, ref)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("add_condition", params, socket) do
    type = params["condition_type"] || ""

    cond do
      type == "" ->
        {:noreply, socket}

      not Enum.any?(condition_types(), &(elem(&1, 1) == type)) ->
        Logger.warning("[TestEditor] refused a #{inspect(type)} condition: not offered")
        {:noreply, socket}

      true ->
        test = socket.assigns.test
        conditions = test.conditions || %{}
        next_key = generate_next_condition_key(conditions)
        exchange_data = socket.assigns.exchange_data
        defaults = build_condition_defaults(test, exchange_data)

        new_condition =
          type
          |> ConditionEditor.default_condition("field")
          |> prefill_condition(defaults, exchange_data)

        updated_test = Map.put(test, :conditions, Map.put(conditions, next_key, new_condition))

        {:noreply, assign(socket, :test, updated_test)}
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
      |> update_masking(&MaskedValue.forget(&1, "condition:#{key}"))

    {:noreply, socket}
  end

  def handle_event("toggle_condition", %{"key" => key}, socket) do
    test = socket.assigns.test
    conditions = test.conditions || %{}

    # A condition without the key is enabled, so the first toggle disables it.
    updated_condition =
      conditions
      |> Map.get(key, %{})
      |> Map.update("enabled", false, &(!&1))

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

    # Keep the working copy across parent-triggered update/2 calls
    socket = assign(socket, :local_test, updated_test)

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

    # Keep the working copy across parent-triggered update/2 calls
    socket = assign(socket, :local_test, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  # An operator select of `ConditionEditor`, named `operator_<key>`.
  def handle_event("update_condition_operator", params, socket) do
    with ["operator_" <> key = name] <- params["_target"],
         value when is_binary(value) <- params[name] do
      {:noreply, put_condition_field(socket, key, "operator", value)}
    else
      _ ->
        Logger.warning(
          "[TestEditor] update_condition_operator called with incomplete params: #{inspect(params)}"
        )

        {:noreply, socket}
    end
  end

  def handle_event("update_condition", params, socket) do
    case extract_condition_params(params) do
      {key, field, value} when is_binary(key) and is_binary(field) and not is_nil(value) ->
        {:noreply, put_condition_field(socket, key, field, value)}

      _ ->
        Logger.warning(
          "[TestEditor] update_condition called with incomplete params: #{inspect(params)}"
        )

        {:noreply, socket}
    end
  end

  # The host field's "Any host" / "Specific hosts" choice
  # (`Components.HostPatternField`). "Any host" saves as nil; what was typed
  # is kept so "Specific hosts" can put it back.
  def handle_event("set_host_mode", %{"mode" => "any"}, socket) do
    test = socket.assigns.test
    current = Map.get(test, :host_pattern)

    draft =
      if blank_host?(current) or HostPatternField.any_host_pattern?(current),
        do: socket.assigns[:host_pattern_draft],
        else: current

    {:noreply,
     socket
     |> assign(:test, Map.put(test, :host_pattern, nil))
     |> assign(:host_mode, :any)
     |> assign(:host_pattern_draft, draft)}
  end

  def handle_event("set_host_mode", %{"mode" => "pattern"}, socket) do
    test = socket.assigns.test
    current = Map.get(test, :host_pattern)

    value =
      if blank_host?(current) or HostPatternField.any_host_pattern?(current),
        do: socket.assigns[:host_pattern_draft],
        else: current

    {:noreply,
     socket
     |> assign(:test, Map.put(test, :host_pattern, value))
     |> assign(:host_mode, :pattern)}
  end

  def handle_event("set_host_mode", params, socket) do
    Logger.warning("[TestEditor] set_host_mode called with unknown params: #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  # Update, or Enter in the box (its own form's submit, which carries the
  # input's value).
  def handle_event("update_exchange_link", params, socket) do
    exchange_id =
      params
      |> Map.get("exchange_id", Map.get(socket.assigns, :exchange_id_input, ""))
      |> Kernel.||("")
      |> String.trim()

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

              {:noreply,
               push_event(socket, "notification", %{
                 type: "error",
                 message: "No exchange with id #{valid_uuid} is recorded for this tenant"
               })}
          end

        :error ->
          Logger.warning("[TestEditor] Invalid UUID format: #{exchange_id}")

          {:noreply,
           push_event(socket, "notification", %{
             type: "error",
             message: "#{exchange_id} is not an exchange id"
           })}
      end
    end
  end

  def handle_event("clear_exchange_link", _params, socket) do
    test = socket.assigns.test
    updated_test = Map.put(test, :created_from_request_id, nil)

    # Clear exchange data
    exchange_data = empty_exchange_data()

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
             tenant: socket.assigns.tenant_id
           ) do
        {:ok, exchange} ->
          # Update only response fields, keeping conditions and assertions
          # unchanged. The headers go through the SAME builder creation uses,
          # so a repopulated mock drops exactly what a freshly created one
          # would: the reserved names, redacted values, the tenant's
          # `strip_mock_response_headers` and a `content-encoding` that
          # mislabels a body the recorder decompressed. A non-mock type asks
          # for `:spy`, which keeps every header, because a spy's stored
          # headers are `ResponseDiffer`'s reference.
          recorded_headers =
            TestFromExchange.response_headers(
              exchange,
              header_filter_type(test),
              socket.assigns.tenant_id
            )

          normalized_headers = normalize_headers_for_ui(recorded_headers)

          # Mirrors `TestFromExchange.params/4`: a decompressed body loses its
          # recorded content-encoding header and remembers the coding here so
          # the mock is re-compressed at serve time. Non-mock types keep nil.
          content_encoding =
            if to_string(Map.get(test, :type)) == "mock",
              do: TestFromExchange.response_content_encoding(exchange, :mock)

          updated_test =
            test
            |> Map.put(:status_code, exchange.status_code)
            |> Map.put(:response_headers, normalized_headers)
            |> Map.put(:response_content_encoding, content_encoding)
            |> Map.put(:response_text_body, exchange.response_text_body)
            |> Map.put(:response_binary_body, exchange.response_binary_body)
            |> Map.put(:response_body_file_path, exchange.response_body_file_path)
            |> Map.put(:response_content_type, exchange.response_content_type)
            |> Map.put(:response_body_size, exchange.response_body_size)
            |> Map.put(:response_storage_type, exchange.response_storage_type)
            |> Map.put(:response_is_truncated, exchange.response_is_truncated)

          Logger.info("[TestEditor] Repopulated response data from exchange #{exchange_id}")

          {:noreply, put_repopulated_response(socket, updated_test, recorded_headers)}

        {:error, error} ->
          Logger.error(
            "[TestEditor] Failed to fetch exchange for repopulation: #{inspect(error)}"
          )

          # A LiveComponent's put_flash is dropped, so the failure is a toast.
          # The common case is an exchange that retention has since removed.
          message =
            if exchange_not_found?(error),
              do:
                "The exchange this mock was created from is no longer recorded, " <>
                  "so there is nothing to repopulate from",
              else: "Failed to load the linked exchange: #{Exception.message(error)}"

          {:noreply, push_event(socket, "notification", %{type: "error", message: message})}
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
      "[TestEditor] Exchange data loaded - request_body: #{String.length(exchange_data.request_body)} bytes, response_body: #{String.length(exchange_data.response_body)} bytes, status: #{inspect(exchange_data.status_code)}, method: #{inspect(exchange_data.method)}"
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
              "value" => populated(exchange_data.request_body),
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
          "value" => populated(exchange_data.response_body),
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

    # Keep the working copy across parent-triggered update/2 calls
    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

    # The rows after the removed one move up, and their refs carry the
    # index: every row of the group is masked again rather than letting one
    # inherit what its neighbour had open.
    {:noreply,
     socket
     |> assign(:test, updated_test)
     |> forget_assertion_refs(path)}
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

    socket = assign(socket, :local_test, updated_test)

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

        socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

      # Clean both name fields and set the correct one for the new type
      name_key = assertion_name_key(type)
      stale_key = if name_key == "header_name", do: "param_name", else: "header_name"

      updated_assertion =
        assertion
        |> Map.put("type", type)
        |> Map.put("operator", default_operator)
        |> Map.put("value", default_value)
        |> Map.put(name_key, "")
        |> Map.delete(stale_key)

      updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
      updated_group = Map.put(group, "assertions", updated_assertions_list)

      updated_assertions = put_in_path(assertions, local_path, updated_group)
      updated_test = put_assertions_for_path(test, path, updated_assertions)

      socket = assign(socket, :local_test, updated_test)

      {:noreply,
       socket
       |> assign(:test, updated_test)
       |> update_masking(&MaskedValue.forget(&1, assertion_ref(path, index)))}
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

      socket = assign(socket, :local_test, updated_test)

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
      socket = assign(socket, :local_test, updated_test)

      {:noreply,
       socket
       |> assign(:test, updated_test)
       |> keep_typed_value_open(true, assertion_ref(path, index_str))}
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
        socket = assign(socket, :local_test, updated_test)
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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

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

    socket = assign(socket, :local_test, updated_test)

    {:noreply, assign(socket, :test, updated_test)}
  end

  @impl true
  def handle_event("toggle_ignore_rules", _params, socket) do
    {:noreply, assign(socket, :show_ignore_rules, !socket.assigns.show_ignore_rules)}
  end

  def handle_event("toggle_history", _params, socket) do
    {:noreply, assign(socket, :show_history, !socket.assigns.show_history)}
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
          # Only the rules changed. The rest of the form stays the working
          # copy it is: the saved record holds the stored values, in the
          # stored shape, and is not what the form shows.
          working_copy =
            Map.put(test, :ignored_diff_patterns, updated_test.ignored_diff_patterns)

          {:noreply,
           socket
           |> assign(:test, working_copy)
           |> sync_local_test(working_copy)}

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

  # ---- masked values: helpers ---------------------------------------------

  # `repopulated` is the working copy with the linked exchange's RECORDED
  # response on it, and `recorded_headers` that response's headers as a flat
  # map. They go on the form as any stored value does: masked, with every
  # response row closed again. A viewer who is shown the token saves it, so
  # the recorded values become the source the write restores it from.
  defp put_repopulated_response(socket, repopulated, recorded_headers) do
    masking =
      MaskedValue.rename(socket.assigns.masking, fn
        "response_header:" <> _ -> nil
        "body:response" <> _ -> nil
        ref -> ref
      end)

    recorded = %{
      response_headers: recorded_headers,
      response_text_body: Map.get(repopulated, :response_text_body)
    }

    shown = TestDisplayMasking.test(recorded, masking.scope)

    working_copy =
      repopulated
      |> Map.put(:response_headers, normalize_headers_for_ui(shown.response_headers))
      |> Map.put(:response_text_body, shown.response_text_body)

    write_source =
      if socket.assigns.stored_values do
        Map.merge(socket.assigns.masked_write_source || socket.assigns.stored_values, recorded)
      end

    socket
    |> assign(:test, working_copy)
    |> sync_local_test(working_copy)
    |> assign(:masking, masking)
    |> assign(:masked_write_source, write_source)
    |> assign(
      :body_masking,
      Map.merge(
        socket.assigns.body_masking,
        recorded |> body_masking(masking.tenant_id) |> Map.take([:response_text_body])
      )
    )
    |> assign_response_body_file()
  end

  defp update_masking(socket, fun), do: assign(socket, :masking, fun.(socket.assigns.masking))

  # The viewer typed this value, so it stays on the form as they typed it
  # even though the row's key is a masked one.
  defp keep_typed_value_open(socket, true, ref),
    do: update_masking(socket, &MaskedValue.open(&1, ref))

  defp keep_typed_value_open(socket, false, _ref), do: socket

  defp rename_masking_ref(socket, old_ref, new_ref) do
    update_masking(
      socket,
      &MaskedValue.rename(&1, fn
        ^old_ref -> new_ref
        ref -> ref
      end)
    )
  end

  defp assertion_ref(path, index), do: "assertion:#{path}:#{index}"

  defp forget_assertion_refs(socket, path) do
    prefix = "assertion:#{path}:"

    update_masking(
      socket,
      &MaskedValue.rename(&1, fn ref ->
        if String.starts_with?(ref, prefix), do: nil, else: ref
      end)
    )
  end

  # Keeps the working copy that survives a parent-triggered update/2 in step
  # with the form, when there is one.
  defp sync_local_test(socket, test) do
    if socket.assigns[:local_test], do: assign(socket, :local_test, test), else: socket
  end

  # A viewer who lost the permission while the editor was open: the form
  # holds the stored values (it was loaded for a viewer who might see them),
  # so it is closed rather than left to render them under another rule.
  defp refuse_reveal(%{assigns: %{masking: %{permitted: true}}} = socket) do
    send(self(), {:test_canceled})

    push_event(socket, "notification", %{
      type: "error",
      message: "You may no longer see masked values in this tenant, so the editor was closed"
    })
  end

  defp refuse_reveal(socket) do
    push_event(socket, "notification", %{
      type: "error",
      message: "You are not allowed to see masked values in this tenant"
    })
  end

  @body_field_names Enum.map(@body_fields, &Atom.to_string/1)

  defp parse_ref("response_header:" <> key), do: {:response_header, key}
  defp parse_ref("condition:" <> key), do: {:condition, key}
  defp parse_ref("request_header:" <> name), do: {:request_header, name}
  defp parse_ref("query_param:" <> name), do: {:query_param, name}

  defp parse_ref("body:" <> field) when field in @body_field_names,
    do: {:body, String.to_existing_atom(field)}

  defp parse_ref("body:response_body_file"), do: {:body, :response_body_file}

  defp parse_ref("assertion:" <> rest) do
    case Regex.run(~r/^(.*):(\d+)$/s, rest) do
      [_, path, index] -> {:assertion, path, String.to_integer(index)}
      _ -> :unknown
    end
  end

  defp parse_ref(_ref), do: :unknown

  defp row_value(test, {:response_header, key}),
    do: get_in(Map.get(test, :response_headers) || %{}, [key, "value"])

  defp row_value(test, {:condition, key}),
    do: get_in(Map.get(test, :conditions) || %{}, [key, "value"])

  defp row_value(test, {:request_header, name}),
    do: Map.get(Map.get(test, :request_headers) || %{}, name)

  defp row_value(test, {:query_param, name}),
    do: Map.get(Map.get(test, :query_params) || %{}, name)

  defp row_value(test, {:assertion, path, index}) do
    case assertion_at(test, path, index) do
      %{} = assertion -> Map.get(assertion, "value")
      _ -> nil
    end
  end

  # A row that is not there (removed since the page was rendered) is left
  # alone rather than created.
  defp put_row_value(test, {:response_header, key}, value),
    do: put_nested_value(test, :response_headers, key, value)

  defp put_row_value(test, {:condition, key}, value),
    do: put_nested_value(test, :conditions, key, value)

  defp put_row_value(test, {:request_header, name}, value),
    do: put_map_value(test, :request_headers, name, value)

  defp put_row_value(test, {:query_param, name}, value),
    do: put_map_value(test, :query_params, name, value)

  defp put_row_value(test, {:assertion, path, index}, value) do
    case assertion_at(test, path, index) do
      %{} = assertion ->
        assertions = get_assertions_for_path(test, path)
        local_path = strip_request_prefix(path)
        group = get_in_path(assertions, local_path)

        updated_list =
          group
          |> Map.get("assertions", [])
          |> List.replace_at(index, Map.put(assertion, "value", value))

        updated = put_in_path(assertions, local_path, Map.put(group, "assertions", updated_list))
        put_assertions_for_path(test, path, updated)

      _ ->
        test
    end
  end

  defp put_row_value(test, _row, _value), do: test

  defp put_nested_value(test, field, key, value) do
    case Map.get(test, field) do
      %{^key => %{} = row} = rows ->
        Map.put(test, field, Map.put(rows, key, Map.put(row, "value", value)))

      _ ->
        test
    end
  end

  defp put_map_value(test, field, name, value) do
    case Map.get(test, field) do
      %{^name => _} = rows -> Map.put(test, field, Map.put(rows, name, value))
      _ -> test
    end
  end

  defp assertion_at(test, path, index) do
    test
    |> get_assertions_for_path(path)
    |> get_in_path(strip_request_prefix(path))
    |> case do
      %{} = group -> group |> Map.get("assertions", []) |> Enum.at(index)
      _ -> nil
    end
  end

  # What the form posted for the body fields, settled against what it was
  # showing:
  #
  #   * a locked body was never the viewer's to edit; its textarea holds the
  #     masked text, so what was posted for it is replaced by the body the
  #     form holds;
  #   * a masked body posted as it was shown is unchanged. The field is then
  #     not written, which keeps the stored body, unless the write names its
  #     own source for the stored values (a new test, a repopulated one):
  #     that one posts the masked text exactly as it was built, for the
  #     write to restore. Line endings are compared normalised: a browser
  #     posts a textarea's line breaks as CRLF.
  defp settle_body_params(test_params, socket) do
    masking = socket.assigns.masking
    body_masking = socket.assigns.body_masking
    own_source? = not is_nil(socket.assigns.masked_write_source)

    Enum.reduce(@body_fields, test_params, fn field, params ->
      name = Atom.to_string(field)
      shown = get_in(body_masking, [field, :shown])

      case {body_state(masking, body_masking, field), Map.fetch(params, name)} do
        {:locked, {:ok, _posted}} ->
          Map.put(params, name, Map.get(socket.assigns.test, field))

        {:masked, {:ok, posted}} ->
          cond do
            not same_text?(posted, shown) -> params
            own_source? -> Map.put(params, name, shown)
            true -> Map.delete(params, name)
          end

        _ ->
          params
      end
    end)
  end

  defp same_text?(a, b) when is_binary(a) and is_binary(b),
    do: normalize_newlines(a) == normalize_newlines(b)

  defp same_text?(_a, _b), do: false

  defp normalize_newlines(text), do: String.replace(text, "\r\n", "\n")

  # Helper functions for form field updates

  # Helper to update a field only if value is provided
  defp maybe_update_field(test, _key, nil), do: test
  defp maybe_update_field(test, key, value), do: Map.put(test, key, value)

  # A locked body's textarea holds the masked text while the working copy
  # holds the stored one, so what the form posts for it is not an edit.
  defp maybe_update_body(test, field, test_params, socket) do
    case body_state(socket.assigns.masking, socket.assigns.body_masking, field) do
      :locked -> test
      _ -> maybe_update_field(test, field, test_params[Atom.to_string(field)])
    end
  end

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
      |> Enum.map(&ConditionEditor.key_number/1)
      |> Enum.max(fn -> -1 end)

    next_num = max_num + 1
    if next_num == 0, do: "0", else: "item_#{next_num}"
  end

  defp build_condition_defaults(test, exchange_data) do
    host = get_host_from_test(test)
    path = get_path_from_description(test)
    port = Map.get(exchange_data, :port) || ""
    client_ip = Map.get(exchange_data, :client_ip) || ""

    %{
      url: build_url_from_test(test, host, path),
      host: host,
      path: path,
      method: get_method_from_test(test),
      protocol: guess_protocol_from_test(test),
      port: if(is_integer(port), do: Integer.to_string(port), else: port),
      client_ip: client_ip,
      proxy_user_id: Map.get(exchange_data, :proxy_user_id) || ""
    }
  end

  # A new condition's values from the test and its linked exchange, on top
  # of the shape `ConditionEditor.default_condition/2` gives it.
  defp prefill_condition(%{"type" => "url"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "pattern", defaults.url)

  defp prefill_condition(%{"type" => "path"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "pattern", defaults.path)

  defp prefill_condition(%{"type" => "method"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "value", defaults.method)

  defp prefill_condition(%{"type" => "protocol"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "value", defaults.protocol)

  defp prefill_condition(%{"type" => "port"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "value", defaults.port)

  defp prefill_condition(%{"type" => "client_ip"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "pattern", defaults.client_ip)

  defp prefill_condition(%{"type" => "proxy_user"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "value", defaults.proxy_user_id)

  defp prefill_condition(%{"type" => "request_body_json"} = condition, _defaults, exchange_data),
    do: condition |> Map.put("json_path", "$") |> auto_populate_json_condition(exchange_data)

  defp prefill_condition(%{"type" => "request_body_xml"} = condition, _defaults, exchange_data),
    do: condition |> Map.put("xpath", "/*") |> auto_populate_xml_condition(exchange_data)

  defp prefill_condition(condition, _defaults, _exchange_data), do: condition

  defp auto_populate_json_condition(base, exchange_data) do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_json_path_value(request_body, "$") do
      {:ok, extracted_value} when extracted_value != nil ->
        Map.put(base, "expected_value", populated(extracted_value))

      _ ->
        base
    end
  end

  defp auto_populate_xml_condition(base, exchange_data) do
    request_body = Map.get(exchange_data, :request_body, "")

    case extract_xpath_value(request_body, "/*") do
      {:ok, extracted_value} when extracted_value != nil ->
        Map.put(base, "expected_value", populated(extracted_value))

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

    name_key = assertion_name_key(assertion["type"])

    updated_assertion =
      assertion
      |> Map.put(name_key, header_name)
      |> Map.put("value", lookup_value)

    updated_assertions_list = List.replace_at(current_assertions, index, updated_assertion)
    updated_group = Map.put(group, "assertions", updated_assertions_list)
    updated_assertions = put_in_path(assertions, local_path, updated_group)
    put_assertions_for_path(test, path, updated_assertions)
  end

  defp lookup_header_value(%{"type" => "request_header"}, header_name, exchange_data) do
    populated(lookup_header_case_insensitive(exchange_data.request_headers, header_name))
  end

  defp lookup_header_value(%{"type" => "response_header"}, header_name, exchange_data) do
    populated(lookup_header_case_insensitive(exchange_data.response_headers, header_name))
  end

  defp lookup_header_value(%{"type" => "request_query"}, header_name, exchange_data) do
    populated(Map.get(exchange_data.query_params, header_name, ""))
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
    # Use actual response time from exchange (convert µs to ms for config), or default to 500ms
    default_value =
      if exchange_data.response_time_us, do: div(exchange_data.response_time_us, 1000), else: 500

    {"less_than", default_value}
  end

  defp get_defaults_for_type("response_status", exchange_data),
    do: {"equals", to_string(exchange_data.status_code || 200)}

  defp get_defaults_for_type("status_code", exchange_data),
    do: {"equals", to_string(exchange_data.status_code || 200)}

  defp get_defaults_for_type("response_header", _exchange_data), do: {"equals", ""}

  defp get_defaults_for_type("response_body", exchange_data),
    do: {"equals", populated(exchange_data.response_body || "")}

  defp get_defaults_for_type("request_header", _exchange_data), do: {"equals", ""}

  defp get_defaults_for_type("request_body", exchange_data),
    do: {"equals", populated(exchange_data.request_body || "")}

  defp get_defaults_for_type("request_method", exchange_data),
    do: {"equals", exchange_data.method || "GET"}

  defp get_defaults_for_type("request_query", _exchange_data), do: {"equals", ""}
  defp get_defaults_for_type(_, _exchange_data), do: {"equals", ""}

  # Map assertion type to the correct field name for the "name" parameter
  defp assertion_name_key("request_query"), do: "param_name"
  defp assertion_name_key(_), do: "header_name"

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
      "response_content_encoding",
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
      "response_time_us",
      "client_ip",
      "user_agent",
      "created_from_request_id",
      "labels",
      # The host field; nil is any host.
      "host_pattern",
      # Probe-only fields. The editor renders an input for each of these, and
      # the allow-list named none of them — so the operator's target, method
      # and timeout were dropped on every save. On a NEW probe that is fatal
      # rather than lossy: the resource refuses a probe with no `target_url`,
      # so creating one here reported "Failed to save test" and wrote nothing.
      "target_url",
      "target_method",
      "timeout_ms",
      # Rendered as a picker on every type, and dropped the same way.
      "environment_id",
      # Set when the test is seeded from a recorded exchange. Every staleness
      # and drift check reads the snapshot, so a test created here without one
      # is invisible to all of them.
      "source_exchange_snapshot",
      "source_exchange_snapshot_at"
    ]

    filtered_params =
      final_params
      |> Map.take(accepted_fields)
      |> drop_blank_body_replacement(test)

    # Conditions and assertions are posted from the working copy, and for a
    # viewer who is shown them masked that copy holds the token. It is sent
    # as it is: the write restores it (`RestoreMaskedWrites`).
    case check_body_upload(socket) do
      {:ok, socket, :no_upload} ->
        persist_test(test, filtered_params, tenant_id, current_user, socket)

      {:ok, socket, :upload} ->
        persist_test_with_upload(test, filtered_params, tenant_id, current_user, socket)

      {:error, socket, message} ->
        {:noreply, assign(socket, :form_error, message)}
    end
  end

  # `consume_uploaded_entries/3` raises on an entry still in flight, so refuse
  # the save with a message instead of crashing the component. Entries the
  # client rejected (`valid?: false` — too large, too many) never upload and
  # would otherwise block EVERY save, body-related or not; they are dropped
  # here so an unrelated rename still goes through.
  defp check_body_upload(socket) do
    socket = drop_rejected_body_uploads(socket)

    case uploaded_entries(socket, :response_body_file) do
      {[], []} ->
        {:ok, socket, :no_upload}

      {[_entry], []} ->
        {:ok, socket, :upload}

      {_done, [_ | _]} ->
        {:error, socket,
         "The body file upload is still in progress — wait for it to finish before saving."}

      {_many, []} ->
        {:error, socket,
         "Only one body file can be uploaded at a time — remove the extra file before saving."}
    end
  end

  # Two kinds of rejection: a per-entry one (`valid?: false`, e.g. too large)
  # and a config-level one (`:too_many_files`), under which the client cancels
  # every pending entry locally without telling the server. Neither kind will
  # ever finish uploading, so both are dropped before the in-flight check.
  defp drop_rejected_body_uploads(socket) do
    upload = socket.assigns.uploads.response_body_file
    config_rejected? = upload_errors(upload) != []

    upload.entries
    |> Enum.filter(&(not &1.valid? or (config_rejected? and not &1.done?)))
    |> Enum.reduce(socket, fn entry, acc ->
      Logger.warning(
        "[TestEditor] dropping rejected body upload #{inspect(entry.client_name)}: " <>
          inspect(upload_errors(upload) ++ upload_errors(upload, entry))
      )

      cancel_upload(acc, :response_body_file, entry.ref)
    end)
  end

  # An uploaded body file wins over both the stored file and anything typed
  # into the replacement textarea: the bytes are copied into the tenant's mock
  # directory and the params are rewritten to point at the copy, with the
  # inline body columns cleared so no reader prefers a stale inline value.
  #
  # The Ash write happens INSIDE the consume callback. Returning `{:ok, _}`
  # makes LiveView delete its temp file and drop the entry, so that is only
  # done once the row is written; any failure answers `{:postpone, _}`, which
  # keeps the entry (and LiveView's temp file) for a retry without re-picking
  # and deletes our half-made copy. Closing the editor cancels the component's
  # uploads, so a never-retried entry cleans itself up — nothing is parked on
  # disk outside a saved row.
  defp persist_test_with_upload(test, params, tenant_id, current_user, socket) do
    consumed =
      consume_uploaded_entries(socket, :response_body_file, fn %{path: tmp_path}, entry ->
        case Testing.Test.import_response_body_file(tmp_path, tenant_id) do
          {:ok, stored} ->
            params = Map.merge(params, uploaded_body_params(stored, entry, test))

            case write_test(test, params, tenant_id, current_user, write_context(socket)) do
              {:ok, saved} ->
                {:ok, {:ok, saved}}

              {:error, error} ->
                remove_unsaved_body_file(stored.path)
                {:postpone, {:error, error}}
            end

          {:error, reason} ->
            {:postpone, {:error, {:import_failed, reason}}}
        end
      end)

    case consumed do
      [result] ->
        finish_save(result, test, socket)

      # `[]` when the entry's upload channel is gone (it is skipped rather
      # than consumed); anything else is a shape we did not plan for.
      other ->
        Logger.error("[TestEditor] unexpected body upload consume result: #{inspect(other)}")

        {:noreply,
         assign(
           socket,
           :form_error,
           "The uploaded body file could not be read — please pick it again."
         )}
    end
  end

  defp uploaded_body_params(%{path: path, size: size}, entry, test) do
    %{
      "response_body_file_path" => path,
      "response_body_size" => size,
      "response_storage_type" => "file",
      "response_is_truncated" => false,
      "response_text_body" => nil,
      "response_binary_body" => nil
    }
    |> maybe_put_uploaded_content_type(entry, test)
  end

  # A copy that never made it into a row is ours to delete — the resource's
  # reclaim hook only ever sees paths that were actually saved.
  defp remove_unsaved_body_file(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[TestEditor] failed to remove unsaved body upload #{path}: #{inspect(reason)}"
        )
    end
  end

  # The browser derives `client_type` from the file extension, so it is only
  # a guess: a `.bin` yields octet-stream, and a `.txt` holding JSON yields
  # text/plain — which would flip the staleness checker's body-kind gate and
  # diverge from the Content-Type header the mock actually serves. Use it
  # only to fill in a mock that has no content type at all.
  defp maybe_put_uploaded_content_type(params, %{client_type: type}, test)
       when is_binary(type) and type != "" and type != "application/octet-stream" do
    case Map.get(test, :response_content_type) do
      existing when is_binary(existing) and existing != "" -> params
      _ -> Map.put(params, "response_content_type", type)
    end
  end

  defp maybe_put_uploaded_content_type(params, _entry, _test), do: params

  defp persist_test(test, filtered_params, tenant_id, current_user, socket) do
    test
    |> write_test(filtered_params, tenant_id, current_user, write_context(socket))
    |> finish_save(test, socket)
  end

  # Where the write finds the stored values when the record does not hold
  # them: see `stored_values/2`.
  defp write_context(socket) do
    case socket.assigns.masked_write_source do
      nil -> %{}
      source -> %{masked_write_source: source}
    end
  end

  defp write_test(test, filtered_params, tenant_id, current_user, context) do
    # Add tenant_id only for create, not for update
    final_params_with_tenant =
      if Map.get(test, :id) do
        # For update, don't include tenant_id
        filtered_params
      else
        # For create, include tenant_id and everything the seed knows that this
        # form has no input for.
        test
        |> carried_create_attrs()
        |> put_stored_carried(context)
        |> Map.merge(filtered_params)
        |> Map.put("tenant_id", tenant_id)
        |> Map.put_new("status_code", 200)
        |> Map.put_new("response_delay_ms", 0)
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

    if Map.get(test, :id) do
      Logger.info("[TestEditor.save] Updating existing test with id: #{test.id}")

      # CRITICAL: We must reload the test fresh from the database before updating.
      # The `test` in socket.assigns has been modified in memory (e.g., assertions, request_headers).
      # When we pass the modified test to Ash.update, Ash compares the params to the struct's
      # current values, not the database values. Since our params equal the modified struct's
      # values, Ash doesn't see any changes to apply.
      # By reloading from DB, Ash will correctly detect that the params differ from DB values.
      case Ash.get(Testing.Test, test.id, tenant: tenant_id, actor: current_user) do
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
            authorize?: true,
            context: context
          )

        {:error, error} ->
          Logger.error("[TestEditor.save] Failed to reload test: #{inspect(error)}")
          {:error, error}
      end
    else
      Ash.create(Testing.Test, final_params_with_tenant,
        actor: current_user,
        tenant: tenant_id,
        authorize?: true,
        context: context
      )
    end
  end

  # What the seed carries that no input on this form renders.
  #
  # A test seeded from a recorded exchange arrives here as the full
  # `TestFromExchange.params/4` map, but the save is built from the form plus a
  # handful of fields the save handler injects. Everything else would be
  # dropped on the create, and the result would be a materially different test
  # from the one the JSON:API action and the MCP tool build from the same
  # exchange: no link back to its source, no snapshot for the staleness and
  # drift checks to read, and a body left behind whenever the exchange stored
  # it on disk rather than inline.
  #
  # `Map.merge/2` puts these UNDER the form params, so anything the operator
  # can actually see and edit still wins. `drop_blank_body_replacement/2` has
  # already removed a blank body that would otherwise overwrite a file-backed
  # one.
  @carried_on_create [
    :created_from_request_id,
    # Only `mock_response_section/1` renders these two; a spy or probe seeded
    # from an exchange must still keep the recorded status.
    :status_code,
    :response_delay_ms,
    :source_exchange_snapshot,
    :source_exchange_snapshot_at,
    :client_ip,
    :user_agent,
    :response_time_us,
    :request_binary_body,
    :request_body_file_path,
    :request_content_type,
    :request_body_size,
    :request_storage_type,
    :request_is_truncated,
    :response_binary_body,
    :response_body_file_path,
    :response_content_type,
    :response_body_size,
    :response_storage_type,
    :response_is_truncated,
    # Only `mock_response_section/1` renders a response body, and only the probe
    # form a request body, so for every other type the form posts neither and
    # the recorded one would be lost. A spy's is its diff reference.
    :request_text_body,
    :response_text_body
  ]

  # What is carried is what the form has no input for, so nothing of it was
  # shown or edited: for a viewer whose working copy holds the masked form
  # of a field, the stored one is carried in its place.
  @carried_stored [:request_text_body, :response_text_body, :source_exchange_snapshot]

  defp put_stored_carried(carried, %{masked_write_source: %{} = source}) do
    Enum.reduce(@carried_stored, carried, fn field, acc ->
      case Map.get(source, field) do
        nil -> acc
        stored -> Map.put(acc, Atom.to_string(field), stored)
      end
    end)
  end

  defp put_stored_carried(carried, _context), do: carried

  defp carried_create_attrs(test) do
    @carried_on_create
    |> Enum.reduce(%{}, fn key, acc ->
      case Map.get(test, key) do
        nil -> acc
        value -> Map.put(acc, Atom.to_string(key), value)
      end
    end)
  end

  # Updating is governed by the resource policy alone; only a create is
  # checked here.
  defp create_access(%{id: id}, _socket) when not is_nil(id), do: :granted

  defp create_access(_test, socket),
    do: TestWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id)

  defp save(test, test_params, socket) do
    test_params = settle_body_params(test_params, socket)
    Logger.info("[TestEditor.save] socket.assigns.test.assertions: #{inspect(test.assertions)}")
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    # Validate response headers before saving. Only a mock's are the editor's to
    # judge: a reserved name on a spy is recorded reference data, not something
    # the operator typed, and refusing the save over one would make a seeded spy
    # unsavable.
    case validate_response_headers(test.response_headers, test) do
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
        response_headers = convert_headers_to_flat_map(test.response_headers, test)

        # Get request_headers and query_params from socket.assigns.test (for request tests)
        request_headers = test.request_headers || %{}
        query_params = test.query_params || %{}

        # Get labels from socket.assigns.test (managed by label editor events)
        labels = test.labels || %{}

        # Prepare final params
        final_params =
          test_params
          |> Map.put("conditions", conditions)
          |> Map.put("assertions", assertions)
          |> Map.put("response_headers", response_headers)
          |> Map.put("request_headers", request_headers)
          |> Map.put("query_params", query_params)
          |> Map.put("labels", labels)
          |> prepare_test_params()

        Logger.info(
          "[TestEditor.save] final_params.assertions: #{inspect(final_params["assertions"], pretty: true)}"
        )

        perform_save(test, final_params, test_params, tenant_id, current_user, socket)
    end
  end

  defp finish_save(result, test, socket) do
    case result do
      {:ok, saved_test} ->
        Logger.info(
          "[TestEditor.save] SUCCESS! Saved test.assertions: #{inspect(saved_test.assertions, pretty: true)}"
        )

        Logger.info(
          "[TestEditor.save] SUCCESS! Saved test.request_headers: #{inspect(saved_test.request_headers, pretty: true)}"
        )

        # The saved record travels with the message so the toast can link to the
        # test it is talking about — the save navigates away, and a message
        # naming a test with no way to reach it leaves the operator hunting for
        # it in the list.
        send(
          self(),
          {:test_saved, if(Map.get(test, :id), do: :updated, else: :created), saved_test}
        )

        {:noreply, socket}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "[TestEditor] Save refused by policy for user " <>
            "#{inspect(socket.assigns.current_user && socket.assigns.current_user.id)} in " <>
            "tenant #{inspect(socket.assigns.tenant_id)}: #{inspect(error)}"
        )

        action = if Map.get(test, :id), do: "change this test", else: "create tests"

        {:noreply, assign(socket, :form_error, TestWriteAccess.refusal_message(:denied, action))}

      {:error, error} ->
        Logger.error("[TestEditor] Failed to save test: #{inspect(error)}")
        field_errors = save_field_errors(error)

        {:noreply,
         socket
         |> assign(:field_errors, field_errors)
         |> assign(:form_error, save_error_summary(error, field_errors))}
    end
  end

  # The errors of a refused save that belong to one field, as the messages
  # to show beside it: `%{field => [message]}`.
  defp save_field_errors(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.filter(&(is_map(&1) and is_atom(Map.get(&1, :field)) and Map.get(&1, :field)))
    |> Enum.group_by(& &1.field, &field_error_message/1)
  end

  defp save_field_errors(_error), do: %{}

  defp save_error_summary(_error, field_errors) when map_size(field_errors) > 0 do
    "The test was not saved. " <>
      Enum.map_join(field_errors, " ", fn {field, messages} ->
        "#{field_label(field)}: #{Enum.join(messages, " ")}"
      end)
  end

  defp save_error_summary(%Ash.Error.Invalid{} = error, _field_errors),
    do: "The test was not saved: #{ErrorMessage.human(error)}"

  defp save_error_summary(_error, _field_errors), do: "Failed to save test"

  # A write refused over a masked value is worded for the viewer who cannot
  # see what the token stands for.
  defp field_error_message(%{field: field} = error) do
    vars = Map.get(error, :vars) || []

    case is_list(vars) && Keyword.get(vars, :masked_write) do
      :text_edited ->
        "#{masked_text_subject(field)} masked parts (shown as #{DataMasker.mask_value()}) " <>
          "that you cannot see, and the text around them was changed. Save it exactly as " <>
          "it was shown to keep what is stored, or replace all of it with new text that " <>
          "has no masked parts."

      :no_stored_value ->
        "#{Keyword.get(vars, :key)} is set to #{DataMasker.mask_value()}, which stands for " <>
          "a stored value, but nothing is stored for it. Enter the value it should have, " <>
          "or remove it."

      _ ->
        ErrorMessage.field_message(error)
    end
  end

  defp masked_text_subject(field) when field in [:conditions, :assertions],
    do: "A text in the #{field |> field_label() |> String.downcase()} has"

  defp masked_text_subject(:target_url), do: "The target URL has"
  defp masked_text_subject(_field), do: "This body has"

  defp field_label(:response_headers), do: "Response headers"
  defp field_label(:response_text_body), do: "Response body"
  defp field_label(:request_headers), do: "Request headers"
  defp field_label(:query_params), do: "Query parameters"
  defp field_label(:request_text_body), do: "Request body"
  defp field_label(:target_url), do: "Target URL"
  defp field_label(:conditions), do: "Match conditions"
  defp field_label(:assertions), do: "Assertions"

  defp field_label(field),
    do: field |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()

  # Helper functions

  defp upload_error_to_string(:too_large),
    do:
      "File is too large (max #{ReactiveProxyWeb.CoreComponents.format_bytes(@max_body_upload_bytes)})"

  defp upload_error_to_string(:too_many_files), do: "Only one file at a time"
  defp upload_error_to_string(:external_client_failure), do: "The upload failed in the browser"
  defp upload_error_to_string(err), do: inspect(err)

  # nil falls into this guard too (nil is not a map)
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
        if(body_rules["ignore_whitespace"] == true, do: 1, else: 0) +
        length(Map.get(body_rules, "ignored_field_patterns", [])) +
        length(Map.get(body_rules, "ignored_xml_element_patterns", [])) +
        length(Map.get(body_rules, "ignored_text_line_patterns", []))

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

  # The types the "Add condition..." picker offers: `ConditionEditor`'s,
  # with headers stored as "header", the spelling `TestMasking` reads.
  defp condition_types, do: ConditionEditor.match_types(header_type: "header")

  # What the match conditions say about the request body: `:none` without an
  # enabled body condition, `:body_only` when the enabled conditions are all
  # body conditions (a save the Test resource refuses), `:with_others`
  # otherwise.
  defp body_condition_state(conditions) do
    {body, others} =
      conditions
      |> ConditionEvaluator.enabled_conditions()
      |> Enum.split_with(&(Map.get(&1, "type") in ConditionEvaluator.body_condition_types()))

    cond do
      body == [] -> :none
      others == [] -> :body_only
      true -> :with_others
    end
  end

  @doc """
  The one note under the match conditions of a test with an enabled body
  condition: that the condition is inactive while the tenant has body
  matching off, or what evaluating it costs while it is on. Renders nothing
  without an enabled body condition.
  """
  attr :conditions, :any, required: true
  attr :enabled, :boolean, required: true
  attr :max_bytes, :integer, required: true
  attr :tenant_id, :string, required: true

  def body_matching_note(assigns) do
    assigns = assign(assigns, :state, body_condition_state(assigns.conditions))

    ~H"""
    <div
      :if={@state != :none and not @enabled}
      id="body-matching-off-note"
      role="alert"
      class="mt-3 p-3 bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-300 dark:border-yellow-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon
            name="hero-exclamation-triangle"
            class="h-5 w-5 text-yellow-600 dark:text-yellow-400"
          />
        </div>
        <div class="ml-3 text-xs text-yellow-800 dark:text-yellow-300 space-y-1">
          <p class="font-medium">
            Body matching is off for this tenant, so this condition never matches and the test never matches.
            <.help_link topic={:body_conditions} />
          </p>
          <p>
            Turn on
            <.link
              id="body-matching-settings-link"
              navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
              class="font-medium underline"
            >
              Allow body matching
            </.link>
            in the tenant's Proxy Settings to use body conditions.
          </p>
          <p :if={@state == :body_only} id="body-matching-needs-other-condition">
            A body condition also needs at least one other condition (method, host, path, header or query); a test with only body conditions cannot be saved.
          </p>
        </div>
      </div>
    </div>
    <div
      :if={@state != :none and @enabled}
      id="body-matching-cost-note"
      class="mt-3 p-3 bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-md"
    >
      <div class="flex">
        <div class="flex-shrink-0">
          <.icon name="hero-information-circle" class="h-5 w-5 text-blue-600 dark:text-blue-400" />
        </div>
        <div class="ml-3 text-xs text-blue-800 dark:text-blue-200 space-y-1">
          <p>
            To evaluate a body condition the proxy holds the request body in memory, up to the tenant's body matching cap ({format_integer(
              @max_bytes
            )} bytes), and the upstream does not see the request until the client has finished sending it.
          </p>
          <p>
            This happens for every request that matches the test's other conditions, so keep those narrow. A body larger than the cap is not matched: the request is forwarded, and this test does not match it.
            <.help_link topic={:body_conditions} />
          </p>
          <p :if={@state == :body_only} id="body-matching-needs-other-condition">
            A body condition needs at least one other condition (method, host, path, header or query); a test with only body conditions cannot be saved.
          </p>
        </div>
      </div>
    </div>
    """
  end

  # Removed unused function map_to_list/1

  # Removed unused function atomize_keys/1

  # Helper functions for smart condition defaults

  defp get_host_from_test(test) do
    # Try to get host from request headers (only exists for probe tests)
    headers = Map.get(test, :request_headers) || %{}
    host = headers["host"] || headers["Host"] || ""

    # If host includes port, keep it for now (user can edit)
    host
  end

  defp get_path_from_description(test) do
    # Try to extract path from name like "Test from GET https://example.com/api/users"
    name = Map.get(test, :name) || ""
    description = Map.get(test, :description) || ""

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
    name = Map.get(test, :name) || ""
    description = Map.get(test, :description) || ""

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
    description = Map.get(test, :description) || ""

    cond do
      String.contains?(description, "https://") -> "https"
      String.contains?(description, "http://") -> "http"
      # Default to https
      true -> "https"
    end
  end

  defp get_method_from_test(test) do
    # Try to find method condition in the conditions map
    conditions = Map.get(test, :conditions) || %{}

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
    |> normalize_environment_id()
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("priority", 100, &to_integer(&1, 100))
    # Status code and delay are only in the form for a mock. Inserting a
    # default here would overwrite a spy's recorded status (which the
    # staleness differ compares against) and any seed on create; a missing
    # key is left missing and defaulted only for a brand-new test.
    |> update_present("status_code", &to_integer(&1, 200))
    |> update_present("response_delay_ms", &to_integer(&1, 0))
    |> update_present("host_pattern", &blank_to_nil/1)
    |> normalize_content_encoding()
    |> decode_json_fields()
  end

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank_to_nil(value), do: value

  defp blank_host?(value), do: is_nil(value) or String.trim(to_string(value)) == ""

  defp update_present(params, key, fun) do
    if Map.has_key?(params, key), do: Map.update!(params, key, fun), else: params
  end

  # "Not compressed" posts an empty string, which the resource's regex
  # constraint refuses; only nil clears the field. Rewritten only when the
  # picker was rendered, for the same reason as `normalize_environment_id/1`.
  defp normalize_content_encoding(params) do
    case Map.fetch(params, "response_content_encoding") do
      {:ok, value} ->
        Map.put(
          params,
          "response_content_encoding",
          if(String.trim(to_string(value)) == "", do: nil, else: value)
        )

      :error ->
        params
    end
  end

  # "No environment" posts an empty string, which is not a null foreign key.
  # Only rewritten when the picker was actually rendered: inserting the key
  # unconditionally would clear the environment of every test saved from a form
  # that does not show it.
  defp normalize_environment_id(params) do
    case Map.fetch(params, "environment_id") do
      {:ok, value} ->
        Map.put(
          params,
          "environment_id",
          if(String.trim(to_string(value)) == "", do: nil, else: value)
        )

      :error ->
        params
    end
  end

  # A cleared number input arrives as "" — that is a legitimate way to say
  # "use the default", so fall back to it instead of letting
  # String.to_integer/1 take the LiveView down.
  defp to_integer(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> number
      _ -> default
    end
  end

  defp to_integer(value, _default) when is_integer(value), do: value
  defp to_integer(_value, default), do: default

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

  # ============================================================================
  # Function Components for Template Sections
  # ============================================================================

  @doc """
  Renders the Request Assertions column - shown for mocks and spies.

  For mocks it is the third column (after Mock Response); for spies it is
  ordered before Response Assertions since the request side is what a spy
  primarily validates.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :exchange_data, :map, required: true
  attr :tenant_id, :any, default: nil
  attr :masking, :map, default: nil
  attr :errors, :list, default: []

  def request_assertions_column(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
    <div
      :if={to_string(Map.get(@test, :type)) in ["mock", "spy"]}
      class={[
        "w-full xl:flex-1 xl:min-w-[300px] space-y-4 self-start",
        to_string(Map.get(@test, :type)) == "spy" && "order-1"
      ]}
    >
      <h3 class="xl:hidden text-lg font-bold text-gray-900 dark:text-white">
        Request Assertions
      </h3>
      <div>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Define validation criteria for this test with AND/OR logic and nested groups
        </p>
      </div>

      <div>
        <ReactiveProxyWeb.Components.AssertionBuilder.assertion_builder
          assertions={ensure_request_assertions_structure(@test)}
          target={@myself}
          path="probe"
          exchange_data={@exchange_data}
          masking={@masking}
          assertion_types={[
            {"Request Header", "request_header"},
            {"Request Body", "request_body"},
            {"Request Method", "request_method"},
            {"Request Query Param", "request_query"}
          ]}
        />
        <.field_errors
          :if={to_string(Map.get(@test, :type)) == "mock"}
          id="request-assertions-errors"
          errors={@errors}
        />
      </div>

      <p class="text-xs text-gray-500 dark:text-gray-300">
        {if to_string(Map.get(@test, :type)) == "spy",
          do: "Validate incoming requests and record failures. The request is forwarded either way.",
          else: "Validate incoming requests and record failures. Mock response is always returned."}
      </p>
    </div>
    """
  end

  @doc """
  Renders the Assertions section - for spy, assert, and probe tests.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :exchange_data, :map, required: true
  attr :tenant_id, :any, default: nil
  attr :masking, :map, default: nil
  attr :errors, :list, default: []

  def response_assertions_section(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
    <div
      :if={to_string(Map.get(@test, :type)) in ["assert", "spy", "probe"]}
      class="space-y-4"
    >
      <ReactiveProxyWeb.Components.AssertionBuilder.assertion_builder
        assertions={ensure_assertions_structure(@test)}
        target={@myself}
        exchange_data={@exchange_data}
        masking={@masking}
      />
      <.field_errors id="assertions-errors" errors={@errors} />
    </div>
    """
  end

  # Value/label pairs for the "Serve compressed as" picker. The codings come
  # from the one serve-time list `Test.response_content_encoding`'s constraint
  # is built from, so the picker cannot offer a value the attribute refuses.
  # "" posts "Not compressed" and is mapped to nil before the params reach Ash.
  @serve_compressed_options [{"", "Not compressed"}] ++
                              Enum.map(Compression.serve_time_encodings(), &{&1, &1}) ++
                              [{"negotiate", "Negotiate with client"}]

  @doc """
  Renders the Mock Response section - status code, headers, and body.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :body_file, :map, default: nil
  attr :uploads, :map, required: true
  attr :tenant_id, :any, required: true
  attr :masking, :map, default: nil
  attr :body_masking, :map, default: nil
  attr :field_errors, :map, default: %{}

  def mock_response_section(assigns) do
    assigns =
      assigns
      |> assign(:content_encoding_options, @serve_compressed_options)
      |> assign_masking_default()
      |> assign_body(:response_text_body)

    ~H"""
    <div
      :if={to_string(Map.get(@test, :type)) == "mock"}
      class="space-y-4"
    >
      <div class="grid grid-cols-1 sm:grid-cols-3 gap-4">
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

        <div>
          <label
            for="test_response_content_encoding"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Serve compressed as
          </label>
          <select
            id="test_response_content_encoding"
            name="test[response_content_encoding]"
            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
          >
            <option
              :for={{value, label} <- @content_encoding_options}
              value={value}
              selected={to_string(Map.get(@test, :response_content_encoding)) == value}
            >
              {label}
            </option>
          </select>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            A named coding is re-compressed at serve time when the client's Accept-Encoding
            accepts it; Negotiate picks the client's preferred coding. Prefilled with what
            the origin used.
          </p>
        </div>
      </div>

      <.response_headers_section
        test={@test}
        myself={@myself}
        tenant_id={@tenant_id}
        masking={@masking}
        errors={Map.get(@field_errors, :response_headers, [])}
      />

      <div :if={@body_file}>
        <div class="flex items-center justify-between mb-1">
          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
            Response Body
          </label>
          <div class="flex items-center gap-2">
            <a
              :if={Map.get(@test, :id) && is_nil(@body_file.error)}
              href={~p"/tests/#{Map.get(@test, :id)}/response-body"}
              download
              class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
              title="Download the whole stored body"
            >
              <.icon name="hero-arrow-down-tray" class="w-3 h-3 inline mr-1" /> Download
            </a>
            <span class="text-xs px-2 py-0.5 rounded bg-blue-50 dark:bg-blue-900/30 text-blue-700 dark:text-blue-300">
              Stored as file
            </span>
          </div>
        </div>

        <div class="border border-gray-300 dark:border-gray-600 rounded-md overflow-hidden">
          <div class="px-3 py-2 bg-gray-50 dark:bg-gray-700/50 border-b border-gray-200 dark:border-gray-600">
            <div class="font-mono text-xs break-all text-gray-700 dark:text-gray-300">
              {@body_file.name}
            </div>
            <div class="mt-0.5 text-xs text-gray-500 dark:text-gray-300">
              {ReactiveProxyWeb.CoreComponents.format_bytes(@body_file.size)} — streamed from disk,
              not held in the database
            </div>
          </div>

          <div
            :if={@body_file.error}
            class="px-3 py-2 text-xs text-red-600 dark:text-red-400"
          >
            {@body_file.error}
          </div>

          <div
            :if={@body_file.binary?}
            class="px-3 py-2 text-xs text-gray-500 dark:text-gray-300"
          >
            Binary content — no preview available. Use Download to inspect it.
          </div>

          <pre
            :if={is_nil(@body_file.error) and @body_file.preview}
            id="test_response_body_preview"
            class="px-3 py-2 m-0 font-mono text-xs max-h-72 overflow-auto whitespace-pre-wrap break-all text-gray-800 dark:text-gray-200"
          >{body_file_preview(@body_file, @masking)}</pre>

          <div
            :if={@body_file.truncated?}
            class="px-3 py-1.5 border-t border-gray-200 dark:border-gray-600 text-xs text-gray-500 dark:text-gray-300"
          >
            Preview only — first {ReactiveProxyWeb.CoreComponents.format_bytes(
              byte_size(@body_file.preview)
            )} of {ReactiveProxyWeb.CoreComponents.format_bytes(@body_file.size)}. The mock serves
            the whole file.
          </div>
        </div>

        <.masked_body_note
          :if={Map.get(@body_file, :masked?, false)}
          id="test_response_body_preview_masking"
          ref="body:response_body_file"
          state={body_file_state(@body_file, @masking)}
          myself={@myself}
        />

        <details class="mt-2">
          <summary class="text-xs text-blue-600 dark:text-blue-400 cursor-pointer hover:text-blue-800 dark:hover:text-blue-300">
            Replace body
          </summary>
          <textarea
            id="test_response_body_replacement"
            name="test[response_text_body]"
            class="mt-2 w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs h-48 overflow-y-auto resize-y"
            placeholder="Type a new response body to replace the stored file. Leave empty to keep it."
          ></textarea>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Leaving this empty keeps the stored file. Anything you type replaces it on save; a
            replacement over the inline threshold is written back out to a new file.
          </p>
        </details>

        <.response_body_upload
          upload={@uploads.response_body_file}
          myself={@myself}
        />
      </div>

      <div :if={is_nil(@body_file)}>
        <div class="flex items-center justify-between mb-1">
          <label
            for="test_response_body"
            class="block text-sm font-medium text-gray-700 dark:text-gray-300"
          >
            Response Body
          </label>
          <%!-- Reformatting rewrites the text around a masked part, which a
               viewer who is shown the body masked cannot save. --%>
          <button
            :if={@body_state in [:plain, :revealed]}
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
          readonly={@body_state == :locked}
          class={[
            "w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-xs h-96 overflow-y-auto resize-y",
            @body_state == :locked && "bg-gray-50 dark:bg-gray-800 cursor-not-allowed"
          ]}
          placeholder="Response body content, served exactly as stored."
          phx-hook="PrettifyJson"
        ><%= @body_text %></textarea>
        <.masked_body_note
          id="test_response_body_masking"
          ref="body:response_text_body"
          state={@body_state}
          show_hint={masked_hint?(@body_text)}
          myself={@myself}
        />
        <.field_errors
          id="test_response_body_errors"
          errors={Map.get(@field_errors, :response_text_body, [])}
        />

        <.response_body_upload
          upload={@uploads.response_body_file}
          myself={@myself}
        />
      </div>
    </div>
    """
  end

  # The state and text of one body field, for the section that renders it.
  defp assign_body(assigns, field) do
    body_masking =
      case assigns[:body_masking] do
        %{} = body_masking -> body_masking
        _ -> body_masking(assigns.test, assigns.masking.tenant_id)
      end

    test = masked_without_state(assigns, field, body_masking)

    assigns
    |> assign(:body_state, body_state(assigns.masking, body_masking, field))
    |> assign(:body_text, body_text(test, assigns.masking, body_masking, field))
  end

  # Rendered on its own, a section has no state saying how its test was
  # loaded, so its body is shown as a viewer who may not reveal is shown it.
  defp masked_without_state(%{body_masking: %{}} = assigns, _field, _body_masking),
    do: assigns.test

  defp masked_without_state(assigns, field, body_masking),
    do: Map.put(assigns.test, field, get_in(body_masking, [field, :shown]))

  defp body_file_state(_body_file, %{permitted: false}), do: :masked

  defp body_file_state(_body_file, masking) do
    if MapSet.member?(masking.open, "body:response_body_file"), do: :revealed, else: :locked
  end

  defp body_file_preview(body_file, masking) do
    case {body_file_state(body_file, masking), Map.get(body_file, :stored_preview)} do
      {:revealed, stored} when is_binary(stored) -> stored
      _ -> body_file.preview
    end
  end

  @doc """
  File picker that swaps the mock's response body for an uploaded file on
  save. Auto-uploads on selection; the entry is consumed in `perform_save/6`.
  """
  attr :upload, :map, required: true
  attr :myself, :any, required: true

  def response_body_upload(assigns) do
    ~H"""
    <div class="mt-2" phx-drop-target={@upload.ref}>
      <.live_file_input upload={@upload} class="hidden" />
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <label
          for={@upload.ref}
          class="inline-flex items-center text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded cursor-pointer transition-colors"
        >
          <.icon name="hero-arrow-up-tray" class="w-3 h-3 inline mr-1" /> Upload file as body
        </label>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          Replaces the response body on save, whatever its size. Max {ReactiveProxyWeb.CoreComponents.format_bytes(
            @upload.max_file_size
          )}.
        </span>
      </div>

      <div
        :for={entry <- @upload.entries}
        class="mt-2 flex items-center justify-between gap-3 bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-600 rounded-md px-3 py-2"
      >
        <div class="min-w-0 text-xs text-gray-700 dark:text-gray-300">
          <span class="font-mono break-all">{entry.client_name}</span>
          <span class="text-gray-500 dark:text-gray-300">
            ({ReactiveProxyWeb.CoreComponents.format_bytes(entry.client_size)})
          </span>
          <span :if={entry.done?} class="ml-1 text-green-600 dark:text-green-400">
            ready — replaces the body on save
          </span>
          <span :if={not entry.done? and entry.valid?} class="ml-1 text-gray-500">
            uploading {entry.progress}%
          </span>
          <p
            :for={err <- upload_errors(@upload, entry)}
            class="mt-1 text-red-600 dark:text-red-400"
          >
            {upload_error_to_string(err)}
          </p>
        </div>
        <button
          type="button"
          phx-click="cancel_body_upload"
          phx-value-ref={entry.ref}
          phx-target={@myself}
          class="text-red-500 hover:text-red-700 flex-shrink-0"
          title="Remove the selected file"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>

      <p :for={err <- upload_errors(@upload)} class="mt-1 text-xs text-red-600 dark:text-red-400">
        {upload_error_to_string(err)}
      </p>
    </div>
    """
  end

  @doc """
  Renders the response headers editing section for mocks.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :tenant_id, :any, required: true
  attr :masking, :map, default: nil
  attr :errors, :list, default: []

  def response_headers_section(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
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
          :for={
            %{key: key, header: header, sensitive?: sensitive?} = row <-
              header_rows(Map.get(@test, :response_headers, %{}), @masking, @tenant_id)
          }
          id={"response-header-#{key}"}
          class={[
            "p-2 rounded border transition-all duration-200",
            if(Map.get(header, "enabled", true),
              do: "bg-white dark:bg-gray-700 border-gray-300 dark:border-gray-600",
              else: "bg-gray-50 dark:bg-gray-800 border-gray-200 dark:border-gray-700 opacity-60"
            ),
            if(Map.get(header, "auto_managed", false),
              do: "border-l-4 border-l-yellow-400 dark:border-l-yellow-600"
            )
          ]}
        >
          <div class="flex items-center gap-2">
            <%= if Map.get(header, "auto_managed", false) do %>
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
              id={"response-header-name-#{key}"}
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

            <MaskedValue.masked_value
              :if={row.state == :masked}
              id={"response-header-value-#{key}"}
              ref={row.ref}
              masking={@masking}
              target={@myself}
              class="flex-[2]"
            />
            <div :if={row.state != :masked} class="flex-[2] relative">
              <input
                type={if sensitive?, do: "password", else: "text"}
                value={row.value}
                phx-blur="update_response_header"
                phx-value-key={key}
                phx-value-field="value"
                phx-target={@myself}
                placeholder={
                  if(row.state == :open and not @masking.permitted,
                    do: "Enter a new value (stored value hidden)",
                    else: "header value"
                  )
                }
                id={"response-header-value-#{key}"}
                class={[
                  "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                  (sensitive? or row.state == :open) &&
                    "pr-8 border-amber-400 dark:border-amber-500"
                ]}
              />
              <button
                :if={sensitive?}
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
              <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
                <MaskedValue.open_control
                  id={"response-header-value-#{key}"}
                  ref={row.ref}
                  masking={@masking}
                  target={@myself}
                />
              </div>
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
          <div class="text-sm text-gray-500 dark:text-gray-300 text-center py-4">
            No headers defined. Click "Add Header" to add one.
          </div>
        <% end %>
      </div>
      <.field_errors id="response-headers-errors" errors={@errors} />
    </div>
    """
  end

  # A function component of the editor rendered on its own (a test, a
  # preview) has no masking state; it gets the one of a viewer who may not
  # reveal, under which a masked value is not rendered.
  defp assign_masking_default(assigns) do
    case assigns[:masking] do
      %{} -> assigns
      _ -> assign(assigns, :masking, MaskedValue.default(assigns[:tenant_id]))
    end
  end

  @doc """
  The messages a refused save left for one field, beside that field.
  """
  attr :id, :string, required: true
  attr :errors, :list, default: []

  def field_errors(assigns) do
    ~H"""
    <div :if={@errors != []} id={@id} role="alert" class="mt-1 space-y-1">
      <p :for={message <- @errors} class="text-xs text-red-600 dark:text-red-400">
        <.icon name="hero-exclamation-circle" class="h-3 w-3 inline" />
        {message}
      </p>
    </div>
    """
  end

  @doc """
  The note under a body that holds masked parts, and the control that
  reveals them for a viewer who may.

  `state` is the body's (`:masked`, `:locked` or `:revealed`); nothing is
  rendered for a body that holds no masked part.
  """
  attr :id, :string, required: true
  attr :ref, :string, required: true
  attr :state, :atom, required: true
  attr :show_hint, :boolean, default: true
  attr :myself, :any, required: true

  def masked_body_note(assigns) do
    assigns =
      assigns
      |> assign(:token, DataMasker.mask_value())
      |> assign(:reveal_event, MaskedValue.reveal_event())
      |> assign(:hide_event, MaskedValue.hide_event())

    ~H"""
    <div
      :if={@state in [:locked, :revealed] or (@state == :masked and @show_hint)}
      id={@id}
      class="mt-1 flex flex-wrap items-start gap-2 text-xs text-gray-600 dark:text-gray-300"
    >
      <p :if={@state == :masked} class="flex-1 min-w-0">
        <.icon name="hero-eye-slash" class="w-3.5 h-3.5 inline" />
        Parts of this body are masked by the tenant's masking settings and shown as {@token}.
        Save it as it is to keep what is stored, or replace all of it. Text edited around a
        masked part cannot be saved.
      </p>
      <p :if={@state == :locked} class="flex-1 min-w-0">
        <.icon name="hero-eye-slash" class="w-3.5 h-3.5 inline" />
        Parts of this body are masked by the tenant's masking settings and shown as {@token}.
        Show the stored body to edit it.
      </p>
      <p :if={@state == :revealed} class="flex-1 min-w-0">
        The stored body is shown, including the parts the tenant's masking settings hide.
      </p>
      <button
        :if={@state == :locked}
        type="button"
        id={"#{@id}-reveal"}
        phx-click={@reveal_event}
        phx-value-row={@ref}
        phx-target={@myself}
        class="shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-md border border-gray-300 dark:border-gray-600 hover:bg-gray-100 dark:hover:bg-gray-700"
      >
        <.icon name="hero-eye" class="w-3.5 h-3.5" /> Show masked content
      </button>
      <button
        :if={@state == :revealed}
        type="button"
        id={"#{@id}-hide"}
        phx-click={@hide_event}
        phx-value-row={@ref}
        phx-target={@myself}
        class="shrink-0 inline-flex items-center gap-1 px-2 py-1 rounded-md border border-amber-300 dark:border-amber-700 bg-amber-50 dark:bg-amber-900/30 text-amber-800 dark:text-amber-200 hover:bg-amber-100 dark:hover:bg-amber-900/50"
      >
        <.icon name="hero-eye-slash" class="w-3.5 h-3.5" /> Hide masked content
      </button>
    </div>
    """
  end

  # ============================================================================
  # LEFT COLUMN FUNCTION COMPONENTS
  # ============================================================================

  @doc """
  Renders the basic fields section: Test ID, Linked Exchange, Environment, Name, Description.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :available_environments, :list, required: true
  attr :exchange_id_input, :string, default: ""

  def basic_fields_section(assigns) do
    ~H"""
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
            id={"copy-test-id-editor-#{@test.id}"}
            data-copy-text={@test.id}
            data-no-expand="true"
            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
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
          <span class="text-sm text-gray-600 dark:text-gray-300 font-mono flex-1 truncate">
            {Map.get(@test, :created_from_request_id)}
          </span>
          <%!-- Keyed on the exchange, not the test: a test seeded from an exchange
               but not yet saved carries a `created_from_request_id` and no `id`
               at all, and `@test.id` raised on it. --%>
          <button
            type="button"
            phx-hook="CopyContent"
            id={"copy-exchange-id-#{Map.get(@test, :created_from_request_id)}"}
            data-copy-text={Map.get(@test, :created_from_request_id)}
            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-300 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
            title="Copy exchange ID"
          >
            <.icon name="hero-clipboard-document" class="w-4 h-4" />
          </button>
        </div>
      <% else %>
        <p class="text-sm text-gray-500 dark:text-gray-300 mb-2">
          No exchange linked
        </p>
      <% end %>
      <div class="flex flex-col sm:flex-row gap-2">
        <%!-- In the test form, but submits `#test-linked-exchange-form`:
              Enter here links the id instead of saving the test. --%>
        <input
          type="text"
          id="exchange_id_input"
          form="test-linked-exchange-form"
          placeholder="Paste Exchange ID"
          value={@exchange_id_input}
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

    <%!-- Environment Selection --%>
    <div :if={ReactiveProxy.Licensing.feature_enabled?(:variables)}>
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
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        Select an environment to use its variables. Use
        <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-300">
          {"{{VARIABLE}}"}
        </code>
        syntax in a probe's URL, headers and body, and in conditions and assertions.
        Mock responses are served as stored.
      </p>
    </div>

    <%!-- Name Field --%>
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

    <%!-- Hidden type input --%>
    <input type="hidden" name="test[type]" value={to_string(Map.get(@test, :type, "mock"))} />

    <%!-- Description Field --%>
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
    """
  end

  @doc """
  Renders the priority field - not shown for probe tests.
  """
  attr :test, :map, required: true

  def priority_method_section(assigns) do
    ~H"""
    <div :if={to_string(Map.get(@test, :type)) != "probe"}>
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
        class="w-full max-w-xs px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        placeholder="100"
      />
    </div>
    """
  end

  @doc """
  Renders the host field (`Components.HostPatternField`) at the top of the
  Match Conditions section, where the pipeline editor has it too. "Any
  host" posts an empty `test[host_pattern]`, which saves as nil.

  A new test opens on "Specific hosts", as a new pipeline does: any host
  is checked on every request, so it is a choice, not the default. A
  saved test without a host opens on "Any host", which is what it matches.
  """
  attr :test, :map, required: true
  attr :host_mode, :atom, default: nil, doc: "`:any` or `:pattern` once chosen, else nil"
  attr :myself, :any, required: true
  attr :class, :any, default: nil

  def test_host_field(assigns) do
    value = Map.get(assigns.test, :host_pattern)

    saved? = not is_nil(Map.get(assigns.test, :id))

    any_host =
      case assigns.host_mode do
        :any -> true
        :pattern -> false
        nil when saved? -> blank_host?(value) or HostPatternField.any_host_pattern?(value)
        nil -> HostPatternField.any_host_pattern?(value)
      end

    assigns = assign(assigns, host_value: value, any_host: any_host)

    ~H"""
    <HostPatternField.field
      id_prefix="test-host"
      input_id="test_host_pattern"
      name="test[host_pattern]"
      value={@host_value}
      any_host={@any_host}
      any_value=""
      target={@myself}
      group_label="Hosts this test matches"
      any_note="Checked on every request to this tenant: its conditions are evaluated for every request, which can slow the proxy down. Use a specific host where you can."
      class={@class}
    />
    """
  end

  @doc """
  Renders the enabled checkbox.
  """
  attr :test, :map, required: true

  def enabled_checkbox(assigns) do
    ~H"""
    <div>
      <label class="inline-flex items-center">
        <%!-- An unchecked checkbox posts nothing, and `prepare_test_params/1`
             defaults a missing "enabled" to true — so without this companion,
             unchecking the box saved the test as enabled anyway and the
             operator's only way to disable a test silently did nothing. --%>
        <input type="hidden" name="test[enabled]" value="false" />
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
    """
  end

  @doc """
  Renders the labels editor for adding/removing key:value labels.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true

  def labels_editor(assigns) do
    labels = Map.get(assigns.test, :labels) || %{}
    sorted_labels = labels |> Enum.sort_by(fn {k, _v} -> k end)
    assigns = assign(assigns, :sorted_labels, sorted_labels)

    ~H"""
    <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
      <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">Labels</h3>

      <%= if @sorted_labels != [] do %>
        <div class="flex flex-wrap gap-1.5 mb-3">
          <%= for {key, value} <- @sorted_labels do %>
            <span class="inline-flex items-center gap-1 px-2 py-0.5 rounded-full text-xs font-medium bg-indigo-100 text-indigo-800 dark:bg-indigo-900/50 dark:text-indigo-300">
              <span class="font-semibold">{key}:</span>
              <span>{value}</span>
              <button
                type="button"
                phx-click="remove_label"
                phx-target={@myself}
                phx-value-key={key}
                class="ml-0.5 text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-200"
                title={"Remove label #{key}"}
              >
                <.icon name="hero-x-mark" class="w-3 h-3" />
              </button>
            </span>
          <% end %>
        </div>
      <% end %>

      <div class="flex gap-2" id="add-label-row" phx-hook="AddLabel" data-target={@myself}>
        <input
          type="text"
          data-role="key"
          placeholder="Key"
          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        />
        <input
          type="text"
          data-role="value"
          placeholder="Value"
          class="flex-1 px-2 py-1 text-sm border border-gray-300 rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
        />
        <button
          type="button"
          data-role="add"
          class="px-3 py-1 text-sm bg-blue-600 text-white rounded hover:bg-blue-700 transition-colors"
        >
          Add
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders the probe-specific request configuration section.
  Only shown for probe tests.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :available_variables, :list, required: true
  attr :tenant_id, :any, required: true
  attr :masking, :map, default: nil
  attr :body_masking, :map, default: nil
  attr :field_errors, :map, default: %{}

  def probe_request_config_section(assigns) do
    assigns =
      assigns
      |> assign_masking_default()
      |> assign_body(:request_text_body)

    ~H"""
    <%= if to_string(Map.get(@test, :type)) == "probe" do %>
      <div class="border-t border-gray-200 dark:border-gray-700 pt-4">
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">
          Request Configuration
        </h3>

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
            <.field_errors
              id="test_target_url_errors"
              errors={Map.get(@field_errors, :target_url, [])}
            />
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              Use
              <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-300">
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
          <.probe_request_headers
            test={@test}
            myself={@myself}
            tenant_id={@tenant_id}
            masking={@masking}
            errors={Map.get(@field_errors, :request_headers, [])}
          />

          <%!-- Query Parameters --%>
          <.probe_query_params
            test={@test}
            myself={@myself}
            tenant_id={@tenant_id}
            masking={@masking}
            errors={Map.get(@field_errors, :query_params, [])}
          />

          <%!-- Request Body --%>
          <div>
            <label
              for="test_request_body"
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Request Body
            </label>
            <textarea
              id="test_request_body"
              name="test[request_text_body]"
              rows="4"
              readonly={@body_state == :locked}
              class={[
                "w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm",
                has_variable?(@body_text) &&
                  "border-purple-400 dark:border-purple-500 bg-purple-50 dark:bg-purple-900/20",
                @body_state == :locked && "cursor-not-allowed"
              ]}
              placeholder="Request body content (optional). Use {{VARIABLE}} for substitution."
            ><%= @body_text %></textarea>
            <.masked_body_note
              id="test_request_body_masking"
              ref="body:request_text_body"
              state={@body_state}
              show_hint={masked_hint?(@body_text)}
              myself={@myself}
            />
            <.field_errors
              id="test_request_body_errors"
              errors={Map.get(@field_errors, :request_text_body, [])}
            />
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
              Variables like
              <code class="px-1 py-0.5 bg-gray-100 dark:bg-gray-700 rounded text-purple-600 dark:text-purple-300">
                {"{{API_KEY}}"}
              </code>
              will be replaced at execution time
            </p>
          </div>
        </div>
      </div>
    <% end %>
    """
  end

  @doc """
  Renders probe request headers section.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :tenant_id, :any, required: true
  attr :masking, :map, default: nil
  attr :errors, :list, default: []

  def probe_request_headers(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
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
          :for={
            %{name: name, sensitive?: sensitive?} = row <-
              named_rows(
                Map.get(@test, :request_headers, %{}),
                :header,
                "request_header",
                @masking,
                @tenant_id
              )
          }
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
          <MaskedValue.masked_value
            :if={row.state == :masked}
            id={"header-value-#{name}"}
            ref={row.ref}
            masking={@masking}
            target={@myself}
            class="flex-1"
          />
          <div :if={row.state != :masked} class="flex-1 relative">
            <input
              type={if sensitive?, do: "password", else: "text"}
              value={row.value}
              phx-blur="update_request_header_value"
              phx-value-name={name}
              phx-target={@myself}
              placeholder={
                if(row.state == :open and not @masking.permitted,
                  do: "Enter a new value (stored value hidden)",
                  else: "value"
                )
              }
              id={"header-value-#{name}"}
              class={[
                "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                (sensitive? or row.state == :open) && "pr-8 border-amber-400 dark:border-amber-500"
              ]}
            />
            <button
              :if={sensitive?}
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
            <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
              <MaskedValue.open_control
                id={"header-value-#{name}"}
                ref={row.ref}
                masking={@masking}
                target={@myself}
              />
            </div>
          </div>
          <button
            aria-label="Remove header"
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
          class="text-sm text-gray-500 dark:text-gray-300 italic"
        >
          No headers configured
        </div>
      </div>
      <.field_errors id="request-headers-errors" errors={@errors} />
    </div>
    """
  end

  @doc """
  Renders probe query parameters section.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :tenant_id, :any, required: true
  attr :masking, :map, default: nil
  attr :errors, :list, default: []

  def probe_query_params(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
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
          :for={
            %{name: name, sensitive?: sensitive?} = row <-
              named_rows(
                Map.get(@test, :query_params, %{}),
                :query,
                "query_param",
                @masking,
                @tenant_id
              )
          }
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
          <MaskedValue.masked_value
            :if={row.state == :masked}
            id={"query-param-value-#{name}"}
            ref={row.ref}
            masking={@masking}
            target={@myself}
            class="flex-1"
          />
          <div :if={row.state != :masked} class="flex-1 relative">
            <input
              type={if sensitive?, do: "password", else: "text"}
              value={row.value}
              phx-blur="update_request_query_param_value"
              phx-value-name={name}
              phx-target={@myself}
              placeholder={
                if(row.state == :open and not @masking.permitted,
                  do: "Enter a new value (stored value hidden)",
                  else: "value"
                )
              }
              id={"query-param-value-#{name}"}
              class={[
                "w-full px-2 py-1 text-sm border rounded focus:outline-none focus:ring-1 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white",
                (sensitive? or row.state == :open) && "pr-8 border-amber-400 dark:border-amber-500"
              ]}
            />
            <button
              :if={sensitive?}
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
            <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
              <MaskedValue.open_control
                id={"query-param-value-#{name}"}
                ref={row.ref}
                masking={@masking}
                target={@myself}
              />
            </div>
          </div>
          <button
            aria-label="Remove query parameter"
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
          class="text-sm text-gray-500 dark:text-gray-300 italic"
        >
          No query parameters configured
        </div>
      </div>
      <.field_errors id="query-params-errors" errors={@errors} />
    </div>
    """
  end

  defp exchange_not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp exchange_not_found?(_error), do: false
end
