defmodule AlterneraWeb.TestsLive.Editor do
  @moduledoc """
  The test editor: a mock's, spy's or probe's fields, conditions,
  response and assertions, in a Workbench tab
  (`AlterneraWeb.Workbench.TestEditorItem`). Its messages to its LiveView
  process are the host's to handle, which hands them to
  `AlterneraWeb.Live.Shared.TestEditorHost`.

  ## Editing together

  The editor is a participant of the test's editing session
  (`Alternera.Editing.Session`, kind `:test`): the session holds the
  working copy as an `Testing.TestDocument` in a draft row, so it
  survives a reload and is shared by everyone with the test open. The
  editor keeps its state for the page and changes it as it always has;
  after each event (`handle_event/3`, but for `@unsynced_events`) it sends
  the difference to the session (`TestsLive.EditorSync`,
  `Editing.TestDiff`), and rebuilds its state from another participant's
  operations. Without a session (a page not connected yet, a session that
  could not be reached) it edits and saves on its own, as before.

  What it compares is what the viewer is shown: for a viewer who may not
  see the tenant's masked values, the session's document masked the way
  the editor has always masked a stored test (`EditorSync.display_doc/2`).
  A value the viewer did not touch is never sent, so a mask token is only
  ever written where the viewer edited that field; the save passes
  `masked_write_source` on to `Testing.Changes.RestoreMaskedWrites`, which
  remains the last guard. *Changes in this draft* is masked the same way.

  Save keeps the editor open: a saved test's page holds the stored test
  (`{:test_saved, {:kept_open, test}}`), a created one opens again at its
  edit route (`{:test_saved, {:created_open, test}}`) in the test's own
  session. An uploaded body file is imported at Save and its fields
  become part of the draft before the save runs. *Save and close* (the
  page's close warning) sends the old `{:test_saved, action, test}`.

  The header (`#test-editing-presence`) shows everyone in the session; the
  `EditingFocus` hook on the form reports where this participant is
  (`data-editing-node` / `data-editing-field`: `"meta"` and a
  `TestDocument` field, a condition's editing id and `"condition"`, a
  response header row's id and `"header"`, `"request_headers"` /
  `"query_params"` and a name, `"labels"` and a key) and draws the
  others' pointers and carets (`#test-editing-cursors`). Field chips are drawn
  over the page; presence never moves it. Under the form, *Changes in
  this draft* and *Activity* (`PipelinesLive.EditingPanels`). These ids
  start with `test-editing-` where the pipeline editor's start with
  `editing-` (`id_prefix`, `EditingFeedback.collab/7`), so the two editors
  can be drawn at once, one in each of the Workbench's panes.

  A member who may not change tests (`read_only_access`) watches, and so
  does a second editor without the `:collaborative_editing` gate
  (`#test-editing-watching`, with *Start editing* once nobody else edits):
  `read_only` disables every field (`#test-editor-fields`) and the page
  hides Save (`{:test_editor_watching, read_only?}`). *Saved outside this
  editor* (`#test-editing-diverged`) offers *Take theirs* and *Overwrite*,
  each confirmed in the page; *Discard draft* sits on the draft note.

  Removing a diff ignore rule changes the draft, like any field: it is
  stored at Save.
  """
  use AlterneraWeb, :live_component

  import Alternera.Plugin.Editor.SuggestInput, only: [suggest_input: 1]
  import AlterneraWeb.Components.HttpMethodSelect, only: [http_method_select: 1]
  import AlterneraWeb.Components.VariableInput
  require Logger

  import AlterneraWeb.NotificationHelpers
  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.DataMasker
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionWatch
  alias Alternera.Editing.TestDiff
  alias Alternera.ErrorMessage
  alias Alternera.MaskingAccess
  alias Alternera.Matching
  alias Alternera.Matching.PathTemplate
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.PathParams
  alias Alternera.Plugin.Editor.HeaderSuggestions
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.Settings
  alias Alternera.StorageUsage
  alias Alternera.TenantFeatures
  alias Alternera.Testing
  alias Alternera.Testing.ConditionEvaluator
  alias Alternera.Testing.Environment
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.MockScriptStarter
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestDocument
  alias Alternera.Testing.TestExecutor
  alias Alternera.Testing.TestFromExchange
  alias Alternera.Testing.TestMasking
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestText
  alias Alternera.Testing.Variable
  alias Alternera.Testing.VariableSubstitutor
  alias AlterneraWeb.Components.ClientCondition
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.Components.DivergenceChoice
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.EnabledSwitch
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.EditingPostedFields
  alias AlterneraWeb.EditingTextMarks
  alias AlterneraWeb.Live.Shared.TestExecutionView
  alias AlterneraWeb.PipelinesLive.EditingPanels
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.Tests.BodyPathSuggestions
  alias AlterneraWeb.TestsLive.Editor.FlowMode
  alias AlterneraWeb.TestsLive.Editor.History
  alias AlterneraWeb.TestsLive.Editor.Tabs
  alias AlterneraWeb.TestsLive.Editor.TextMode
  alias AlterneraWeb.TestsLive.EditorSync
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.TextSuggestions
  alias AlterneraWeb.Workbench

  # What a read-only editor still answers: reads, the masked values' eye
  # (checked again on its own), where this participant is in the editing
  # session, *Start editing* (which checks for itself that it may), and
  # the response script's preview *Run again*, which runs the script dry and
  # keeps its result in this editor alone; the tabs, the layout, and the Text
  # layout's text as it opens.
  @read_only_events ~w(toggle_ignore_rules reveal_masked_value hide_masked_value
    editing_focus editing_blur editing_cursor editing_start_editing
    toggle_change_diff toggle_activity_all editing_mark_seen editing_mark_open
    script_preview_run test_tab test_executions_refresh test_executions_range test_executions_step
    test_executions_dates test_executions_page test_execution_open test_execution_pick
    test_executions_address
    test_history_pick test_history_compare test_history_page test_layout test_text_open select_node test_flow_close)

  # Events that change nothing the editing session holds: reads, buffers
  # that are not the test yet, and Save and the session's own buttons,
  # which talk to the session themselves.
  @unsynced_events @read_only_events ++
                     ~w(save set_exchange_id_input cancel_body_upload
                        editing_confirm_resolve editing_take_theirs editing_overwrite
                        editing_discard_ask editing_discard_cancel editing_discard
                        editing_discard_close test_text_suggest test_history_restore
                        test_touched)

  # The Activity panel keeps as many entries as the session's snapshot
  # carries.
  @activity_kept 50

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
    case Alternera.SafeXml.scan(body) do
      {:ok, xml_doc} -> query_xpath_value(xml_doc, xpath)
      {:error, reason} -> {:error, "XML parse error: #{inspect(reason)}"}
    end
  end

  defp extract_xpath_value(_, _), do: {:error, "No request body"}

  defp query_xpath_value(xml_doc, xpath) do
    case Alternera.SafeXml.xpath(xml_doc, xpath) do
      {:error, reason} ->
        {:error, "XPath not evaluated: #{inspect(reason)}"}

      {:ok, []} ->
        {:ok, nil}

      {:ok, [first_match | _]} ->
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
      query_string: preview_query_string(exchange_data),
      body: Map.get(exchange_data, :request_body, ""),
      client_ip: Map.get(exchange_data, :client_ip, ""),
      auth_info: %{client_id: Map.get(exchange_data, :client_id)}
    }

    # Use TestMatcher to evaluate with details
    TestMatcher.evaluate_condition_with_details(condition, request)
  end

  # The query string as recorded, which keeps its parameters' order for a
  # path `equals_with_query` or a url `equals`; rebuilt from the params when
  # the recorded one does not say the same (or there is none).
  defp preview_query_string(exchange_data) do
    params = Map.get(exchange_data, :query_params, %{})

    case Map.get(exchange_data, :query_string) do
      query when is_binary(query) and query != "" ->
        if URI.decode_query(query) == params, do: query, else: URI.encode_query(params)

      _ ->
        URI.encode_query(params)
    end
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

    socket
    |> assign(:local_test, updated_test)
    |> assign(:test, updated_test)
    |> update_condition_status(key, updated_condition, validation_error)
    |> keep_typed_value_open(field == "value", "condition:#{key}")
  end

  # Helper functions for update_condition event handler

  # Extract condition params from various event patterns
  defp extract_condition_params(params) do
    extract_client_params(params) ||
      extract_direct_params(params) ||
      extract_select_change_params(params) ||
      extract_target_params(params) ||
      {nil, nil, nil}
  end

  # The client select: a change event carries the input's own name and
  # value, so the select names itself after its condition.
  defp extract_client_params(%{"client_condition" => _} = params) do
    {key, value} = ClientCondition.changed(params)
    {key, "value", value}
  end

  defp extract_client_params(_), do: nil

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
  # The event handlers read the permission again; the update that has just
  # read it passes its scope.
  defp get_exchange_data(test, tenant_id, current_user),
    do:
      get_exchange_data(
        test,
        tenant_id,
        current_user,
        TestDisplayMasking.scope(current_user, tenant_id)
      )

  defp get_exchange_data(test, tenant_id, current_user, scope) do
    test
    |> stored_exchange_data(tenant_id, current_user)
    |> TestDisplayMasking.exchange_data(scope)
    |> put_body_paths()
  end

  # The id part of a probe header or query parameter name input: a hash of
  # the name, which may hold any character and may end in `-suggestions`,
  # the suffix of another input's suggestion list.
  defp name_id(name), do: :erlang.phash2(name)

  # The JSON key-paths of the linked bodies (`BodyPathSuggestions.paths/1`),
  # which a body assertion's JSON path and Ignore fields suggest. Taken from
  # the bodies as the viewer is shown them: names only, never values.
  defp put_body_paths(data) do
    Map.merge(data, %{
      request_body_paths: BodyPathSuggestions.paths(data.request_body),
      response_body_paths: BodyPathSuggestions.paths(data.response_body)
    })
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
      client_id: Map.get(snapshot, "client_id"),
      response_time_us: Map.get(snapshot, "response_time_us"),
      request_headers: request_headers,
      response_headers: response_headers,
      query_params: query_params,
      query_string: url_query(Map.get(snapshot, "url")),
      request_header_names: Map.keys(request_headers),
      response_header_names: Map.keys(response_headers),
      query_param_names: Map.keys(query_params)
    }
  end

  defp url_query(url) when is_binary(url), do: URI.parse(url).query
  defp url_query(_url), do: nil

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
      client_id: Map.get(exchange, :client_id),
      response_time_us: Map.get(exchange, :response_time_us),
      request_headers: request_headers,
      response_headers: response_headers,
      query_params: query_params,
      query_string: url_query(Map.get(exchange, :url)),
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
      client_id: nil,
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
      client_id: nil,
      response_time_us: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_header_names: [],
      response_header_names: [],
      query_param_names: []
    }
    |> put_body_paths()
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
    |> EditorSync.ordered_headers()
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
  # viewer would see it), or what it lacks when it has no value at all
  # (`mismatch_absent/1`). `true`/`false` are the status's legacy form.
  attr :id, :string, required: true
  attr :status, :any, required: true
  attr :actual, :string, default: nil
  attr :absent, :any, default: nil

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
            title={
              if @actual,
                do: "Full value: #{@actual}",
                else: "Linked exchange has #{absent_text(@absent)}"
            }
          >
            <.icon name="hero-x-circle" class="h-3.5 w-3.5" />
            <span class="text-xs font-medium">Mismatch</span>
          </span>
          <div
            id={@id}
            class="text-xs text-gray-600 dark:text-gray-300 bg-white dark:bg-gray-900/60 px-2 py-1 rounded border border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500"
          >
            <%= if @actual do %>
              <span class="font-semibold">Linked exchange has:</span>
              <span class="font-mono">
                {String.slice(@actual, 0, 150)}{if String.length(@actual) > 150, do: "..."}
              </span>
            <% else %>
              <span :if={@absent} class="font-semibold">
                Linked exchange has no <span class="font-mono">{elem(@absent, 0)}</span>
                {elem(@absent, 1)}
              </span>
              <span :if={!@absent} class="font-semibold">Linked exchange has no value</span>
            <% end %>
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
  # the viewer has the condition's own value revealed. It is nil when the
  # exchange has no value at all; the badge then says what is missing
  # (`mismatch_absent/1`) instead.
  defp mismatch_actual(masking, key, condition, details) do
    actual = details[:actual]
    kind = TestMasking.keyed_kind(Map.get(condition, "type"))
    name = TestMasking.entry_key(condition)

    cond do
      is_nil(actual) ->
        nil

      MaskedValue.masked_key?(masking, kind, name) and
          not MapSet.member?(masking.open, "condition:#{key}") ->
        DataMasker.mask_value()

      true ->
        to_string(actual)
    end
  end

  # What the linked exchange lacks when a condition finds no value: the
  # header or parameter by name ("no x-trace header", "no page parameter"),
  # or nil for a condition that names neither ("no value").
  defp mismatch_absent(condition) do
    case {TestMasking.keyed_kind(Map.get(condition, "type")), TestMasking.entry_key(condition)} do
      {:header, name} when is_binary(name) and name != "" -> {name, "header"}
      {:query, name} when is_binary(name) and name != "" -> {name, "parameter"}
      _other -> nil
    end
  end

  defp absent_text({name, noun}), do: "no #{name} #{noun}"
  defp absent_text(nil), do: "no value"

  # Same semantics as `ConditionEditor`'s toggle: `false` or `"false"` is
  # off, and an off condition takes no part in matching, so has no badge.
  defp condition_enabled?(condition),
    do: Map.get(condition, "enabled", true) not in [false, "false"]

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

  # A message of the editing session, forwarded by the page (`TestsLive`):
  # the session sends to the page's process. One of a session this editor
  # is not in (a new test's, just created) is not about it.
  @impl true
  def update(%{editing_message: message} = assigns, socket) do
    case {assigns[:editing_key], socket.assigns[:editing]} do
      {key, %{key: current}} when not is_nil(key) and key != current ->
        {:ok, socket}

      _ ->
        # Another editor's change to the script (or to what it reads) is
        # previewed here too.
        before = script_preview_inputs(socket.assigns[:test])
        text = shown_text(socket)

        {:ok,
         socket
         |> on_session_message(message)
         |> follow_script_preview(before)
         |> follow_text(text)
         |> push_text_marks()
         |> assign_flow()}
    end
  end

  def update(%{test: test} = assigns, socket) do
    Logger.debug("[TestEditor.update] ===== UPDATE CALLED =====")
    log_incoming_test(test)

    # The draft session of a new test, when the host keeps it ("new:<uuid>").
    socket = assign(socket, :new_document_id, assigns[:new_document_id])

    # The Workbench tab it is drawn in, which its messages name (`notify_host/2`).
    socket = assign(socket, :host_tag, assigns[:host_tag])

    # What every DOM id here starts with: nothing on the tests page, the
    # pane's prefix in another pane of the Workbench (`Workbench.dom_prefix/1`),
    # so two test editors drawn at once have ids of their own.
    dom_prefix = assigns[:dom_prefix] || ""

    socket =
      socket
      |> assign(:dom_prefix, dom_prefix)
      |> assign(:editing_scope, dom_prefix <> "test-editor-form")

    local_test = socket.assigns[:local_test]
    log_local_test(local_test)

    {should_update_test, current_test} =
      socket |> working_copy(assigns, local_test) |> determine_should_update(test)

    # Another test, or the same one under another tenant: the session the
    # editor was in is not this one's.
    socket = if should_update_test, do: leave_session(socket), else: socket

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
        # `maybe_assign_masking/4` read the viewer's permission for this same
        # test and tenant a moment ago; its scope is the answer.
        ed =
          get_exchange_data(
            socket.assigns.test,
            assigns.tenant_id,
            assigns.current_user,
            socket.assigns.masking.scope
          )

        cms = build_condition_match_status(socket, ed)

        {av, ae} = load_licensed_choices(assigns, test)

        {ed, cms, av, ae}
      else
        {socket.assigns[:exchange_data] || empty_exchange_data(),
         socket.assigns[:condition_match_status] || %{},
         socket.assigns[:available_variables] || [],
         socket.assigns[:available_environments] || []}
      end

    socket =
      socket
      |> assign(:exchange_data, with_tenant(exchange_data, socket))
      |> assign(:condition_match_status, condition_match_status)
      |> assign(:available_variables, available_variables)
      |> assign(:available_environments, available_environments)
      |> assign_new(:condition_validation_errors, fn -> %{} end)
      |> assign_new(:show_ignore_rules, fn -> false end)
      |> assign_new(:editor_tab, fn -> :configuration end)
      |> assign_new(:text_unreadable, fn -> false end)
      |> assign_new(:editor_executions, fn -> nil end)
      |> assign_new(:execution_picked, fn -> nil end)
      |> assign_new(:execution_shown, fn -> nil end)
      |> assign_new(:execution_unread, fn -> nil end)
      |> assign_new(:executions_window, &FlowExecutions.default_window/0)
      |> assign_new(:editor_history, fn -> nil end)
      |> assign_editor_layout(assigns[:editor_layout])
      |> assign_new(:client_options, fn ->
        ClientCondition.options(assigns[:tenant_id], assigns[:current_user])
      end)

    # Reading the file head is disk I/O, so do it only when the test actually
    # changed — `update/2` also fires on every keystroke in the form.
    socket =
      if should_update_test do
        assign_response_body_file(socket)
      else
        assign_new(socket, :response_body_file, fn -> nil end)
      end

    socket =
      socket
      |> assign_new(:editing, fn -> nil end)
      |> assign_new(:editing_diverged, fn -> nil end)
      |> assign_new(:editing_confirm, fn -> nil end)
      |> assign_new(:editing_discard_confirm, fn -> false end)
      |> assign_new(:editing_dirty, fn -> false end)
      |> assign_new(:editing_participants, fn -> [] end)
      |> assign_new(:editing_activity, fn -> [] end)
      |> assign_new(:editing_activity_all, fn -> false end)
      |> assign_new(:editing_changes, fn -> [] end)
      |> assign_new(:editing_change_open, fn -> MapSet.new() end)
      |> assign_new(:editing_focus, fn -> nil end)
      |> assign_new(:editing_stale, fn -> MapSet.new() end)
      |> assign_new(:editing_feedback, fn -> nil end)
      |> assign_new(:editing_mark_open, fn -> nil end)
      |> assign_new(:editing_changes, fn -> [] end)
      |> assign_new(:editing_watching, fn -> nil end)
      |> assign_new(:editing_can_start, fn -> false end)
      |> assign_new(:session_errors, fn -> %{} end)
      |> assign_read_only_access(should_update_test)
      |> join_session(test)
      |> put_read_only()
      # After the join: an open draft replaces the working copy there, and
      # the preview runs on what the editor shows.
      |> assign_script_preview(should_update_test)
      |> assign_text_ai()
      |> first_tab(assigns[:editor_tab_given])
      |> show_execution(assigns[:show_execution])
      |> assign_flow()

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

  # The variables and the environments the editor offers, the environments
  # only while licensing covers them.
  defp load_licensed_choices(assigns, test) do
    variables = load_available_variables(assigns.tenant_id, test, assigns.current_user)

    environments =
      if Alternera.Licensing.feature_enabled?(:environments),
        do: load_available_environments(assigns.tenant_id, assigns.current_user),
        else: []

    {variables, environments}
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

    if tenant_changed?, do: nil, else: Map.get(socket.assigns, :test) || local_test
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
          "field" => "ALTERNERA-TEST-ID",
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

  # The same test again (the page re-rendered): the working copy stays as
  # the editor holds it. In an editing session it is the truth, and the
  # page's copy of the test is the one it opened on.
  defp update_socket_for_test(socket, _assigns, _test, _local_test, false) do
    assign_new(socket, :add_request_assertion_select, fn -> "" end)
  end

  # ── the editing session (feature 055, phase 4) ──────────────────────────
  #
  # The test lives in an editing session (`Alternera.Editing.Session`,
  # kind `:test`) while the editor is open: its working copy is written to
  # a draft row on every change, survives a reload, and is what Save
  # stores. The editor keeps its own state for the page and changes it as
  # before; after each change `sync_session/1` sends the difference
  # (`EditorSync`, `Editing.TestDiff`). A page that is not connected yet,
  # or a session that could not be reached, edits without one and saves as
  # before.

  # Who may change tests: read when the editor opens on a test, and after a
  # tenant switch. A member who may not edits nothing and watches.
  defp assign_read_only_access(socket, reread?) do
    if reread? or not Map.has_key?(socket.assigns, :read_only_access) do
      access = TestWriteAccess.check(socket.assigns[:current_user], socket.assigns[:tenant_id])
      assign(socket, :read_only_access, not TestWriteAccess.granted?(access))
    else
      socket
    end
  end

  defp join_session(socket, given) do
    cond do
      socket.assigns[:editing] -> socket
      not connected?(socket) -> socket
      is_nil(socket.assigns[:tenant_id]) -> socket
      true -> do_join_session(socket, given)
    end
  end

  defp do_join_session(socket, given) do
    %{tenant_id: tenant_id} = socket.assigns
    id = Map.get(given, :id)

    # A new test's draft is a session of its own under a random id; a host
    # that shows the editor again later (the Workbench's tab, after a
    # switch) names the one it started with (`new_document_id`).
    key =
      cond do
        id -> Sessions.key(tenant_id, :test, id)
        doc_id = socket.assigns[:new_document_id] -> Sessions.key(tenant_id, :test, doc_id)
        true -> Sessions.new_key(tenant_id, :test)
      end

    join_key(socket, given, key)
  end

  # Joins the session of `key`: the first join, or again under the same
  # key once the session went down (a new test's draft keeps its key).
  defp join_key(socket, given, key) do
    user = socket.assigns.current_user

    mode = if socket.assigns.read_only_access, do: :watch, else: :edit

    # A session that idles out as it is joined is opened again
    # (`Sessions.with_session/3`).
    case Sessions.with_session(key, [seed: seed(given)], &join_as(&1, user, mode)) do
      {:ok, pid, participant_id, snapshot, watching} ->
        SessionWatch.watch(pid, {:editing, key})
        shown = shown_of(snapshot.document, socket.assigns.masking)

        socket
        |> assign(:editing, %{
          pid: pid,
          participant_id: participant_id,
          key: key,
          doc: snapshot.document,
          shown: shown,
          rev: snapshot.rev
        })
        |> assign(:editing_watching, watching)
        |> put_read_only()
        |> assign_snapshot_state(snapshot)
        |> show_document(shown)
        |> tell_session()

      error ->
        Logger.error(
          "TestsLive.Editor: no editing session for #{inspect(key)}, editing without one: " <>
            inspect(error)
        )

        without_session(socket)
    end
  catch
    :exit, reason ->
      Logger.error("TestsLive.Editor: the editing session did not answer: #{inspect(reason)}")
      without_session(socket)
  end

  # The host hears it: these edits are in no draft.
  defp without_session(socket) do
    notify_host(socket, {:test_editor_no_session})
    assign(socket, :editing, nil)
  end

  # Joins in `mode`. Without the `:collaborative_editing` gate a session
  # takes one editing user, and a member who may not change tests is
  # refused as an editor: either way the editor watches instead and names
  # who edits (`watching`, nil when editing; empty when nobody does).
  defp join_as(pid, user, mode) do
    case Session.join(pid, user, mode: mode) do
      {:ok, participant_id, snapshot} ->
        {:ok, pid, participant_id, snapshot,
         if(mode == :watch, do: editors(snapshot.participants))}

      {:error, {:editor_cap, names}} ->
        Logger.warning(
          "TestsLive.Editor: #{Enum.join(names, ", ")} edits this test and the licence allows one editor, watching"
        )

        case Session.join(pid, user, mode: :watch) do
          {:ok, participant_id, snapshot} -> {:ok, pid, participant_id, snapshot, names}
          other -> other
        end

      {:error, :denied} when mode == :edit ->
        Logger.warning("TestsLive.Editor: editing this test was refused, watching")

        case Session.join(pid, user, mode: :watch) do
          {:ok, participant_id, snapshot} ->
            {:ok, pid, participant_id, snapshot, editors(snapshot.participants)}

          other ->
            other
        end

      other ->
        other
    end
  end

  defp editors(participants) do
    for participant <- participants, to_string(participant.mode) == "edit", do: participant.name
  end

  defp leave_session(%{assigns: %{editing: %{} = editing}} = socket) do
    session_call(fn -> Session.leave(editing.pid, editing.participant_id) end)

    socket
    |> assign(:editing, nil)
    |> assign(:editing_watching, nil)
    |> assign(:editing_participants, [])
  end

  defp leave_session(socket), do: socket

  # What the editor tells its host (`Live.Shared.TestEditorHost.message/2`)
  # goes to its LiveView process. A page gets the message as it is; the
  # Workbench, which can draw two editors at once (one in each pane), gets
  # it as `{:workbench_item, host_tag, message}`, `host_tag` being the key
  # of the tab the editor is drawn in (`Workbench.TestEditorItem`), so it
  # reaches that tab and no other.
  defp notify_host(socket, message) do
    case socket.assigns[:host_tag] do
      nil -> send(self(), message)
      tag -> send(self(), {:workbench_item, tag, message})
    end
  end

  # The session this editor is in, for the page: a live component has no
  # unmount, so the page leaves it once it shows another editor or none
  # (`Live.Shared.EditorSession.leave/1`).
  defp tell_session(%{assigns: %{editing: %{pid: pid, participant_id: participant_id}}} = socket) do
    notify_host(socket, {:test_editor_session, socket.assigns.id, pid, participant_id})
    socket
  end

  defp tell_session(socket), do: socket

  # The editor is read-only for a member who may not change tests
  # (`read_only_access`) and while it watches someone else edit. The page,
  # whose Save button sits outside the component, hears when that changes.
  defp put_read_only(socket) do
    read_only? =
      Map.get(socket.assigns, :read_only_access, false) or
        not is_nil(socket.assigns[:editing_watching])

    if socket.assigns[:editing_read_only_told] != read_only?,
      do: notify_host(socket, {:test_editor_watching, read_only?})

    socket
    |> assign(:read_only, read_only?)
    |> assign(:editing_read_only_told, read_only?)
  end

  # Whether the draft has unsaved changes. The page, whose Close sits
  # outside the component and asks first while it has, hears when it
  # changes.
  defp put_dirty(socket, dirty?) do
    if socket.assigns[:editing_dirty_told] != dirty?,
      do: notify_host(socket, {:test_editor_dirty, dirty?})

    socket
    |> assign(:editing_dirty, dirty?)
    |> assign(:editing_dirty_told, dirty?)
  end

  # What a test not saved yet starts with: what the page gave the editor
  # (a seed from an exchange, or a blank one), with the condition a new
  # mock gets when it has none. A saved test starts from its row.
  defp seed(given) do
    if is_nil(Map.get(given, :id)) do
      conditions =
        given
        |> Map.get(:conditions)
        |> list_to_map_for_ui()
        |> maybe_add_default_mock_condition(given)

      given
      |> Map.take(Enum.map(TestDocument.fields(), &String.to_existing_atom/1))
      |> Map.merge(%{
        conditions: conditions,
        response_headers: Map.get(given, :response_headers) || %{},
        request_headers: Map.get(given, :request_headers) || %{},
        query_params: Map.get(given, :query_params) || %{},
        labels: Map.get(given, :labels) || %{}
      })
      |> Map.reject(fn {_field, value} -> is_nil(value) end)
    else
      %{}
    end
  end

  # The comparison's base for the session's document: as this viewer is
  # shown it (`EditorSync`).
  defp shown_of(doc, masking),
    do: doc |> EditorSync.display_doc(masking.scope) |> EditorSync.normalize()

  defp assign_snapshot_state(socket, snapshot) do
    socket
    |> assign(:editing_diverged, snapshot.diverged)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
    |> put_dirty(snapshot.dirty and Map.get(snapshot, :changes, []) != [])
    |> assign(:editing_participants, snapshot.participants)
    |> assign(:editing_activity, Map.get(snapshot, :activity, []))
    |> assign_changes(Map.get(snapshot, :changes, []))
    |> assign(:session_errors, Map.get(snapshot, :errors, %{}))
    |> assign_can_start()
  end

  # A watcher may start editing once nobody else edits, here or on another
  # instance, unless it may not change tests at all.
  defp assign_can_start(socket) do
    me = socket.assigns.editing && socket.assigns.editing.participant_id

    can? =
      not is_nil(socket.assigns.editing_watching) and not socket.assigns.read_only_access and
        not Enum.any?(socket.assigns.editing_participants, fn participant ->
          participant.id != me and to_string(participant.mode) == "edit"
        end)

    assign(socket, :editing_can_start, can?)
  end

  # The draft's changes (`Editing.TestDraftDiff`), their values masked as
  # the rest of the editor shows them; a diff left open stays open while
  # its item is still there.
  defp assign_changes(socket, items) when is_list(items) do
    items = EditorSync.mask_items(items, socket.assigns.masking.scope)
    keys = MapSet.new(items, & &1.key)

    socket
    |> assign(:editing_changes, items)
    |> update(:editing_change_open, &MapSet.intersection(&1, keys))
  end

  # The working copy from the document this editor shows (`shown`),
  # keeping the keys of the conditions and header rows it already showed,
  # and what follows from it: the bodies' masking, the stored body file,
  # the linked exchange and the conditions' match against it.
  defp show_document(socket, shown) do
    before = socket.assigns.test
    test = EditorSync.state_from_doc(shown, before)

    socket
    |> assign(:test, test)
    |> assign(:body_masking, body_masking(real_bodies(socket), socket.assigns.masking.tenant_id))
    |> then(fn socket ->
      if body_file_moved?(before, test), do: assign_response_body_file(socket), else: socket
    end)
    |> then(fn socket ->
      if Map.get(before, :created_from_request_id) != Map.get(test, :created_from_request_id),
        do:
          assign(
            socket,
            :exchange_data,
            get_exchange_data(test, socket.assigns.tenant_id, socket.assigns.current_user)
          ),
        else: socket
    end)
    |> then(fn socket ->
      if Map.get(before, :conditions) != test.conditions or
           Map.get(before, :created_from_request_id) != Map.get(test, :created_from_request_id),
         do:
           assign(
             socket,
             :condition_match_status,
             build_condition_match_status(socket, socket.assigns.exchange_data)
           ),
         else: socket
    end)
  end

  # The bodies as the session holds them: what their masking is worked out
  # from (`body_masking/2`), never what the form shows.
  defp real_bodies(%{assigns: %{editing: %{doc: doc}}}) do
    Map.new(@body_fields, &{&1, doc[Atom.to_string(&1)]})
  end

  defp real_bodies(socket), do: socket.assigns.test

  defp body_file_moved?(before, test) do
    Map.get(before, :response_body_file_path) != Map.get(test, :response_body_file_path) or
      to_string(Map.get(before, :response_storage_type)) !=
        to_string(Map.get(test, :response_storage_type))
  end

  # The document the working copy stands for. A file-backed mock's
  # "Replace body" box starts empty: left empty (or emptied again) it keeps
  # the stored file (`drop_blank_body_replacement/2`), so the draft holds
  # no inline body for it.
  defp wanted_doc(socket) do
    wanted = EditorSync.wanted_doc(socket.assigns.test)
    text = wanted["response_text_body"]

    if to_string(wanted["response_storage_type"]) == "file" and is_binary(text) and
         String.trim(text) == "",
       do: Map.put(wanted, "response_text_body", nil),
       else: wanted
  end

  # Sends the editor's changes to the session.
  defp sync_session(%{assigns: %{editing: %{} = editing, read_only: false}} = socket) do
    socket = assign(socket, :test, EditorSync.assign_ids(socket.assigns.test))
    wanted = wanted_doc(socket)

    ops =
      editing.shown
      |> TestDiff.diff(wanted)
      |> EditorSync.guard_masked_renames(wanted, socket.assigns.masking.permitted)

    socket = update(socket, :editing_stale, &forget_stale(&1, ops))

    case send_ops(editing, ops) do
      {:ok, _rev, _refused} when ops == [] ->
        socket

      {:ok, rev, []} when rev == editing.rev + length(ops) ->
        socket
        |> assign(:editing, %{
          editing
          | doc: doc_with(editing.doc, ops),
            shown: doc_with(editing.shown, ops),
            rev: rev
        })
        |> put_dirty(true)

      # Another participant's operation landed in between, or one of these was
      # refused (a row removed meanwhile): the session's copy is the one
      # to go on from.
      {:ok, _rev, refused} ->
        if refused != [],
          do:
            Logger.warning(
              "TestsLive.Editor: the editing session refused #{inspect(Enum.map(refused, &elem(&1, 1)))}, reloading its copy"
            )

        resync(socket)

      {:error, reason} ->
        Logger.warning(
          "TestsLive.Editor: the editing session refused a change (#{inspect(reason)}), reloading its copy"
        )

        resync(socket)
    end
  end

  defp sync_session(socket), do: socket

  # Sends the operations in order. A refusal of one operation (a row
  # already gone) does not stop the others; any other refusal does.
  defp send_ops(editing, ops) do
    ops
    |> Enum.reduce_while({:ok, editing.rev, []}, fn op, {:ok, last, refused} ->
      case Session.apply(editing.pid, editing.participant_id, op) do
        {:ok, rev} ->
          {:cont, {:ok, rev, refused}}

        {:error, :gone = reason} ->
          Logger.warning(
            "TestsLive.Editor: the editing session refused #{inspect(op["type"])}: #{inspect(reason)}"
          )

          {:cont, {:ok, last, [{op, reason} | refused]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev, refused} -> {:ok, rev, Enum.reverse(refused)}
      error -> error
    end
  catch
    :exit, reason -> {:error, {:session_down, reason}}
  end

  defp doc_with(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case TestDocument.apply(doc, op) do
        {:ok, doc, _applied} ->
          doc

        {:error, reason} ->
          Logger.warning(
            "TestsLive.Editor: an operation does not apply to the copy: #{inspect(op["type"])} #{inspect(reason)}"
          )

          doc
      end
    end)
  end

  # Throws the editor's copy away for the session's.
  defp resync(%{assigns: %{editing: %{} = editing}} = socket) do
    snapshot = Session.snapshot(editing.pid)
    take_snapshot(socket, snapshot)
  catch
    :exit, reason ->
      Logger.error(
        "TestsLive.Editor: the editing session is gone (#{inspect(reason)}), joining again"
      )

      rejoin(socket, editing.key)
  end

  defp resync(socket), do: socket

  # The session went down (`SessionWatch`) or stopped answering: joined
  # again under the same key, which starts a fresh session from the draft
  # row. Not connected or without a tenant, it is left to `join_session/2`.
  defp rejoin(socket, key) do
    socket = assign(socket, :editing, nil)

    if connected?(socket) and socket.assigns[:tenant_id],
      do: join_key(socket, socket.assigns.test, key),
      else: socket
  end

  defp take_snapshot(socket, snapshot) do
    editing = socket.assigns.editing
    shown = shown_of(snapshot.document, socket.assigns.masking)

    # What changed against what this page showed, as the operations that
    # would have done it: the same marks and pushes as another participant's ops.
    changed = if editing[:shown], do: TestDiff.diff(editing.shown, shown), else: []

    socket
    |> assign(:editing, %{editing | doc: snapshot.document, shown: shown, rev: snapshot.rev})
    |> update(:editing_stale, &MapSet.union(&1, MapSet.new(EditorSync.fields_set(changed))))
    |> assign_snapshot_state(snapshot)
    |> show_document(shown)
    |> push_field_values(
      EditorSync.field_values(editing[:shown] || %{}, shown, changed) ++
        condition_values(socket, editing[:shown] || %{}, shown, changed)
    )
  end

  defp on_session_message(%{assigns: %{editing: nil}} = socket, _message), do: socket

  defp on_session_message(%{assigns: assigns} = socket, _message)
       when not is_map_key(assigns, :editing), do: socket

  defp on_session_message(socket, {:ops, rev, entries}) do
    editing = socket.assigns.editing

    cond do
      # Our own, already applied when they were sent.
      rev <= editing.rev ->
        socket

      rev - length(entries) == editing.rev ->
        ops = Enum.map(entries, & &1.op)
        doc = doc_with(editing.doc, ops)
        display = shown_of(doc, socket.assigns.masking)
        shown = EditorSync.follow(editing.shown, display, ops)

        socket
        |> assign(:editing, %{editing | doc: doc, shown: shown, rev: rev})
        |> update(:editing_stale, &MapSet.union(&1, MapSet.new(EditorSync.fields_set(ops))))
        |> put_dirty(true)
        |> show_document(shown)
        |> push_field_values(
          EditorSync.field_values(editing.shown, shown, ops) ++
            condition_values(socket, editing.shown, shown, ops)
        )
        |> EditingFeedback.after_ops(entries, doc)

      true ->
        resync(socket)
    end
  end

  defp on_session_message(socket, {:resync, snapshot}), do: take_snapshot(socket, snapshot)

  defp on_session_message(socket, {:diverged, info}),
    do: socket |> assign(:editing_diverged, info) |> assign(:editing_confirm, nil)

  defp on_session_message(socket, {:presence, participants}) do
    socket
    |> assign(:editing_participants, participants)
    |> assign_can_start()
    |> EditingFeedback.push("editing:participants", %{
      ids: Enum.map(participants, & &1.id),
      typing: for(participant <- participants, participant[:typing], do: participant.id)
    })
    |> EditingFeedback.after_presence(participants, socket.assigns.editing.doc)
  end

  # Another participant's pointer or caret: straight on to the EditingFocus
  # hook, which draws it. No assign, no render.
  defp on_session_message(socket, {:cursor, info}) do
    EditingFeedback.push(socket, "editing:cursor", %{
      participant_id: info.participant_id,
      name: info.name,
      kind: info.kind,
      position: info.position,
      color: EditingPresence.solid_color(info.participant_id)
    })
  end

  defp on_session_message(socket, {:activity, entries}),
    do: update(socket, :editing_activity, &Enum.take(&1 ++ entries, -@activity_kept))

  # Undone back to what is stored, the draft has nothing to save. The
  # session's latest word decides, as in the pipeline editor (`SessionBridge`).
  defp on_session_message(socket, {:changes, items}) do
    socket
    |> assign_changes(items)
    |> put_dirty(items != [])
  end

  defp on_session_message(socket, {:errors, errors}), do: assign(socket, :session_errors, errors)

  defp on_session_message(socket, {:committed, _info}) do
    socket
    |> put_dirty(false)
    |> assign(:editing_confirm, nil)
    |> assign(:editing_discard_confirm, false)
  end

  defp on_session_message(socket, :discarded) do
    socket
    |> assign(:editing, nil)
    |> assign(:form_error, "This test was deleted, or its draft discarded, elsewhere.")
  end

  # The session this editor is in went down (`Editing.SessionWatch`): it
  # joins the same draft again. One about a session it already left, or
  # rejoined since, is old news.
  defp on_session_message(
         %{assigns: %{editing: %{pid: pid, key: key}}} = socket,
         {:session_down, pid, reason}
       ) do
    Logger.warning(
      "TestsLive.Editor: the editing session of #{inspect(key)} went down " <>
        "(#{inspect(reason)}), joining again"
    )

    rejoin(socket, key)
  end

  defp on_session_message(socket, _message), do: socket

  # The session's live save check by where it is: the host pattern, or a
  # response header row by its id.
  defp session_errors_for(errors, where) when is_map(errors), do: Map.get(errors, where, [])
  defp session_errors_for(_errors, _where), do: []

  # Where this participant is: the EditingFocus hook reports the field (or
  # node) with the focus; the session shows it to the others. Nothing is
  # held: the others' fields stay enabled and the last change wins.
  # A field's own change since another participant set it makes it this page's
  # again (`EditorSync.take_posted/3`).
  defp forget_stale(stale, ops),
    do: MapSet.difference(stale, MapSet.new(EditorSync.fields_set(ops)))

  # Another participant's values into the fields this page shows: LiveView leaves
  # a focused input's value alone, so `EditingFocus` sets it while the user
  # has not typed there (`EditorSync.field_values/3`).
  # A condition's inputs by their DOM ids (`condition-<key>-<field>`), the
  # keys those conditions had on this page before the change.
  defp condition_values(socket, before, after_ops, ops) do
    key_of = EditingPostedFields.keys_by_eid(Map.get(socket.assigns.test, :conditions) || %{})
    EditingPostedFields.condition_values(before, after_ops, ops, key_of, "condition-")
  end

  defp push_field_values(socket, []), do: socket

  defp push_field_values(socket, values) do
    values = EditingPostedFields.prefix_ids(values, socket.assigns.dom_prefix)
    EditingFeedback.push(socket, "editing:field-value", %{values: values})
  end

  defp move_focus(%{assigns: %{editing: nil}} = socket, _node, _field),
    do: assign(socket, :editing_focus, nil)

  defp move_focus(socket, node, field) do
    %{editing: editing, editing_focus: old} = socket.assigns
    new = if node, do: {node, field}

    if new == old do
      socket
    else
      Session.focus(editing.pid, editing.participant_id, node, field)
      assign(socket, :editing_focus, new)
    end
  end

  defp session_call(fun) do
    fun.()
  catch
    :exit, reason ->
      Logger.error("TestsLive.Editor: the editing session did not answer: #{inspect(reason)}")
      {:error, {:session_down, reason}}
  end

  defp field_param(field) when is_binary(field) and field != "", do: field
  defp field_param(_field), do: nil

  # Save, through the session: the form's fields and the editor's last
  # changes first, an uploaded body file imported into the draft, then the
  # session stores the working copy. Refused, the editor stays as it is.
  defp session_save(socket, test_params, close?) do
    test_params =
      EditorSync.take_posted(test_params, :save,
        stale: socket.assigns.editing_stale,
        focus: socket.assigns.editing_focus
      )

    socket =
      socket
      |> put_form_params(test_params)
      |> update(:test, &put_blank_defaults(&1, test_params))

    test = socket.assigns.test

    case validate_response_headers(test.response_headers, test) do
      {:error, invalid_headers} ->
        Logger.warning(
          "TestsLive.Editor: save refused, invalid response headers #{inspect(invalid_headers)}"
        )

        {:noreply,
         socket
         |> sync_session()
         |> assign(
           :form_error,
           "Cannot save test with invalid headers: #{Enum.join(invalid_headers, ", ")}. " <>
             "Please fix or remove the invalid headers before saving."
         )}

      :ok ->
        case check_body_upload(socket) do
          {:ok, socket, :no_upload} ->
            socket |> sync_session() |> commit(close?)

          {:ok, socket, :upload} ->
            socket |> sync_session() |> save_with_upload(close?)

          {:error, socket, message} ->
            {:noreply, socket |> sync_session() |> assign(:form_error, message)}
        end
    end
  end

  # A number field cleared before Save takes its default, as Save has
  # always stored it (`prepare_test_params/1`). A mock's concurrency fields
  # store nil: the runtime's own default stands in for it.
  @blank_defaults %{
    "priority" => 100,
    "status_code" => 200,
    "response_delay_ms" => 0,
    "concurrency_limit" => nil,
    "queue_size" => nil,
    "queue_timeout_ms" => nil,
    "over_limit_status" => nil
  }

  defp put_blank_defaults(test, test_params) do
    Enum.reduce(@blank_defaults, test, fn {field, default}, test ->
      case Map.fetch(test_params, field) do
        {:ok, value} when is_binary(value) ->
          if String.trim(value) == "",
            do: Map.put(test, String.to_existing_atom(field), default),
            else: test

        _ ->
          test
      end
    end)
  end

  # The uploaded body file is copied into the tenant's mock directory and
  # becomes the draft's body (`uploaded_body_params/3`): its path, size and
  # storage type are synced like any field, and the save runs inside the
  # upload's consume callback. Refused, the draft's body goes back to what
  # it was, the copy is deleted and the entry is kept for a retry
  # (`{:postpone, _}`): nothing is parked on disk outside a saved row.
  defp save_with_upload(socket, close?) do
    tenant_id = socket.assigns.tenant_id
    before = socket.assigns.test

    consumed =
      consume_uploaded_entries(socket, :response_body_file, fn %{path: tmp_path}, entry ->
        case Testing.Test.import_response_body_file(tmp_path, tenant_id) do
          {:ok, stored} ->
            fields =
              stored
              |> uploaded_body_params(entry, before)
              |> Map.new(fn {field, value} -> {String.to_existing_atom(field), value} end)

            uploaded = socket |> assign(:test, Map.merge(before, fields)) |> sync_session()

            case commit_call(uploaded, close?) do
              {:ok, info} ->
                {:ok, {:saved, info, uploaded}}

              {:error, reason} ->
                back =
                  uploaded
                  |> update(
                    :test,
                    &Map.merge(&1, Map.new(Map.keys(fields), fn f -> {f, Map.get(before, f)} end))
                  )
                  |> sync_session()

                remove_unsaved_body_file(stored.path, tenant_id)
                {:postpone, {:failed, reason, back}}
            end

          {:error, reason} ->
            {:postpone, {:import_failed, reason}}
        end
      end)

    case consumed do
      [{:saved, info, socket}] ->
        committed(socket, {:ok, info}, close?)

      [{:failed, reason, socket}] ->
        committed(socket, {:error, reason}, close?)

      [{:import_failed, {:no_room, message}}] ->
        {:noreply, assign(socket, :form_error, "The body file #{message}.")}

      [{:import_failed, reason}] ->
        Logger.error(
          "TestsLive.Editor: the uploaded body file was not imported: #{inspect(reason)}"
        )

        {:noreply, assign(socket, :form_error, "Failed to save test")}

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

  defp commit(socket, close?), do: committed(socket, commit_call(socket, close?), close?)

  defp commit_call(socket, close?) do
    editing = socket.assigns.editing

    opts =
      case write_context(socket) do
        context when context == %{} -> [close: close?]
        context -> [close: close?, context: context]
      end

    session_call(fn -> Session.commit(editing.pid, editing.participant_id, opts) end)
  end

  defp committed(socket, result, close?) do
    test = socket.assigns.test

    case result do
      {:ok, %{created: true, test_id: id}} ->
        created(socket, id, close?)

      {:ok, %{test_id: id}} ->
        saved(socket, id, close?)

      {:error, {:base_moved, info}} ->
        Logger.warning("TestsLive.Editor: save refused, the test was saved elsewhere meanwhile")

        {:noreply,
         socket
         |> assign(:editing_diverged, info)
         |> assign(:editing_confirm, nil)
         |> assign(:form_error, nil)}

      {:error, access} when access in [:denied, :unknown] ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        TestWriteAccess.log_refusal("TestsLive.Editor save", user, tenant_id, access)
        action = if Map.get(test, :id), do: "change this test", else: "create tests"
        {:noreply, assign(socket, :form_error, TestWriteAccess.refusal_message(access, action))}

      {:error, {:session_down, _reason}} ->
        {:noreply, assign(socket, :form_error, "The test was not saved: try again.")}

      {:error, error} ->
        finish_save({:error, error}, test, socket)
    end
  end

  # Created: a new test's session ends with its create. Kept open, the page
  # opens the editor again on the stored test (its own session); closing,
  # it returns as before.
  defp created(socket, id, close?) do
    case Ash.get(Testing.Test, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, test} ->
        notify_host(
          socket,
          if(close?,
            do: {:test_saved, :created, test},
            else: {:test_saved, {:created_open, test}}
          )
        )

        {:noreply, socket |> assign(:editing, nil) |> name_warning(test)}

      {:error, error} ->
        Logger.error(
          "TestsLive.Editor: created test #{id} could not be read back: #{inspect(error)}"
        )

        notify_host(
          socket,
          {:test_saved, :created, %{id: id, type: Map.get(socket.assigns.test, :type)}}
        )

        {:noreply, assign(socket, :editing, nil)}
    end
  end

  # A saved name that breaks one of the tenant's warning conventions
  # (`Pipelines.Conventions`; a refusing one refused the save) is saved,
  # and a toast says which rule.
  defp name_warning(socket, test) do
    case Conventions.check(:test_name, test.name, test.tenant_id) do
      [] -> socket
      warnings -> notify_warning(socket, Enum.map_join(warnings, " ", &elem(&1, 1)))
    end
  end

  # Saved and staying open (G2): the page shows the stored test as the one
  # the editor opened on, so a re-render keeps the editor as it is.
  defp saved(socket, id, close?) do
    case Ash.get(Testing.Test, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, test} ->
        notify_host(
          socket,
          if(close?, do: {:test_saved, :updated, test}, else: {:test_saved, {:kept_open, test}})
        )

        {:noreply,
         socket
         |> assign(:form_error, nil)
         |> assign(:field_errors, %{})
         |> assign(:editing_diverged, nil)
         |> assign(:editing_confirm, nil)
         |> name_warning(test)}

      {:error, error} ->
        Logger.error(
          "TestsLive.Editor: saved test #{id} could not be read back: #{inspect(error)}"
        )

        notify_host(
          socket,
          {:test_saved, :updated, %{id: id, type: Map.get(socket.assigns.test, :type)}}
        )

        {:noreply, socket}
    end
  end

  # *Start editing*: the watcher joins as an editor, then leaves as a
  # watcher.
  defp start_editing(socket, editing) do
    user = socket.assigns.current_user

    case session_call(fn -> Session.join(editing.pid, user, mode: :edit) end) do
      {:ok, participant_id, snapshot} ->
        session_call(fn -> Session.leave(editing.pid, editing.participant_id) end)

        {:noreply,
         socket
         |> assign(:editing, %{editing | participant_id: participant_id})
         |> assign(:editing_watching, nil)
         |> assign(:editing_focus, nil)
         |> put_read_only()
         |> take_snapshot(snapshot)
         |> tell_session()}

      {:error, {:editor_cap, names}} ->
        Logger.warning("TestsLive.Editor: start editing refused, #{Enum.join(names, ", ")} edits")

        {:noreply,
         socket
         |> assign(:editing_watching, names)
         |> assign(:editing_can_start, false)}

      {:error, reason} ->
        Logger.warning("TestsLive.Editor: start editing refused: #{inspect(reason)}")
        {:noreply, socket}
    end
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

  # The form's fields on the working copy: what `validate` does on every
  # change, and Save first (a field changed without a change event).
  defp put_form_params(socket, test_params) do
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
      |> maybe_update_int_field(:concurrency_limit, test_params["concurrency_limit"])
      |> maybe_update_int_field(:queue_size, test_params["queue_size"])
      |> maybe_update_int_field(:queue_timeout_ms, test_params["queue_timeout_ms"])
      |> maybe_update_int_field(:over_limit_status, test_params["over_limit_status"])
      |> maybe_update_field(:response_content_encoding, test_params["response_content_encoding"])
      |> maybe_update_field(:response_script, test_params["response_script"])
      |> maybe_update_int_field(:timeout_ms, test_params["timeout_ms"])
      |> maybe_update_int_field(:priority, test_params["priority"])
      |> maybe_update_field(:host_pattern, test_params["host_pattern"])
      |> maybe_update_bool_field(:enabled, test_params["enabled"])
      |> maybe_update_bool_field(:answer_over_pipeline, test_params["answer_over_pipeline"])

    socket = assign(socket, :test, updated_test)

    # Update request assertions from form if present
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
  end

  # Called when the editor opens on a test, and when another participant's
  # change in the editing session touches the conditions or the linked
  # exchange; the skip-refetch case of update/2 reuses
  # socket.assigns[:condition_match_status] inline.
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

  # A suggestion's answer in the Text layout (`TextSuggestions`).
  @impl true
  def handle_async(:text_suggestion, result, socket),
    do: TextSuggestions.handle_async(result, socket, text_suggestion_opts(socket.assigns))

  defp text_suggestion_opts(assigns),
    do: [id: TextMode.dom_id(assigns), events: "test_text", kind: :test, log: "TestsLive.Editor"]

  # Whether the Text layout offers suggestions, worked out the first time
  # it is drawn.
  # The text the Text layout's editor is first drawn with (the hook asks
  # for the current one as it opens, `test_text_open`, and the element is
  # never patched, so it is not worked out again on every render), and
  # whether it offers suggestions.
  defp assign_text_ai(%{assigns: %{editor_layout: :text}} = socket) do
    socket = TextSuggestions.assign_ai(socket)

    if socket.assigns[:layout_text],
      do: socket,
      else: assign(socket, :layout_text, shown_text(socket))
  end

  defp assign_text_ai(socket), do: assign(socket, :layout_text, nil)

  # An execution's details: a Workbench tab.
  defp open_execution(socket, id) do
    Workbench.open_or_queue(socket, "test-execution:" <> id)
  end

  # The layout, Parallel or Text (`TextMode`): the one picked here, else
  # the one the host's address names (`given`), else the user's default.
  # The host's own assigns are put on the socket as a test opens, so the
  # pick has a key of its own.
  defp assign_editor_layout(socket, given) do
    case socket.assigns[:editor_layout_pick] do
      nil ->
        wanted = given || socket.assigns.current_user.default_editor_layout
        assign(socket, :editor_layout, TextMode.layout(wanted))

      pick ->
        assign(socket, :editor_layout, pick)
    end
  end

  # The tab the address names, from the first render, so an editor does not
  # draw Configuration and then jump. Once: after that the tab is the viewer's.
  defp first_tab(%{assigns: %{editor_tab_first: true}} = socket, _given), do: socket

  defp first_tab(socket, given) do
    socket = assign(socket, :editor_tab_first, true)

    case {Tabs.tab(given), Tabs.saved?(socket.assigns.test)} do
      {:executions, true} ->
        socket |> assign(:editor_tab, :executions) |> Tabs.load_executions()

      {:history, true} ->
        socket |> assign(:editor_tab, :history) |> History.enter()

      {:activity, _saved?} ->
        assign(socket, :editor_tab, :activity)

      _configuration ->
        socket
    end
  end

  # An execution's Show in Test: Executions, drawing that run. It is held
  # beside the list, which may not hold it in the range the address names.
  defp show_execution(socket, nil), do: socket

  defp show_execution(%{assigns: %{execution_asked: id}} = socket, id), do: socket

  defp show_execution(socket, id) do
    %{test: test, current_user: user, tenant_id: tenant_id} = socket.assigns
    socket = assign(socket, :execution_asked, id)
    test_id = Map.get(test, :id)

    case TestExecutionView.load(id, user, tenant_id) do
      {:ok, %{test_id: ^test_id} = execution} ->
        socket
        |> assign(:execution_shown, execution)
        |> assign(:execution_picked, id)
        |> assign(:editor_tab, :executions)
        |> Tabs.load_executions()

      {:ok, execution} ->
        Logger.warning("Execution #{id} is of test #{execution.test_id}, not #{test_id}")
        socket

      {:error, error} ->
        Logger.error("Failed to read execution #{id} of test #{test_id}: #{inspect(error)}")
        socket
    end
  end

  # The whole of the run Executions draws: the list holds only its columns,
  # and a failure's diff needs the test and the recorded answer.
  defp read_run(%{assigns: %{editor_tab: :executions} = assigns} = socket) do
    shown = assigns.execution_shown

    case Tabs.picked(assigns.editor_executions, assigns.execution_picked, shown) do
      %{id: id} when id != assigns.execution_unread and (is_nil(shown) or shown.id != id) ->
        case TestExecutionView.load(id, assigns.current_user, assigns.tenant_id) do
          {:ok, execution} ->
            assign(socket, :execution_shown, execution)

          {:error, error} ->
            Logger.error("Failed to read execution #{id}: #{inspect(error)}")
            assign(socket, :execution_unread, id)
        end

      _nothing_to_read ->
        socket
    end
  end

  defp read_run(socket), do: socket

  # The canvas's copy of the test, when it is shown, and what the footer offers
  # (`FlowMode`): the page, whose Save sits outside the component, hears
  # when the canvas stops or starts showing.
  defp assign_flow(socket) do
    socket =
      if FlowMode.shown?(socket.assigns),
        do: socket |> FlowMode.assign_flow(wanted_doc(socket)) |> read_run(),
        else: socket

    viewing? = FlowMode.viewing?(socket.assigns)

    if socket.assigns[:flow_viewing_told] != viewing?,
      do: notify_host(socket, {:test_editor_viewing, viewing?})

    assign(socket, :flow_viewing_told, viewing?)
  end

  # The Text layout's text of the working copy, nil in Parallel.
  defp shown_text(%{assigns: %{editor_layout: :text, test: %{}} = assigns} = socket),
    do: TextMode.text(wanted_doc(socket), assigns.masking)

  defp shown_text(_socket), do: nil

  # A change that did not come from the text (another member's, a field in
  # the heading, a save's copy) and changed what it shows replaces it.
  defp follow_text(socket, nil), do: socket

  defp follow_text(socket, before) do
    case shown_text(socket) do
      text when is_binary(text) and text != before ->
        socket
        |> push_event("test_text:set", %{id: TextMode.dom_id(socket.assigns), text: text})
        |> assign(:text_typed, nil)
        |> assign(:text_unreadable, false)

      _same ->
        socket
    end
  end

  # Where the others are and what an agent changed, on the text as the
  # browser holds it (`EditingTextMarks`). Nothing outside the Text layout.
  defp push_text_marks(%{assigns: %{editor_layout: :text, editing: %{}} = assigns} = socket) do
    collab =
      EditingFeedback.collab(
        assigns.editing,
        assigns[:editing_participants],
        assigns[:editing_changes],
        assigns[:editing_feedback],
        assigns.myself,
        nil,
        assigns.dom_prefix <> "test-editing"
      )

    EditingTextMarks.push(socket, collab,
      id: TextMode.dom_id(assigns),
      events: "test_text",
      text: fn -> assigns[:text_typed] || shown_text(socket) end,
      line: &TestText.place_line/2
    )
  end

  defp push_text_marks(socket), do: socket

  defp push_text_diagnostics(socket, diagnostics),
    do:
      push_event(socket, "test_text:diagnostics", %{
        id: TextMode.dom_id(socket.assigns),
        diagnostics: diagnostics
      })

  # Every event goes through here: the handler changes the editor's state
  # the way it always has, then the change goes to the editing session
  # (`sync_session/1`). Save syncs and commits itself.
  @impl true
  def handle_event(event, params, socket) do
    before = script_preview_inputs(socket.assigns[:test])
    text = if event in TextMode.events(), do: nil, else: shown_text(socket)
    {:noreply, socket} = editor_event(event, params, socket)
    # The response script's preview is live: an edit to the script, or to
    # the stored response or conditions it reads, runs it again.
    socket =
      socket
      |> follow_script_preview(before)
      |> follow_text(text)
      |> push_text_marks()
      |> assign_flow()

    if event in @unsynced_events,
      do: {:noreply, socket},
      else: {:noreply, sync_session(socket)}
  end

  # A read-only editor (a member who may not change tests, or one watching
  # someone else edit) renders its fields disabled and has no Save, so none
  # of the editing events can come from the page itself. One pushed by hand
  # changes nothing.
  defp editor_event(event, _params, %{assigns: %{read_only: true}} = socket)
       when event not in @read_only_events do
    if socket.assigns.read_only_access do
      %{current_user: user, tenant_id: tenant_id} = socket.assigns
      TestWriteAccess.log_refusal("TestsLive.Editor #{event}", user, tenant_id, :denied)

      {:noreply,
       assign(socket, :form_error, TestWriteAccess.refusal_message(:denied, "change this test"))}
    else
      names = Enum.join(socket.assigns.editing_watching || [], ", ")
      Logger.warning("TestsLive.Editor refused #{event}: watching while #{names} edits")
      {:noreply, notify_info(socket, "You are watching: #{names} is editing this test.")}
    end
  end

  # Where this participant is: the field (or node) with the focus.
  # The page's user has seen what an agent changed there
  # (`EditingFeedback.collab/7`): the mark goes until a newer change. The
  # keys come joined by "|" from the mark's Seen, as a list from the
  # EditingFocus hook (the ones this browser saw on an earlier visit).
  defp editor_event("editing_mark_seen", %{"keys" => keys}, socket) when is_binary(keys),
    do: {:noreply, EditingFeedback.seen(socket, String.split(keys, "|", trim: true))}

  defp editor_event("editing_mark_seen", %{"keys" => keys}, socket) when is_list(keys),
    do: {:noreply, EditingFeedback.seen(socket, keys)}

  defp editor_event("editing_mark_seen", params, socket) do
    Logger.warning("Editor ignored a malformed editing_mark_seen: #{inspect(params)}")
    {:noreply, socket}
  end

  # A mark's before and after, open or closed (one at a time).
  defp editor_event("editing_mark_open", %{"key" => key}, socket) when is_binary(key) do
    open = if socket.assigns[:editing_mark_open] == key, do: nil, else: key
    {:noreply, assign(socket, :editing_mark_open, open)}
  end

  defp editor_event("editing_focus", %{"node" => node} = params, socket) when is_binary(node),
    do: {:noreply, move_focus(socket, node, field_param(params["field"]))}

  defp editor_event("editing_focus", params, socket) do
    Logger.warning("TestsLive.Editor ignored editing_focus: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("editing_blur", _params, socket), do: {:noreply, move_focus(socket, nil, nil)}

  # This participant's mouse pointer or text caret, for the others to see.
  defp editor_event("editing_cursor", params, socket) do
    with %{editing: %{pid: pid, participant_id: participant_id}} <- socket.assigns,
         {:ok, kind, position} <- EditingPresence.cursor_params(params) do
      Session.cursor(pid, participant_id, kind, position)
    else
      {:error, reason} ->
        Logger.warning(
          "TestsLive.Editor ignored editing_cursor (#{reason}): #{inspect(params, limit: 20)}"
        )

      _no_session ->
        :ok
    end

    {:noreply, socket}
  end

  # *Start editing*, once nobody else edits: the watcher joins as an
  # editor, then leaves as a watcher.
  defp editor_event(
         "editing_start_editing",
         _params,
         %{
           assigns: %{
             editing: %{} = editing,
             editing_watching: [_ | _] = _names,
             read_only_access: false
           }
         } =
           socket
       ),
       do: start_editing(socket, editing)

  defp editor_event(
         "editing_start_editing",
         _params,
         %{assigns: %{editing: %{} = editing, editing_watching: [], read_only_access: false}} =
           socket
       ),
       do: start_editing(socket, editing)

  defp editor_event("editing_start_editing", _params, socket) do
    Logger.warning("TestsLive.Editor ignored editing_start_editing: not watching")
    {:noreply, socket}
  end

  # The first click on *Take theirs* or *Overwrite* only asks, in the page
  # (never `data-confirm`, which a browser that suppresses dialogs cancels
  # at once).
  defp editor_event("editing_confirm_resolve", %{"choice" => choice}, socket)
       when choice in ["take_theirs", "overwrite"] do
    {:noreply, assign(socket, :editing_confirm, String.to_existing_atom(choice))}
  end

  defp editor_event("editing_confirm_resolve", %{"choice" => "cancel"}, socket),
    do: {:noreply, assign(socket, :editing_confirm, nil)}

  defp editor_event("editing_confirm_resolve", params, socket) do
    Logger.warning("TestsLive.Editor ignored editing_confirm_resolve: #{inspect(params)}")
    {:noreply, socket}
  end

  # *Discard draft*: the first click asks on the draft note's own line.
  defp editor_event("editing_discard_ask", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, true)}

  defp editor_event("editing_discard_cancel", _params, socket),
    do: {:noreply, assign(socket, :editing_discard_confirm, false)}

  # A saved test's draft goes back to the stored test: every participant gets
  # `{:resync, snapshot}`, this one too. A new test's draft is deleted and
  # its session stops: the editor closes. *Discard and close*, in the
  # page's close warning (which is its confirmation), discards the same
  # way and closes either way.
  defp editor_event(event, _params, %{assigns: %{editing: %{} = editing}} = socket)
       when event in ["editing_discard", "editing_discard_close"] do
    new? = editing.key |> elem(2) |> String.starts_with?("new:")
    close? = event == "editing_discard_close"
    socket = assign(socket, :editing_discard_confirm, false)

    case session_call(fn -> Session.discard(editing.pid, editing.participant_id) end) do
      :ok when close? ->
        notify_host(socket, {:test_draft_discarded, "Unsaved changes discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok when new? ->
        notify_host(socket, {:test_draft_discarded, "Draft discarded"})
        {:noreply, assign(socket, :editing, nil)}

      :ok ->
        {:noreply,
         socket
         |> assign(:form_error, nil)
         |> assign(:field_errors, %{})
         |> notify_info("Unsaved changes discarded")}

      {:error, access} when access in [:denied, :unknown] ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        TestWriteAccess.log_refusal("TestsLive.Editor #{event}", user, tenant_id, access)

        {:noreply,
         assign(socket, :form_error, TestWriteAccess.refusal_message(access, "change this test"))}

      {:error, reason} ->
        Logger.error("TestsLive.Editor: discarding the draft failed: #{inspect(reason)}")

        {:noreply,
         socket
         |> assign(:form_error, "The draft was not discarded: try again.")
         |> notify_error("The draft was not discarded")}
    end
  end

  defp editor_event(event, _params, socket)
       when event in ["editing_discard", "editing_discard_close"] do
    Logger.warning("TestsLive.Editor ignored #{event}: not in an editing session")

    if event == "editing_discard_close",
      do: notify_host(socket, {:test_draft_discarded, "Unsaved changes discarded"})

    {:noreply, socket}
  end

  # The stored test changed outside the session: *Take theirs* drops the
  # unsaved edits for it, *Overwrite* saves them over it.
  defp editor_event(
         "editing_take_theirs",
         _params,
         %{assigns: %{editing: %{} = editing}} = socket
       ) do
    case session_call(fn ->
           Session.resolve_divergence(editing.pid, editing.participant_id, :take_theirs)
         end) do
      {:ok, snapshot} ->
        {:noreply,
         socket
         |> take_snapshot(snapshot)
         |> assign(:form_error, nil)
         |> assign(:field_errors, %{})}

      {:error, reason} ->
        Logger.error("TestsLive.Editor: take theirs failed: #{inspect(reason)}")
        {:noreply, assign(socket, :form_error, "The stored test could not be loaded: try again.")}
    end
  end

  defp editor_event("editing_overwrite", _params, %{assigns: %{editing: %{} = editing}} = socket) do
    socket = sync_session(socket)

    case session_call(fn ->
           Session.resolve_divergence(editing.pid, editing.participant_id, :overwrite)
         end) do
      {:ok, %{test_id: id}} ->
        saved(socket, id, false)

      {:error, %Ash.Error.Invalid{} = error} ->
        Logger.error("Failed to save test over the stored one: #{inspect(error)}")
        finish_save({:error, error}, socket.assigns.test, socket)

      {:error, reason} ->
        Logger.error("TestsLive.Editor: overwrite failed: #{inspect(reason)}")
        {:noreply, assign(socket, :form_error, "The test was not saved: #{inspect(reason)}")}
    end
  end

  defp editor_event(event, _params, socket)
       when event in ["editing_take_theirs", "editing_overwrite"] do
    Logger.warning("TestsLive.Editor ignored #{event}: not in an editing session")
    {:noreply, socket}
  end

  defp editor_event("toggle_change_diff", %{"key" => key}, socket) do
    {:noreply,
     update(socket, :editing_change_open, fn open ->
       if MapSet.member?(open, key), do: MapSet.delete(open, key), else: MapSet.put(open, key)
     end)}
  end

  defp editor_event("toggle_activity_all", _params, socket),
    do: {:noreply, update(socket, :editing_activity_all, &(not &1))}

  # Save in an editing session: the editor stays open (`close` comes from
  # the page's *Save and close*).
  defp editor_event(
         "save",
         %{"test" => test_params} = params,
         %{assigns: %{editing: %{}}} = socket
       ) do
    socket = assign(socket, :field_errors, %{})

    case create_access(socket.assigns.test, socket) do
      :granted ->
        session_save(socket, test_params, params["close"] == "true")

      access ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        TestWriteAccess.log_refusal("TestsLive.Editor save", user, tenant_id, access)

        {:noreply,
         assign(socket, :form_error, TestWriteAccess.refusal_message(access, "create tests"))}
    end
  end

  # Only the field the user changed: the form posts every field, and one
  # another participant changed while it had the focus here still holds the
  # old text (`EditorSync.take_posted/3`).
  defp editor_event("validate", %{"test" => test_params} = params, socket) do
    typed = EditorSync.take_posted(test_params, :change, target: params["_target"])
    {:noreply, put_form_params(socket, typed)}
  end

  defp editor_event("validate", _params, socket), do: {:noreply, socket}

  # The layout (`TextMode`): Parallel, the form's columns, or Text. The
  # LayoutAddress hook on the switch writes it into the address.
  defp editor_event("test_layout", %{"layout" => layout}, socket),
    do:
      {:noreply,
       socket
       |> assign(:editor_layout, TextMode.layout(layout))
       |> assign(:editor_layout_pick, TextMode.layout(layout))
       |> assign(:flow_run, nil)
       |> assign_text_ai()}

  # A key pressed in a field that reaches the server only on blur
  # (`TouchedFields`): Save is offered from here on.
  defp editor_event("test_touched", _params, socket),
    do: {:noreply, put_dirty(socket, true)}

  # The canvas (`FlowMode`): a node picked, or its panel closed.
  defp editor_event("select_node", %{"path" => node}, socket) when is_binary(node),
    do: {:noreply, assign(socket, :flow_selected, node)}

  defp editor_event("test_flow_close", _params, socket),
    do: {:noreply, assign(socket, :flow_selected, nil)}

  # The Text layout's editor opened: the text as the working copy is now
  # (the element's first render may be older, and it is never patched), and
  # what completion and hover offer.
  defp editor_event("test_text_open", _params, socket) do
    id = TextMode.dom_id(socket.assigns)

    {:noreply,
     socket
     |> push_event("test_text:set", %{id: id, text: shown_text(socket) || ""})
     |> push_event("test_text:schema", %{id: id, schema: TextMode.schema()})
     |> assign(:text_marks, nil)
     |> assign(:text_unreadable, false)}
  end

  # The text as typed: when it reads, the working copy (the event path then
  # sends it to the session); its errors, or the save check's, back to the
  # browser on their lines.
  defp editor_event("test_text_change", %{"text" => text}, socket) when is_binary(text) do
    socket = assign(socket, :text_typed, text)

    case TextMode.read(text, wanted_doc(socket), socket.assigns.masking) do
      {:ok, doc} ->
        socket = socket |> assign(:text_unreadable, false) |> show_document(doc)
        {:noreply, push_text_diagnostics(socket, TextMode.diagnostics(text, doc, socket.assigns))}

      {:error, diagnostics} ->
        Logger.info(
          "TestsLive.Editor: the text of test #{inspect(Map.get(socket.assigns.test, :id))} " <>
            "does not read: #{Enum.map_join(diagnostics, "; ", & &1.message)}"
        )

        {:noreply, socket |> assign(:text_unreadable, true) |> push_text_diagnostics(diagnostics)}
    end
  end

  defp editor_event("test_text_suggest", params, socket),
    do: TextSuggestions.suggest(socket, params, text_suggestion_opts(socket.assigns))

  # Label event handlers
  defp editor_event("add_label", %{"key" => key, "value" => value}, socket) do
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

  defp editor_event("remove_label", %{"key" => key}, socket) do
    test = socket.assigns.test
    labels = Map.get(test, :labels) || %{}
    updated_labels = Map.delete(labels, key)
    updated_test = Map.put(test, :labels, updated_labels)
    {:noreply, assign(socket, :test, updated_test)}
  end

  # *Convert to script*: the mock's response becomes a Lua script that
  # answers what the stored response answers (`MockScriptStarter`), to be
  # edited from there. A script already there is kept.
  defp editor_event("convert_response_script", _params, socket) do
    test = socket.assigns.test

    if mock?(test) and not response_script?(test) do
      starter =
        MockScriptStarter.starter(%{
          status: starter_status(Map.get(test, :status_code)),
          # Enabled, valid rows only: the map Save stores and the script
          # reads as `res.headers`.
          headers: convert_headers_to_flat_map(Map.get(test, :response_headers), test),
          body: Map.get(test, :response_text_body),
          content_type: response_content_type(test)
        })

      test = Map.put(test, :response_script, starter)

      {:noreply,
       socket
       |> assign(:test, test)
       |> update(:field_errors, &Map.delete(&1, :response_script))}
    else
      Logger.warning(
        "TestsLive.Editor ignored convert_response_script on #{inspect(Map.get(test, :id))}: " <>
          "not a mock without a script"
      )

      {:noreply, socket}
    end
  end

  # *Remove script*: the stored response is served again.
  defp editor_event("remove_response_script", _params, socket) do
    {:noreply,
     socket
     |> update(:test, &Map.put(&1, :response_script, nil))
     |> update(:field_errors, &Map.delete(&1, :response_script))}
  end

  # *Run again*: the preview runs by itself on every change to the script
  # (`follow_script_preview/2`); this runs it on an unchanged one, for a
  # script that reads the clock or the request id.
  defp editor_event("script_preview_run", _params, socket),
    do: {:noreply, refresh_script_preview(socket)}

  # Response header event handlers
  # A new row goes on top. Rows keep their keys (a row another editor has
  # open keeps its DOM id); the order is each row's `"_pos"`
  # (`EditorSync.ordered_headers/1`).
  defp editor_event("add_response_header", _, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :response_headers) || %{}

    new_header = %{
      "id" => EditorSync.new_id("rh-"),
      "name" => "",
      "value" => "",
      "enabled" => true,
      "auto_managed" => false,
      "_pos" => EditorSync.top_pos(headers)
    }

    key =
      headers
      |> Map.keys()
      |> Enum.map(&ConditionEditor.key_number/1)
      |> Enum.max(fn -> -1 end)
      |> Kernel.+(1)
      |> Integer.to_string()

    {:noreply,
     assign(socket, :test, Map.put(test, :response_headers, Map.put(headers, key, new_header)))}
  end

  defp editor_event("remove_response_header", %{"key" => key}, socket) do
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

  defp editor_event("toggle_response_header", %{"key" => key}, socket) do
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

  defp editor_event(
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
  defp editor_event("add_request_header", _, socket) do
    test = socket.assigns.test
    headers = Map.get(test, :request_headers, %{})
    # Add a new empty header
    updated_headers = Map.put(headers, "New-Header", "")
    updated_test = Map.put(test, :request_headers, updated_headers)
    socket = assign(socket, :local_test, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  defp editor_event("remove_request_header", %{"name" => name}, socket) do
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

  defp editor_event(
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

  defp editor_event("update_request_header_value", %{"name" => name, "value" => value}, socket) do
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
  defp editor_event("add_request_query_param", _, socket) do
    test = socket.assigns.test
    params = Map.get(test, :query_params, %{})
    updated_params = Map.put(params, "new_param", "")
    updated_test = Map.put(test, :query_params, updated_params)
    socket = assign(socket, :local_test, updated_test)
    {:noreply, assign(socket, :test, updated_test)}
  end

  defp editor_event("remove_request_query_param", %{"name" => name}, socket) do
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

  defp editor_event(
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

  defp editor_event(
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
  defp editor_event("reveal_masked_value", %{"row" => ref}, socket) do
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

  defp editor_event("hide_masked_value", %{"row" => ref}, socket) do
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

  defp editor_event("override_masked_value", %{"row" => ref}, socket) do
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

  defp editor_event("discard_masked_override", %{"row" => ref}, socket) do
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

  defp editor_event("save", %{"test" => test_params}, socket) do
    Logger.info("[TestEditor.save] ========== SAVE EVENT RECEIVED ==========")
    Logger.info("[TestEditor.save] test_params: #{inspect(test_params)}")

    socket = assign(socket, :field_errors, %{})
    test = socket.assigns.test

    # Saving a test that has no id creates one, which needs the tenant admin
    # or developer role. The role is read again here: the page refuses to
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
  defp editor_event("cancel_body_upload", %{"ref" => ref}, socket) do
    if Enum.any?(socket.assigns.uploads.response_body_file.entries, &(&1.ref == ref)) do
      {:noreply, cancel_upload(socket, :response_body_file, ref)}
    else
      {:noreply, socket}
    end
  end

  defp editor_event("add_condition", params, socket) do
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

  defp editor_event("remove_condition", %{"key" => key}, socket) do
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

  defp editor_event("toggle_condition", %{"key" => key}, socket) do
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

  defp editor_event("add_request_assertion", %{"request_assertion_type" => type}, socket)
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

  defp editor_event("add_request_assertion", _params, socket), do: {:noreply, socket}

  defp editor_event("remove_request_assertion", %{"index" => index_str}, socket) do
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
  defp editor_event("update_condition_operator", params, socket) do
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

  defp editor_event("update_condition", params, socket) do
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
  defp editor_event("set_host_mode", %{"mode" => "any"}, socket) do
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

  defp editor_event("set_host_mode", %{"mode" => "pattern"}, socket) do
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

  defp editor_event("set_host_mode", params, socket) do
    Logger.warning("[TestEditor] set_host_mode called with unknown params: #{inspect(params)}")
    {:noreply, socket}
  end

  defp editor_event("set_exchange_id_input", %{"exchange_id" => exchange_id}, socket) do
    {:noreply, assign(socket, :exchange_id_input, exchange_id)}
  end

  # Update, or Enter in the box (its own form's submit, which carries the
  # input's value).
  defp editor_event("update_exchange_link", params, socket) do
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
                 Alternera.Proxy.HttpExchange,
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
                |> assign(:exchange_data, with_tenant(exchange_data, socket))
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

  defp editor_event("clear_exchange_link", _params, socket) do
    test = socket.assigns.test
    updated_test = Map.put(test, :created_from_request_id, nil)

    # Clear exchange data
    exchange_data = empty_exchange_data()

    Logger.info("[TestEditor] Cleared exchange link")

    socket =
      socket
      |> assign(:test, updated_test)
      |> assign(:exchange_data, with_tenant(exchange_data, socket))

    {:noreply, socket}
  end

  defp editor_event("repopulate_response", _params, socket) do
    test = socket.assigns.test
    exchange_id = Map.get(test, :created_from_request_id)

    if exchange_id do
      case Ash.get(
             Alternera.Proxy.HttpExchange,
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

  defp editor_event("add_assertion", %{"path" => path}, socket) do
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

  defp editor_event("remove_assertion", %{"path" => path, "index" => index_str}, socket) do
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

  defp editor_event("add_assertion_group", %{"path" => path}, socket) do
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

  defp editor_event("remove_assertion_group", %{"path" => path}, socket) do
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

  defp editor_event("toggle_assertion_combinator", %{"path" => path}, socket) do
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

  defp editor_event("toggle_assertion_group_not", %{"path" => path}, socket) do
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

  defp editor_event("toggle_assertion_enabled", %{"path" => path, "index" => index_str}, socket) do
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

  defp editor_event("toggle_assertion_group_enabled", %{"path" => path}, socket) do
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

  defp editor_event("update_assertion_type", params, socket) do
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

  defp editor_event("update_assertion_operator", params, socket) do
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

  defp editor_event("update_assertion_value", params, socket) do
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

  defp editor_event("update_assertion_header_name", params, socket) do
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

  defp editor_event("update_assertion_description", params, socket) do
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

  defp editor_event("update_assertion_json_path", params, socket) do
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

  defp editor_event("update_assertion_schema", params, socket) do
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

  defp editor_event("toggle_normalize_json", %{"path" => path, "index" => index_str}, socket) do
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

  defp editor_event(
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

  defp editor_event("toggle_ignore_rules", _params, socket) do
    {:noreply, assign(socket, :show_ignore_rules, !socket.assigns.show_ignore_rules)}
  end

  # The tabs (`Tabs`): the configuration, and the test's executions and
  # its versions (`History`), read as their tab opens.
  defp editor_event("test_tab", %{"layout" => tab}, socket) do
    saved? = Tabs.saved?(socket.assigns.test)

    case Tabs.tab(tab) do
      :executions when saved? ->
        {:noreply, socket |> assign(:editor_tab, :executions) |> Tabs.load_executions()}

      :history when saved? ->
        {:noreply, socket |> assign(:editor_tab, :history) |> History.enter()}

      :activity ->
        {:noreply, assign(socket, :editor_tab, :activity)}

      _configuration ->
        {:noreply, assign(socket, :editor_tab, :configuration)}
    end
  end

  defp editor_event("test_executions_refresh", _params, socket),
    do: {:noreply, Tabs.load_executions(socket)}

  defp editor_event("test_executions_range", %{"time_range" => range}, socket) do
    user = socket.assigns.current_user
    {:noreply, Tabs.change_window(socket, &FlowExecutions.change_range(&1, range, user))}
  end

  defp editor_event("test_executions_step", %{"dir" => dir}, socket) do
    user = socket.assigns.current_user
    {:noreply, Tabs.change_window(socket, &FlowExecutions.step_range(&1, dir, user))}
  end

  defp editor_event("test_executions_dates", %{"date_from" => from, "date_to" => to}, socket) do
    user = socket.assigns.current_user
    {:noreply, Tabs.change_window(socket, &FlowExecutions.change_dates(&1, from, to, user))}
  end

  defp editor_event("test_executions_page", %{"page" => page}, socket) do
    user = socket.assigns.current_user
    {:noreply, Tabs.change_window(socket, &FlowExecutions.change_page(&1, page, user))}
  end

  defp editor_event("test_executions_address", params, socket),
    do: {:noreply, Tabs.from_address(socket, params)}

  defp editor_event("test_execution_open", %{"id" => id}, socket),
    do: {:noreply, open_execution(socket, id)}

  defp editor_event("test_execution_pick", %{"id" => id}, socket),
    do: {:noreply, assign(socket, :execution_picked, id)}

  defp editor_event("test_history_page", %{"page" => page}, socket),
    do: {:noreply, History.change_page(socket, page)}

  defp editor_event("test_history_pick", %{"revision" => revision}, socket),
    do: {:noreply, History.pick(socket, revision)}

  defp editor_event("test_history_compare", %{"revision" => revision}, socket),
    do: {:noreply, History.compare(socket, revision)}

  defp editor_event("test_history_restore", %{"revision" => revision}, socket),
    do: {:noreply, History.restore(socket, revision)}

  # In an editing session the rules are a field of the draft like any
  # other: a write of its own here would read as a save outside the
  # session, and Save stores them.
  defp editor_event(
         "remove_ignore_rule",
         %{"rule-type" => rule_type, "identifier" => identifier},
         %{assigns: %{editing: %{}}} = socket
       ) do
    test = socket.assigns.test

    rules =
      IgnoreRuleMatcher.remove_ignore_rule(test, rule_type, identifier)

    {:noreply, assign(socket, :test, Map.put(test, :ignored_diff_patterns, rules))}
  end

  defp editor_event(
         "remove_ignore_rule",
         %{"rule-type" => rule_type, "identifier" => identifier},
         socket
       ) do
    alias Alternera.Testing.IgnoreRuleMatcher
    alias Alternera.Testing.Test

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
    notify_host(socket, {:test_canceled})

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
  # An empty input over a field that holds nothing is no change: the form
  # posts every field on every change, and the editing session would log
  # each one as set.
  defp maybe_update_field(test, _key, nil), do: test

  defp maybe_update_field(test, key, "") do
    if is_nil(Map.get(test, key)), do: test, else: Map.put(test, key, "")
  end

  defp maybe_update_field(test, key, value), do: Map.put(test, key, value)

  # A locked body's textarea holds the masked text while the working copy
  # holds the stored one, so what the form posts for it is not an edit.
  # A masked body posted as it was shown (a browser posts a textarea's line
  # breaks as CRLF) is not an edit either.
  defp maybe_update_body(test, field, test_params, socket) do
    posted = test_params[Atom.to_string(field)]

    case body_state(socket.assigns.masking, socket.assigns.body_masking, field) do
      :locked ->
        test

      :masked ->
        if same_text?(posted, get_in(socket.assigns.body_masking, [field, :shown])),
          do: test,
          else: maybe_update_field(test, field, posted)

      _ ->
        maybe_update_field(test, field, posted)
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
      client_id: Map.get(exchange_data, :client_id) || ""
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

  defp prefill_condition(%{"type" => "client"} = condition, defaults, _exchange_data),
    do: Map.put(condition, "value", defaults.client_id)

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
      "concurrency_limit",
      "queue_size",
      "queue_timeout_ms",
      "over_limit_status",
      # Mocks only; `prepare_test_params/1` sends false for any other type.
      "answer_over_pipeline",
      "response_content_encoding",
      # A mock's Lua, run on every serve (`Testing.MockScript`); nil serves
      # the stored response.
      "response_script",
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
                remove_unsaved_body_file(stored.path, tenant_id)
                {:postpone, {:error, error}}
            end

          {:error, reason} ->
            {:postpone, {:error, {:import_failed, reason}}}
        end
      end)

    case consumed do
      [{:error, {:import_failed, {:no_room, message}}}] ->
        {:noreply, assign(socket, :form_error, "The body file #{message}.")}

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
  defp remove_unsaved_body_file(path, tenant_id) do
    case File.rm(path) do
      :ok ->
        StorageUsage.measure_soon(tenant_id)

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
        notify_host(
          socket,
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

  defp mock?(test), do: to_string(Map.get(test, :type)) == "mock"

  # A script the mock runs; "" while it is being retyped counts too, so the
  # field stays on the page.
  defp response_script?(test), do: is_binary(Map.get(test, :response_script))

  # The status *Convert to script* writes: the working copy's, 200 when unset.
  defp starter_status(status) when is_integer(status), do: status
  defp starter_status(_status), do: 200

  # The stored response's content type: the field, else the enabled
  # Content-Type row of the response headers (structured rows or a flat map).
  defp response_content_type(test) do
    case Map.get(test, :response_content_type) do
      type when is_binary(type) and type != "" -> type
      _ -> header_content_type(Map.get(test, :response_headers))
    end
  end

  defp header_content_type(headers) when is_map(headers) do
    Enum.find_value(headers, fn
      {_key, %{"name" => name, "value" => value} = row} when is_binary(name) ->
        if String.downcase(name) == "content-type" and Map.get(row, "enabled", true) != false,
          do: value

      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == "content-type", do: value

      _other ->
        nil
    end)
  end

  defp header_content_type(_headers), do: nil

  defp field_label(:response_headers), do: "Response headers"
  defp field_label(:response_script), do: "Response script"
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
      "File is too large (max #{AlterneraWeb.CoreComponents.format_bytes(@max_body_upload_bytes)})"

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
  # Mocks and spies are matched without the client's groups
  # (`Proxy.ClientGroups` stamps them for pipelines only), and the client
  # conditions are pipeline vocabulary, so scopes are left out with them, as
  # is the key exchange, a pipeline condition too (a request the doors match
  # mocks on carries it, but replay and the recorded exchanges do not).
  defp condition_types,
    do:
      ConditionEditor.match_types(
        header_type: "header",
        client_group: false,
        client_scope: false,
        key_exchange: false
      )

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
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def body_matching_note(assigns) do
    assigns = assign(assigns, :state, body_condition_state(assigns.conditions))

    ~H"""
    <.callout
      :if={@state != :none and not @enabled}
      id={@dom_prefix <> "body-matching-off-note"}
      role="alert"
      kind={:warning}
      size={:sm}
      class="mt-3"
    >
      <:title>
        Body matching is off for this tenant, so this condition never matches and the test never matches.
        <.help_link topic={:body_conditions} />
      </:title>
      <div class="space-y-1">
        <p>
          Turn on
          <.link
            id={@dom_prefix <> "body-matching-settings-link"}
            navigate={~p"/tenants/#{@tenant_id}?tenants_tab=settings"}
            class="font-medium underline"
          >
            Allow body matching
          </.link>
          on the tenant's Settings page to use body conditions.
        </p>
        <p :if={@state == :body_only} id={@dom_prefix <> "body-matching-needs-other-condition"}>
          A body condition also needs at least one other condition (method, host, path, header or query); a test with only body conditions cannot be saved.
        </p>
      </div>
    </.callout>
    <.callout
      :if={@state != :none and @enabled}
      id={@dom_prefix <> "body-matching-cost-note"}
      kind={:info}
      size={:sm}
      class="mt-3"
    >
      <div class="space-y-1">
        <p>
          To evaluate a body condition the proxy holds the request body in memory, up to the tenant's body matching cap ({format_integer(
            @max_bytes
          )} bytes), and the upstream does not see the request until the client has finished sending it.
        </p>
        <p>
          This happens for every request that matches the test's other conditions, so keep those narrow. A body larger than the cap is not matched: the request is forwarded, and this test does not match it.
          <.help_link topic={:body_conditions} />
        </p>
        <p :if={@state == :body_only} id={@dom_prefix <> "body-matching-needs-other-condition"}>
          A body condition needs at least one other condition (method, host, path, header or query); a test with only body conditions cannot be saved.
        </p>
      </div>
    </.callout>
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
    |> update_present("concurrency_limit", &to_integer(&1, nil))
    |> update_present("queue_size", &to_integer(&1, nil))
    |> update_present("queue_timeout_ms", &to_integer(&1, nil))
    |> update_present("over_limit_status", &to_integer(&1, nil))
    |> update_present("answer_over_pipeline", &(&1 in ["true", true]))
    |> only_mock_answers_over_pipeline()
    |> update_present("host_pattern", &blank_to_nil/1)
    |> normalize_content_encoding()
    |> decode_json_fields()
  end

  # Only a mock may answer over a pipeline: the resource refuses true on any
  # other type, so a stale true is sent as false rather than refused.
  defp only_mock_answers_over_pipeline(%{"type" => type} = params)
       when type not in ["mock", :mock] do
    if Map.get(params, "answer_over_pipeline") == true,
      do: Map.put(params, "answer_over_pipeline", false),
      else: params
  end

  defp only_mock_answers_over_pipeline(params), do: params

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
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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

      <%!-- The assertions are one field of the test (`assertions`). --%>
      <div class="relative" data-editing-node="meta" data-editing-field="assertions">
        <EditingPresence.in_field
          collab={@collab}
          node="meta"
          field="assertions"
          class="right-0 -top-5"
        />
        <AlterneraWeb.Components.AssertionBuilder.assertion_builder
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
          dom_prefix={@dom_prefix}
        />
        <.field_errors
          :if={to_string(Map.get(@test, :type)) == "mock"}
          id={@dom_prefix <> "request-assertions-errors"}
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
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def response_assertions_section(assigns) do
    assigns = assign_masking_default(assigns)

    ~H"""
    <div
      :if={to_string(Map.get(@test, :type)) in ["assert", "spy", "probe"]}
      class="relative space-y-4"
      data-editing-node="meta"
      data-editing-field="assertions"
    >
      <EditingPresence.in_field
        collab={@collab}
        node="meta"
        field="assertions"
        class="right-0 -top-5"
      />
      <AlterneraWeb.Components.AssertionBuilder.assertion_builder
        assertions={ensure_assertions_structure(@test)}
        target={@myself}
        exchange_data={@exchange_data}
        masking={@masking}
        dom_prefix={@dom_prefix}
      />
      <.field_errors id={@dom_prefix <> "assertions-errors"} errors={@errors} />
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
  attr :collab, :map, default: nil
  attr :session_errors, :map, default: %{}
  attr :read_only, :boolean, default: false
  attr :script_preview_request, :map, default: nil
  attr :script_preview_result, :any, default: nil
  attr :exchange_data, :map, default: %{}
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def mock_response_section(assigns) do
    assigns =
      assigns
      |> assign(:content_encoding_options, @serve_compressed_options)
      |> assign_masking_default()
      |> assign_body(:response_text_body)
      |> assign(:scripted, is_binary(Map.get(assigns.test, :response_script)))

    ~H"""
    <%!-- A query container: the grids below follow the column's width, not
         the screen's, so they fit beside the canvas as in Parallel. --%>
    <div
      :if={to_string(Map.get(@test, :type)) == "mock"}
      class="@container space-y-4"
    >
      <.callout
        :if={@scripted}
        id={@dom_prefix <> "test-response-script-note"}
        kind={:info}
        size={:sm}
      >
        <:title>The response script answers</:title>
        The script decides what is sent. Status, headers and body it leaves out of its returned table come from the stored response, which it can also read as res.*
      </.callout>
      <div class="grid grid-cols-1 @xs:grid-cols-2 @lg:grid-cols-3 gap-4">
        <div class="relative" data-editing-node="meta" data-editing-field="status_code">
          <EditingPresence.in_field collab={@collab} node="meta" field="status_code" />
          <label
            for={@dom_prefix <> "test_status_code"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Status Code
          </label>
          <input
            type="number"
            id={@dom_prefix <> "test_status_code"}
            name="test[status_code]"
            value={Map.get(@test, :status_code, 200)}
            min="200"
            max="599"
            class="alternera-input w-full"
          />
        </div>

        <div class="relative" data-editing-node="meta" data-editing-field="response_delay_ms">
          <EditingPresence.in_field collab={@collab} node="meta" field="response_delay_ms" />
          <label
            for={@dom_prefix <> "test_response_delay"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Response Delay (ms)
          </label>
          <input
            type="number"
            id={@dom_prefix <> "test_response_delay"}
            name="test[response_delay_ms]"
            value={Map.get(@test, :response_delay_ms, 0)}
            min="0"
            max="60000"
            class="alternera-input w-full"
          />
        </div>

        <div
          class="relative"
          data-editing-node="meta"
          data-editing-field="response_content_encoding"
        >
          <EditingPresence.in_field collab={@collab} node="meta" field="response_content_encoding" />
          <label
            for={@dom_prefix <> "test_response_content_encoding"}
            class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
          >
            Serve compressed as
          </label>
          <select
            id={@dom_prefix <> "test_response_content_encoding"}
            name="test[response_content_encoding]"
            class="alternera-input w-full"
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

      <div>
        <div class="grid grid-cols-1 @xs:grid-cols-2 @2xl:grid-cols-4 gap-4 items-end">
          <div class="relative" data-editing-node="meta" data-editing-field="concurrency_limit">
            <EditingPresence.in_field collab={@collab} node="meta" field="concurrency_limit" />
            <label
              for={@dom_prefix <> "test_concurrency_limit"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Concurrency Limit
            </label>
            <input
              type="number"
              id={@dom_prefix <> "test_concurrency_limit"}
              name="test[concurrency_limit]"
              value={Map.get(@test, :concurrency_limit)}
              min="1"
              max="100000"
              placeholder="No limit"
              class="alternera-input w-full"
            />
          </div>

          <div class="relative" data-editing-node="meta" data-editing-field="queue_size">
            <EditingPresence.in_field collab={@collab} node="meta" field="queue_size" />
            <label
              for={@dom_prefix <> "test_queue_size"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Queue Size
            </label>
            <input
              type="number"
              id={@dom_prefix <> "test_queue_size"}
              name="test[queue_size]"
              value={Map.get(@test, :queue_size)}
              min="0"
              max="10000"
              placeholder="0"
              class="alternera-input w-full"
            />
          </div>

          <div class="relative" data-editing-node="meta" data-editing-field="queue_timeout_ms">
            <EditingPresence.in_field collab={@collab} node="meta" field="queue_timeout_ms" />
            <label
              for={@dom_prefix <> "test_queue_timeout_ms"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Queue Timeout (ms)
            </label>
            <input
              type="number"
              id={@dom_prefix <> "test_queue_timeout_ms"}
              name="test[queue_timeout_ms]"
              value={Map.get(@test, :queue_timeout_ms)}
              min="0"
              max="60000"
              placeholder="30000"
              class="alternera-input w-full"
            />
          </div>

          <div class="relative" data-editing-node="meta" data-editing-field="over_limit_status">
            <EditingPresence.in_field collab={@collab} node="meta" field="over_limit_status" />
            <label
              for={@dom_prefix <> "test_over_limit_status"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
            >
              Over-Limit Status
            </label>
            <input
              type="number"
              id={@dom_prefix <> "test_over_limit_status"}
              name="test[over_limit_status]"
              value={Map.get(@test, :over_limit_status)}
              min="200"
              max="599"
              placeholder="503"
              class="alternera-input w-full"
            />
          </div>
        </div>
        <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
          How many requests this mock answers at once, on each proxy node, counted through the
          response delay. Past it a request waits in the queue, in arrival order, and gets the
          over-limit status when the queue is full or the wait runs out.
        </p>
      </div>

      <div
        class="relative"
        data-editing-node="meta"
        data-editing-field="answer_over_pipeline"
      >
        <EditingPresence.in_field collab={@collab} node="meta" field="answer_over_pipeline" />
        <EnabledSwitch.enabled_switch
          id={@dom_prefix <> "test_answer_over_pipeline"}
          name="test[answer_over_pipeline]"
          checked={Map.get(@test, :answer_over_pipeline) == true}
          read_only={@read_only}
        >
          Also answer requests a pipeline answers itself
        </EnabledSwitch.enabled_switch>
        <p
          id={@dom_prefix <> "test_answer_over_pipeline-help"}
          class="mt-1 text-xs text-gray-500 dark:text-gray-300"
        >
          A Respond or other answer of a pipeline is replaced by this mock's; a failure never is.
        </p>
      </div>

      <.response_headers_section
        test={@test}
        myself={@myself}
        name_suggestions={Map.get(@exchange_data, :response_header_names, [])}
        tenant_id={@tenant_id}
        masking={@masking}
        errors={Map.get(@field_errors, :response_headers, [])}
        collab={@collab}
        session_errors={@session_errors}
        dom_prefix={@dom_prefix}
      />

      <%!-- While the mock has a script, the script is its body: the stored
        body block is left out (and not posted, which keeps the stored body
        as it is: a missing field is no edit) until *Remove script*. --%>
      <div
        :if={@body_file && not @scripted}
        id={@dom_prefix <> "test-response-body-block"}
        class="relative"
        data-editing-node="meta"
        data-editing-field="response_text_body"
      >
        <%!-- On the label line, left of Format. --%>
        <EditingPresence.in_field
          collab={@collab}
          node="meta"
          field="response_text_body"
          class="right-[5.5rem] top-0.5"
        />
        <div class="flex items-center justify-between mb-1">
          <div class="flex items-center gap-3">
            <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
              Response Body
            </label>
            <EditorFind.editor_find
              :if={is_nil(@body_file.error) and @body_file.preview}
              id={@dom_prefix <> "test_response_body_preview_find"}
              target_id={@dom_prefix <> "test_response_body_preview"}
              mode="text"
              placeholder="Find in preview"
              input_class="w-40"
            />
          </div>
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
            <span class="alternera-pill alternera-pill-blue">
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
              {AlterneraWeb.CoreComponents.format_bytes(@body_file.size)} — streamed from disk,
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

          <.scroll_pre
            :if={is_nil(@body_file.error) and @body_file.preview}
            id={@dom_prefix <> "test_response_body_preview"}
            label="Response body preview"
            class="px-3 py-2 m-0 font-mono text-xs max-h-72 whitespace-pre-wrap break-all text-gray-800 dark:text-gray-200"
          >
            {body_file_preview(@body_file, @masking)}
          </.scroll_pre>

          <div
            :if={@body_file.truncated?}
            class="px-3 py-1.5 border-t border-gray-200 dark:border-gray-600 text-xs text-gray-500 dark:text-gray-300"
          >
            Preview only — first {AlterneraWeb.CoreComponents.format_bytes(
              byte_size(@body_file.preview)
            )} of {AlterneraWeb.CoreComponents.format_bytes(@body_file.size)}. The mock serves
            the whole file.
          </div>
        </div>

        <.masked_body_note
          :if={Map.get(@body_file, :masked?, false)}
          id={@dom_prefix <> "test_response_body_preview_masking"}
          ref="body:response_body_file"
          state={body_file_state(@body_file, @masking)}
          myself={@myself}
        />

        <details class="mt-2">
          <summary class="text-xs text-blue-600 dark:text-blue-400 cursor-pointer hover:text-blue-800 dark:hover:text-blue-300">
            Replace body
          </summary>
          <textarea
            id={@dom_prefix <> "test_response_body_replacement"}
            name="test[response_text_body]"
            class="alternera-input mt-2 w-full font-mono h-48 overflow-y-auto resize-y text-xs"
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

      <div
        :if={is_nil(@body_file) and not @scripted}
        id={@dom_prefix <> "test-response-body-block"}
        class="relative"
        data-editing-node="meta"
        data-editing-field="response_text_body"
      >
        <%!-- On the label line, left of Format. --%>
        <EditingPresence.in_field
          collab={@collab}
          node="meta"
          field="response_text_body"
          class="right-[5.5rem] top-0.5"
        />
        <div class="flex items-center justify-between mb-1">
          <div class="flex items-center gap-3">
            <label
              for={@dom_prefix <> "test_response_body"}
              class="block text-sm font-medium text-gray-700 dark:text-gray-300"
            >
              Response Body
            </label>
            <EditorFind.editor_find
              id={@dom_prefix <> "test_response_body_find"}
              target_id={@dom_prefix <> "test_response_body"}
              mode="textarea"
              placeholder="Find in body"
              input_class="w-40"
            />
          </div>
          <%!-- Reformatting rewrites the text around a masked part, which a
               viewer who is shown the body masked cannot save. --%>
          <button
            :if={@body_state in [:plain, :revealed]}
            type="button"
            phx-click={JS.dispatch("prettify-json", to: "##{@dom_prefix}test_response_body")}
            class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
            title="Format JSON, XML, or HTML"
          >
            <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
          </button>
        </div>
        <div class="relative">
          <textarea
            id={@dom_prefix <> "test_response_body"}
            name="test[response_text_body]"
            readonly={@body_state == :locked}
            class={[
              "alternera-input w-full font-mono h-96 overflow-y-auto resize-y text-xs",
              @body_state == :locked && "bg-gray-50 dark:bg-gray-800 cursor-not-allowed"
            ]}
            placeholder="Response body content, served exactly as stored."
            phx-hook="PrettifyJson"
          ><%= @body_text %></textarea>
          <EditorFind.find_mirror for={@dom_prefix <> "test_response_body"} />
        </div>
        <.masked_body_note
          id={@dom_prefix <> "test_response_body_masking"}
          ref="body:response_text_body"
          state={@body_state}
          show_hint={masked_hint?(@body_text)}
          myself={@myself}
        />
        <.field_errors
          id={@dom_prefix <> "test_response_body_errors"}
          errors={Map.get(@field_errors, :response_text_body, [])}
        />

        <.response_body_upload
          upload={@uploads.response_body_file}
          myself={@myself}
        />
      </div>

      <.response_script_field
        test={@test}
        myself={@myself}
        collab={@collab}
        read_only={@read_only}
        errors={Map.get(@field_errors, :response_script, [])}
        preview_request={@script_preview_request}
        preview_result={@script_preview_result}
        dom_prefix={@dom_prefix}
      />
    </div>
    """
  end

  @doc """
  A mock's response script (`Testing.MockScript`): *Convert to script* while
  it has none, else the Lua in the code editor (the LuaEditor hook over the
  textarea, which stays the form's field) and *Remove script*.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :collab, :map, default: nil
  attr :read_only, :boolean, default: false
  attr :errors, :list, default: []
  attr :preview_request, :map, default: nil
  attr :preview_result, :any, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def response_script_field(assigns) do
    assigns = assign(assigns, :script, Map.get(assigns.test, :response_script))

    ~H"""
    <div
      id={@dom_prefix <> "test-response-script"}
      class="relative"
      data-editing-node="meta"
      data-editing-field="response_script"
    >
      <EditingPresence.in_field
        collab={@collab}
        node="meta"
        field="response_script"
        class="right-[7.5rem] top-0.5"
      />
      <div class="flex items-center justify-between mb-1">
        <label
          id={@dom_prefix <> "test_response_script_label"}
          for={@dom_prefix <> "test_response_script"}
          class="block text-sm font-medium text-gray-700 dark:text-gray-300"
        >
          Response script
        </label>
        <EditorFind.editor_find
          :if={is_binary(@script)}
          id={@dom_prefix <> "test_response_script_find"}
          target_id={@dom_prefix <> "test_response_script"}
          placeholder="Find in script"
          input_class="w-40"
          class="ml-3"
        />
        <%!-- Formats the script with StyLua in a Web Worker
          (`lua_format_worker.js`); a line says so when it does not parse. --%>
        <button
          :if={is_binary(@script) and not @read_only}
          type="button"
          id={@dom_prefix <> "test-response-script-format"}
          phx-click={JS.dispatch("code-editor:format", to: "##{@dom_prefix}test_response_script")}
          title="Format the Lua script"
          class="ml-auto text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
        >
          <.icon name="hero-sparkles" class="w-3 h-3 inline mr-1" /> Format
        </button>
        <button
          :if={is_binary(@script)}
          type="button"
          id={@dom_prefix <> "test-response-script-remove"}
          phx-click="remove_response_script"
          phx-target={@myself}
          class="text-xs px-2 py-1 text-red-600 dark:text-red-400 hover:text-red-800 dark:hover:text-red-300 rounded transition-colors"
          title="Serve the stored response again"
        >
          <.icon name="hero-trash" class="w-3 h-3 inline mr-1" /> Remove script
        </button>
      </div>

      <div :if={not is_binary(@script)} class="flex items-center gap-3">
        <button
          type="button"
          id={@dom_prefix <> "test-response-script-convert"}
          phx-click="convert_response_script"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
        >
          <.icon name="hero-code-bracket" class="w-3 h-3" /> Convert to script
        </button>
        <p class="text-xs text-gray-500 dark:text-gray-300">
          Answer from a Lua script that reads the request, starting from this response.
        </p>
      </div>

      <div :if={is_binary(@script)}>
        <%!-- The code editor (LuaEditor, CodeMirror) draws into this element
          and hides the textarea, which stays the form's field: the hook
          writes every edit into it and dispatches the form's change. --%>
        <div id={@dom_prefix <> "test_response_script_cm"} phx-update="ignore" data-lua-editor></div>
        <textarea
          id={@dom_prefix <> "test_response_script"}
          name="test[response_script]"
          phx-hook="LuaEditor"
          data-language="lua_mock"
          data-find="true"
          phx-debounce="500"
          data-editor-parent={@dom_prefix <> "test_response_script_cm"}
          data-editor-src={~p"/assets/js/lua_editor.js"}
          data-format-worker-src={~p"/assets/js/lua_format_worker.js"}
          data-format-error={@dom_prefix <> "test_response_script-format-error"}
          data-format-failed={@dom_prefix <> "test_response_script-format-failed"}
          data-labelled-by={@dom_prefix <> "test_response_script_label"}
          data-read-only={to_string(@read_only)}
          data-fields="[]"
          rows="16"
          spellcheck="false"
          autocomplete="off"
          class="alternera-input w-full font-mono leading-5 resize-y text-xs"
        >{@script}</textarea>
        <p
          id={@dom_prefix <> "test_response_script-format-error"}
          hidden
          class="mt-1 text-xs text-amber-700 dark:text-amber-300"
        >
          Not valid Lua, so it was left as it is.
        </p>
        <p
          id={@dom_prefix <> "test_response_script-format-failed"}
          hidden
          class="mt-1 text-xs text-amber-700 dark:text-amber-300"
        >
          The formatter could not run, so the script was left as it is.
        </p>
        <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
          Runs on every serve; what it returns is the response, and a field it leaves out keeps the stored one.
        </p>
        <.script_preview
          :if={@preview_request}
          request={@preview_request}
          result={@preview_result}
          myself={@myself}
          dom_prefix={@dom_prefix}
        />
      </div>
      <.field_errors id={@dom_prefix <> "test_response_script_errors"} errors={@errors} />
    </div>
    """
  end

  @doc """
  The response script's preview: what the script, as edited, answers the
  request prefilled from the mock's conditions (`script_preview_prefill/1`)
  with. It runs by itself (`follow_script_preview/2`); *Run again* runs it
  on an unchanged script.
  """
  attr :request, :map, required: true
  attr :result, :any, default: nil
  attr :myself, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def script_preview(assigns) do
    ~H"""
    <div
      id={@dom_prefix <> "test-response-script-preview"}
      class="mt-3 border border-gray-200 dark:border-gray-700 rounded-md"
    >
      <div class="flex items-center justify-between gap-2 px-3 py-2">
        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Preview</span>
        <button
          type="button"
          id={@dom_prefix <> "test-response-script-preview-run"}
          phx-click="script_preview_run"
          phx-target={@myself}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs gap-1"
          title="Run the script again on the same request"
        >
          <.icon name="hero-arrow-path" class="w-3 h-3" /> Run again
        </button>
      </div>
      <div class="px-3 pb-3 space-y-2">
        <p
          id={@dom_prefix <> "test-response-script-preview-request"}
          class="font-mono text-xs text-gray-500 dark:text-gray-400 break-all"
          title="The request the preview ran on, from the mock's conditions. Nothing is recorded and store writes are skipped."
        >
          {script_preview_request_line(@request)}
        </p>

        <div :if={@result} id={@dom_prefix <> "test-response-script-preview-result"} class="space-y-2">
          <.callout :if={match?({:error, _}, @result)} kind={:error} size={:sm}>
            <:title>Preview could not run</:title>
            {elem(@result, 1)}
          </.callout>
          <.script_preview_response
            :if={match?({:ok, _}, @result)}
            response={elem(@result, 1)}
            dom_prefix={@dom_prefix}
          />
        </div>
      </div>
    </div>
    """
  end

  # `GET orders.mock.test/orders/1?a=1 · NAME: value`: the request the
  # preview ran on, on one line.
  defp script_preview_request_line(request) do
    query = if request["query"] in [nil, ""], do: "", else: "?" <> request["query"]
    target = "#{request["method"]} #{request["host"]}#{request["path"]}#{query}"

    headers =
      (request["headers"] || "")
      |> String.split(["\r\n", "\n"], trim: true)

    body =
      case request["body"] do
        body when is_binary(body) and body != "" -> ["body #{byte_size(body)} bytes"]
        _ -> []
      end

    Enum.join([target | headers] ++ body, " · ")
  end

  attr :response, :map, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp script_preview_response(assigns) do
    ~H"""
    <.callout :if={@response.outcome == :failed} kind={:error} size={:sm}>
      <:title>The script failed ({@response.status})</:title>
      <span class="font-mono text-xs whitespace-pre-wrap break-all">{body_preview_text(@response.body)}</span>
    </.callout>
    <div class="flex flex-wrap items-center gap-2 text-xs">
      <span
        id={@dom_prefix <> "test-response-script-preview-status"}
        class="font-mono font-semibold text-gray-900 dark:text-white"
      >
        {@response.status}
      </span>
      <span
        :if={@response.outcome == :ok}
        class="alternera-pill alternera-pill-green px-1.5"
      >
        ok
      </span>
      <span
        :if={@response.outcome == :skipped}
        class="alternera-pill alternera-pill-gray px-1.5"
      >
        stored body
      </span>
      <span
        :if={@response.outcome == :failed}
        class="alternera-pill alternera-pill-red px-1.5"
      >
        failed
      </span>
      <span :if={@response.ms} class="text-gray-500 dark:text-gray-300">
        {@response.ms} ms
      </span>
    </div>
    <ul
      :if={@response.headers != []}
      id={@dom_prefix <> "test-response-script-preview-headers-out"}
      class="font-mono text-xs text-gray-700 dark:text-gray-300 break-all"
    >
      <li :for={{name, value} <- @response.headers}>
        <span class="text-gray-500 dark:text-gray-400">{name}:</span> {value}
      </li>
    </ul>
    <div class="flex justify-end">
      <EditorFind.editor_find
        id={@dom_prefix <> "test-response-script-preview-body-find"}
        target_id={@dom_prefix <> "test-response-script-preview-body"}
        mode="text"
        placeholder="Find in body"
        input_class="w-40"
      />
    </div>
    <.scroll_pre
      id={@dom_prefix <> "test-response-script-preview-body"}
      label="Response body preview"
      class="m-0 px-3 py-2 border border-gray-200 dark:border-gray-700 rounded-md font-mono text-xs max-h-72 whitespace-pre-wrap break-all text-gray-800 dark:text-gray-200"
    >
      {body_preview_text(@response.body)}
    </.scroll_pre>
    """
  end

  # The enable checkbox sits in front of the name input, so it has no label of
  # its own; name it after the header once there is a name.
  # The name may be anything a stored test holds: only a non-empty string
  # is spelled out.
  defp response_header_toggle_label(name) when is_binary(name) and name != "",
    do: "Send header " <> name

  defp response_header_toggle_label(_name), do: "Send this header"

  # A header row's name in the command palette, which tells its Remove
  # header and fields from the other rows' by it: the header's name, or its
  # place while the name is empty.
  defp header_scope(header, key) do
    case Map.get(header, "name", "") do
      name when is_binary(name) and name != "" -> name
      _empty -> "header #{key}"
    end
  end

  defp auto_managed_header_label(name) when is_binary(name) and name != "",
    do: "Auto-managed header #{name}, cannot be enabled"

  defp auto_managed_header_label(_name), do: "Auto-managed header, cannot be enabled"

  defp body_preview_text({:text, text}), do: text
  defp body_preview_text({:file, size}), do: "Stored file body (#{size} bytes), not loaded"
  defp body_preview_text({:binary, size}), do: "binary, #{size} bytes"

  # The preview runs when the editor opens on a mock that has a script; on
  # every update after that (`update/2` fires on every keystroke) it is left
  # to `follow_script_preview/2`.
  defp assign_script_preview(socket, reset?) do
    if reset? or not Map.has_key?(socket.assigns, :script_preview_request),
      do: refresh_script_preview(socket),
      else: socket
  end

  # What the preview reads from the working copy: when any of it changes,
  # the preview runs again.
  @script_preview_inputs [
    :type,
    :response_script,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_body_file_path,
    :response_content_type,
    :response_content_encoding,
    :conditions,
    :host_pattern
  ]

  defp script_preview_inputs(test) when is_map(test), do: Map.take(test, @script_preview_inputs)
  defp script_preview_inputs(_test), do: nil

  defp follow_script_preview(socket, before) do
    if is_map(socket.assigns[:test]) and script_preview_inputs(socket.assigns.test) != before,
      do: refresh_script_preview(socket),
      else: socket
  end

  # The request is prefilled from the working copy on every run, so a
  # condition edited since is picked up. A mock without a script has no
  # preview.
  defp refresh_script_preview(socket) do
    test = socket.assigns.test

    if mock?(test) and response_script?(test) do
      socket = assign(socket, :script_preview_request, script_preview_prefill(test))
      assign(socket, :script_preview_result, run_script_preview(socket))
    else
      socket
      |> assign(:script_preview_request, nil)
      |> assign(:script_preview_result, nil)
    end
  end

  # The path names the exact one first: an `equals` path (its query too,
  # for `equals_with_query`), then a template, filled with its parameters'
  # own names (`/orders/{id}` gives `/orders/id`, so `req.path_params.id`
  # is `"id"`), then a URL condition's path, else `/`.
  defp script_preview_prefill(test) do
    conditions = preview_conditions(Map.get(test, :conditions))
    url = Enum.find_value(conditions, &preview_url_condition/1)
    {path, query} = preview_target(conditions, url)

    %{
      "method" => Enum.find_value(conditions, "GET", &preview_method/1),
      "path" => path,
      "query" => query,
      "host" => preview_host(Map.get(test, :host_pattern)) || (url && url.host) || "",
      "headers" => conditions |> Enum.flat_map(&preview_header/1) |> Enum.join("\n"),
      "body" => Enum.find_value(conditions, "", &preview_request_body/1)
    }
  end

  # `{path, query}` in the order above; `url` is the URL condition, or nil.
  defp preview_target(conditions, url) do
    target = Enum.find_value(conditions, &preview_path/1) || %{path: nil, query: nil}
    url = url || %{path: nil, query: nil}

    {target.path || preview_template_path(conditions) || url.path || "/",
     target.query || url.query || ""}
  end

  # The enabled conditions that are not negated (a negated one names what
  # the request must not be), in position order, from the map the editor
  # keeps or a list.
  defp preview_conditions(conditions) do
    list =
      case conditions do
        conditions when is_map(conditions) ->
          conditions |> Enum.sort_by(&preview_position(elem(&1, 0))) |> Enum.map(&elem(&1, 1))

        conditions when is_list(conditions) ->
          conditions

        _ ->
          []
      end

    Enum.filter(
      list,
      &(is_map(&1) and Map.get(&1, "enabled", true) not in [false, "false"] and
          not Matching.negated?(&1))
    )
  end

  defp preview_position(key) do
    case Integer.parse(to_string(key)) do
      {position, ""} -> {0, position, ""}
      _ -> {1, 0, to_string(key)}
    end
  end

  defp preview_method(%{"type" => "method", "value" => method})
       when is_binary(method) and method != "",
       do: String.upcase(method)

  defp preview_method(_condition), do: nil

  defp preview_path(
         %{"type" => "path", "operator" => "equals_with_query", "pattern" => "/" <> _} = condition
       ) do
    case String.split(condition["pattern"], "?", parts: 2) do
      [path, query] -> %{path: path, query: query}
      [path] -> %{path: path, query: nil}
    end
  end

  defp preview_path(%{"type" => "path", "pattern" => "/" <> _ = path} = condition),
    do: if(preview_equals?(condition), do: %{path: path, query: nil})

  defp preview_path(_condition), do: nil

  # The same template `MockScript` reads `req.path_params` from
  # (`PathParams.template/1`); one that does not parse names no path.
  defp preview_template_path(conditions) do
    with template when is_binary(template) <- PathParams.template(conditions),
         {:ok, segments} <- PathTemplate.parse(template) do
      "/" <>
        Enum.map_join(segments, "/", fn
          {:literal, literal} -> literal
          {:param, name} -> name
        end)
    else
      _ -> nil
    end
  end

  # A body the mock's `request_body` condition matches: an `equals` or
  # `contains` value is one; a regex names none.
  defp preview_request_body(%{"type" => "request_body", "operator" => operator, "value" => value})
       when operator in ~w(equals contains) and is_binary(value),
       do: value

  defp preview_request_body(_condition), do: nil

  defp preview_header(%{"type" => type, "field" => name, "value" => value} = condition)
       when type in ["header", "headers"] and is_binary(name) and name != "" do
    if Map.get(condition, "operator") == "equals", do: ["#{name}: #{value}"], else: []
  end

  defp preview_header(_condition), do: []

  defp preview_equals?(condition),
    do: Map.get(condition, "operator", "equals") in ~w(equals exact equals_without_query)

  defp preview_url_condition(%{"type" => "url", "pattern" => pattern} = condition)
       when is_binary(pattern) and pattern != "" do
    with true <- preview_equals?(condition),
         %URI{path: "/" <> _ = path} = uri <- URI.parse(pattern) do
      %{path: path, query: uri.query, host: uri.host}
    else
      _ -> nil
    end
  end

  defp preview_url_condition(_condition), do: nil

  defp preview_host(pattern) when is_binary(pattern) do
    if HostPatternField.kind(pattern) == :exact and
         not HostPatternField.any_host_pattern?(pattern),
       do: String.trim(pattern)
  end

  defp preview_host(_pattern), do: nil

  # The working copy as Save would store it (its response header rows
  # flattened by `convert_headers_to_flat_map/2`, the function Save uses),
  # answering the prefilled request. A crash is logged and shown, never lost.
  defp run_script_preview(socket) do
    %{test: test, script_preview_request: sample, tenant_id: tenant_id} = socket.assigns

    mock =
      Map.put(test, :response_headers, convert_headers_to_flat_map(test.response_headers, test))

    {:ok, response} = TestExecutor.preview_mock(mock, preview_request(sample), tenant_id)

    # What the script answered is shown as a recorded response would be
    # to this viewer: it may have read a file-backed body off disk as
    # stored, or put a masked value under another name.
    scope = MaskingAccess.scope(socket.assigns[:current_user], tenant_id)
    {:ok, response |> masked_preview(tenant_id, scope) |> preview_display()}
  rescue
    error ->
      Logger.error(
        "TestsLive.Editor script preview failed for test #{inspect(Map.get(socket.assigns.test, :id))}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, "The preview could not run: #{Exception.message(error)}"}
  end

  defp preview_request(sample) do
    path =
      if String.starts_with?(sample["path"], "/"), do: sample["path"], else: "/" <> sample["path"]

    host = String.trim(sample["host"])

    headers =
      sample["headers"]
      |> String.split(["\r\n", "\n"], trim: true)
      |> Enum.flat_map(fn line ->
        case String.split(line, ":", parts: 2) do
          [name, value] when name != "" ->
            [{String.downcase(String.trim(name)), String.trim(value)}]

          _ ->
            []
        end
      end)
      |> Map.new()

    headers = if host != "", do: Map.put_new(headers, "host", host), else: headers

    %{
      method: String.upcase(sample["method"]),
      path: path,
      query_string: sample["query"],
      headers: headers,
      body: sample["body"],
      host: host,
      client_ip: "127.0.0.1"
    }
  end

  defp masked_preview(response, _tenant_id, :unmasked), do: response

  defp masked_preview(response, tenant_id, scope) do
    headers =
      response.headers
      |> Map.new(fn {name, value} ->
        {to_string(name), if(is_list(value), do: Enum.join(value, ", "), else: to_string(value))}
      end)
      |> DataMasker.shown_headers(tenant_id, scope)

    body =
      case response.body do
        body when is_binary(body) -> DataMasker.shown_body(body, tenant_id, scope)
        other -> other
      end

    %{response | headers: headers, body: body}
  end

  defp preview_display(response) do
    metadata = Map.get(response, :metadata) || %{}

    %{
      status: response.status_code,
      outcome: Map.get(metadata, :response_script),
      ms:
        case Map.get(metadata, :response_script_us) do
          us when is_integer(us) -> Float.round(us / 1000, 1)
          _ -> nil
        end,
      headers:
        response.headers
        |> Enum.map(fn {name, value} ->
          {to_string(name),
           if(is_list(value), do: Enum.join(value, ", "), else: to_string(value))}
        end)
        |> Enum.sort(),
      body: preview_body(response.body)
    }
  end

  defp preview_body({:stream_file, _path, size}), do: {:file, size}
  defp preview_body(nil), do: {:text, ""}

  defp preview_body(body) when is_binary(body) do
    cond do
      not String.valid?(body) ->
        {:binary, byte_size(body)}

      # Re-indented as it is, not decoded and encoded again: a map would
      # sort the keys, and the order the script wrote them is what is sent.
      match?({:ok, _}, Jason.decode(body)) ->
        {:text, Jason.Formatter.pretty_print(body)}

      true ->
        {:text, body}
    end
  end

  defp preview_body(body), do: {:text, inspect(body)}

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
          Replaces the response body on save, whatever its size. Max {AlterneraWeb.CoreComponents.format_bytes(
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
            ({AlterneraWeb.CoreComponents.format_bytes(entry.client_size)})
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
  attr :collab, :map, default: nil
  attr :session_errors, :map, default: %{}
  attr :name_suggestions, :list, default: [], doc: "the linked exchange's response header names"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
            |> JS.dispatch("scroll-to-top", to: "##{@dom_prefix}response-headers-list")
          }
          class="text-xs px-2 py-1 text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:bg-blue-50 dark:hover:bg-blue-900/20 rounded transition-colors"
        >
          <.icon name="hero-plus" class="w-3 h-3 inline mr-1" /> Add Header
        </button>
      </div>

      <div
        id={@dom_prefix <> "response-headers-list"}
        phx-hook="ScrollToTop"
        class="space-y-2 max-h-96 overflow-y-auto"
      >
        <div
          :for={
            %{key: key, header: header, sensitive?: sensitive?} = row <-
              header_rows(Map.get(@test, :response_headers, %{}), @masking, @tenant_id)
          }
          id={"#{@dom_prefix}response-header-#{key}"}
          data-palette-scope={header_scope(header, key)}
          data-editing-node={header["id"]}
          data-editing-field={header["id"] && "header"}
          class={[
            "relative p-2 rounded border transition-all duration-200",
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
                  aria-label={auto_managed_header_label(Map.get(header, "name", ""))}
                  class="alternera-check cursor-not-allowed"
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
                aria-label={response_header_toggle_label(Map.get(header, "name", ""))}
                class="alternera-check cursor-pointer"
              />
            <% end %>

            <.suggest_input
              id={"#{@dom_prefix}response-header-name-#{key}"}
              value={Map.get(header, "name", "")}
              suggestions={@name_suggestions}
              wrapper_class="flex-1"
              phx-blur="update_response_header"
              phx-value-key={key}
              phx-value-field="name"
              phx-target={@myself}
              placeholder="Header-Name"
              aria-label="Response header name"
              class={[
                "alternera-input-sm w-full",
                Map.get(header, "name", "") != "" &&
                  !valid_header_name?(Map.get(header, "name", "")) && "alternera-input-error"
              ]}
              title={
                if Map.get(header, "name", "") != "" &&
                     !valid_header_name?(Map.get(header, "name", "")),
                   do: "Invalid or illegal header name",
                   else: ""
              }
            />

            <span class="text-gray-500 dark:text-gray-400" aria-hidden="true">:</span>

            <MaskedValue.masked_value
              :if={row.state == :masked}
              id={"#{@dom_prefix}response-header-value-#{key}"}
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
                id={"#{@dom_prefix}response-header-value-#{key}"}
                aria-label="Response header value"
                class={[
                  "alternera-input-sm w-full",
                  (sensitive? or row.state == :open) &&
                    "pr-8 border-amber-400 dark:border-amber-500"
                ]}
              />
              <button
                :if={sensitive?}
                type="button"
                phx-hook="TogglePasswordVisibility"
                id={"#{@dom_prefix}toggle-response-header-#{key}"}
                data-target={"#{@dom_prefix}response-header-value-#{key}"}
                class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                title="Toggle visibility"
              >
                <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
                <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
              </button>
              <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
                <MaskedValue.open_control
                  id={"#{@dom_prefix}response-header-value-#{key}"}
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
          <EditingPresence.in_field
            collab={@collab}
            node={header["id"]}
            field="header"
            class="right-8 -top-2"
            overlay
          />
          <.field_errors
            id={"#{@dom_prefix}response-header-#{key}-session-errors"}
            errors={session_errors_for(@session_errors, header["id"])}
          />
        </div>

        <%= if Map.get(@test, :response_headers, %{}) == %{} do %>
          <div class="text-sm text-gray-500 dark:text-gray-300 text-center py-4">
            No headers defined. Click "Add Header" to add one.
          </div>
        <% end %>
      </div>
      <.field_errors id={@dom_prefix <> "response-headers-errors"} errors={@errors} />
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
        class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0 gap-1"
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
  Renders the basic fields section: Test ID, Connected Exchange, Environment, Name, Description.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :available_environments, :list, required: true
  attr :exchange_id_input, :string, default: ""
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
          <.copy_button
            id={"#{@dom_prefix}copy-test-id-editor-#{@test.id}"}
            text={@test.id}
            title="Copy test ID to clipboard"
          />
        </div>
      </div>
    <% end %>

    <%!-- Connected Exchange --%>
    <div
      class="relative bg-gray-50 dark:bg-gray-800 rounded-lg p-3 border border-gray-200 dark:border-gray-700"
      data-editing-node="meta"
      data-editing-field="created_from_request_id"
    >
      <EditingPresence.in_field
        collab={@collab}
        node="meta"
        field="created_from_request_id"
        class="right-2 top-2"
      />
      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
        Connected Exchange
      </label>
      <%= if Map.get(@test, :created_from_request_id) do %>
        <div class="flex items-center gap-2 mb-2">
          <span class="text-sm text-gray-600 dark:text-gray-300 font-mono flex-1 truncate">
            {Map.get(@test, :created_from_request_id)}
          </span>
          <%!-- Keyed on the exchange, not the test: a test seeded from an exchange
               but not yet saved carries a `created_from_request_id` and no `id`
               at all, and `@test.id` raised on it. --%>
          <.copy_button
            id={"#{@dom_prefix}copy-exchange-id-#{Map.get(@test, :created_from_request_id)}"}
            text={Map.get(@test, :created_from_request_id)}
            title="Copy exchange ID"
          />
          <%!-- The exchange opens as a tab beside the editor's (`item_link`). --%>
          <.item_link
            id={@dom_prefix <> "test-linked-exchange-show"}
            item={"exchange:#{Map.get(@test, :created_from_request_id)}"}
            title="Show this exchange in a Workbench tab"
            class="alternera-btn alternera-btn-outline alternera-btn-xs shrink-0"
          >
            Show
          </.item_link>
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
          id={@dom_prefix <> "test-exchange-id-input"}
          form={@dom_prefix <> "test-linked-exchange-form"}
          placeholder="Paste Exchange ID"
          value={@exchange_id_input}
          phx-change="set_exchange_id_input"
          phx-target={@myself}
          name="exchange_id"
          class="alternera-input-sm flex-1"
        />
        <div class="flex gap-2">
          <button
            type="button"
            phx-click="update_exchange_link"
            phx-target={@myself}
            class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm flex-1 sm:flex-none"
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
    <div
      :if={Alternera.Licensing.feature_enabled?(:environments)}
      class="relative"
      data-editing-node="meta"
      data-editing-field="environment_id"
    >
      <EditingPresence.in_field collab={@collab} node="meta" field="environment_id" />
      <label
        for={@dom_prefix <> "test_environment_id"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        Environment
      </label>
      <select
        id={@dom_prefix <> "test_environment_id"}
        name="test[environment_id]"
        class="alternera-input w-full"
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
    <div class="relative" data-editing-node="meta" data-editing-field="name">
      <EditingPresence.in_field collab={@collab} node="meta" field="name" />
      <label
        for={@dom_prefix <> "test_name"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        Name
      </label>
      <input
        type="text"
        id={@dom_prefix <> "test_name"}
        name="test[name]"
        value={Map.get(@test, :name, "")}
        required
        class="alternera-input w-full"
        placeholder="Enter test name"
      />
    </div>

    <%!-- Hidden type input --%>
    <input type="hidden" name="test[type]" value={to_string(Map.get(@test, :type, "mock"))} />

    <%!-- Description Field --%>
    <div class="relative" data-editing-node="meta" data-editing-field="description">
      <EditingPresence.in_field collab={@collab} node="meta" field="description" />
      <label
        for={@dom_prefix <> "test_description"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        Description
      </label>
      <textarea
        id={@dom_prefix <> "test_description"}
        name="test[description]"
        rows="2"
        class="alternera-input w-full"
        placeholder="Describe what this test does"
      ><%= Map.get(@test, :description, "") %></textarea>
    </div>
    """
  end

  @doc """
  Renders the priority field - not shown for probe tests.
  """
  attr :test, :map, required: true
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def priority_method_section(assigns) do
    ~H"""
    <div
      :if={to_string(Map.get(@test, :type)) != "probe"}
      class="relative"
      data-editing-node="meta"
      data-editing-field="priority"
    >
      <EditingPresence.in_field collab={@collab} node="meta" field="priority" />
      <label
        for={@dom_prefix <> "test_priority"}
        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
      >
        Priority
      </label>
      <input
        type="number"
        id={@dom_prefix <> "test_priority"}
        name="test[priority]"
        value={Map.get(@test, :priority, 100)}
        min="1"
        max="1000"
        required
        class="alternera-input w-full max-w-xs"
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
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
      id_prefix={@dom_prefix <> "test-host"}
      input_id={@dom_prefix <> "test_host_pattern"}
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
  Renders the Enabled switch for the heading (`EnabledSwitch`).

  An off switch posts `"false"` through the switch's hidden companion:
  `prepare_test_params/1` defaults a missing "enabled" to true, so without
  it, switching a test off saved it as enabled anyway.
  """
  attr :test, :map, required: true
  attr :read_only, :boolean, required: true
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def enabled_switch(assigns) do
    ~H"""
    <div class="relative" data-editing-node="meta" data-editing-field="enabled">
      <EditingPresence.in_field collab={@collab} node="meta" field="enabled" />
      <EnabledSwitch.enabled_switch
        id={@dom_prefix <> "test_enabled"}
        name="test[enabled]"
        checked={Map.get(@test, :enabled, true) != false}
        read_only={@read_only}
        off_note={off_note(@test)}
      />
    </div>
    """
  end

  # A simulation can choose a mock that is off to answer its calls.
  defp off_note(%{type: type, tenant_id: tenant_id})
       when type in [:mock, "mock"] and is_binary(tenant_id) do
    if TenantFeatures.on?(tenant_id, :simulator),
      do: "answers only simulations that choose it",
      else: "matches no traffic"
  end

  defp off_note(_test), do: "matches no traffic"

  @doc """
  Renders the labels editor for adding/removing key:value labels.
  """
  attr :test, :map, required: true
  attr :myself, :any, required: true
  attr :collab, :map, default: nil
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
            <span
              data-editing-node="labels"
              data-editing-field={key}
              class="alternera-pill alternera-pill-round alternera-pill-indigo relative gap-1"
            >
              <EditingPresence.in_field
                collab={@collab}
                node="labels"
                field={key}
                class="left-0 -top-4"
                overlay
              />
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

      <div
        class="flex gap-2"
        id={@dom_prefix <> "add-label-row"}
        phx-hook="AddLabel"
        data-target={@myself}
      >
        <input
          type="text"
          data-role="key"
          placeholder="Key"
          class="alternera-input-sm flex-1"
        />
        <input
          type="text"
          data-role="value"
          placeholder="Value"
          class="alternera-input-sm flex-1"
        />
        <button
          type="button"
          data-role="add"
          class="alternera-btn alternera-btn-primary alternera-btn-sm text-sm"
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
  attr :collab, :map, default: nil
  attr :exchange_data, :map, default: %{}
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
          <div class="relative" data-editing-node="meta" data-editing-field="target_url">
            <EditingPresence.in_field collab={@collab} node="meta" field="target_url" />
            <.variable_input
              id={@dom_prefix <> "test_target_url"}
              name="test[target_url]"
              value={Map.get(@test, :target_url, "")}
              label="Target URL"
              placeholder="https://api.example.com/endpoint or {{BASE_URL}}/path"
              variables={@available_variables}
              class="w-full px-3 py-2"
              required
            />
            <.field_errors
              id={@dom_prefix <> "test_target_url_errors"}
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
            <div class="relative" data-editing-node="meta" data-editing-field="target_method">
              <EditingPresence.in_field collab={@collab} node="meta" field="target_method" />
              <label
                for={@dom_prefix <> "test_target_method"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                HTTP Method
              </label>
              <.http_method_select
                id={@dom_prefix <> "test_target_method"}
                name="test[target_method]"
                value={Map.get(@test, :target_method) || "GET"}
              />
            </div>

            <div class="relative" data-editing-node="meta" data-editing-field="timeout_ms">
              <EditingPresence.in_field collab={@collab} node="meta" field="timeout_ms" />
              <label
                for={@dom_prefix <> "test_timeout_ms"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
              >
                Timeout (ms)
              </label>
              <input
                type="number"
                id={@dom_prefix <> "test_timeout_ms"}
                name="test[timeout_ms]"
                value={Map.get(@test, :timeout_ms, 30000)}
                min="1000"
                max="300000"
                class="alternera-input w-full"
                placeholder="30000"
              />
            </div>
          </div>

          <%!-- Request Headers --%>
          <.probe_request_headers
            test={@test}
            myself={@myself}
            name_suggestions={Map.get(@exchange_data, :request_header_names, [])}
            tenant_id={@tenant_id}
            masking={@masking}
            errors={Map.get(@field_errors, :request_headers, [])}
            collab={@collab}
            dom_prefix={@dom_prefix}
          />

          <%!-- Query Parameters --%>
          <.probe_query_params
            test={@test}
            myself={@myself}
            name_suggestions={Map.get(@exchange_data, :query_param_names, [])}
            tenant_id={@tenant_id}
            masking={@masking}
            errors={Map.get(@field_errors, :query_params, [])}
            collab={@collab}
            dom_prefix={@dom_prefix}
          />

          <%!-- Request Body --%>
          <div class="relative" data-editing-node="meta" data-editing-field="request_text_body">
            <EditingPresence.in_field collab={@collab} node="meta" field="request_text_body" />
            <div class="flex items-center gap-3 mb-1">
              <label
                for={@dom_prefix <> "test_request_body"}
                class="block text-sm font-medium text-gray-700 dark:text-gray-300"
              >
                Request Body
              </label>
              <EditorFind.editor_find
                id={@dom_prefix <> "test_request_body_find"}
                target_id={@dom_prefix <> "test_request_body"}
                mode="textarea"
                placeholder="Find in body"
                input_class="w-40"
              />
            </div>
            <div class="relative">
              <textarea
                id={@dom_prefix <> "test_request_body"}
                name="test[request_text_body]"
                rows="4"
                readonly={@body_state == :locked}
                class={[
                  "alternera-input w-full font-mono text-sm",
                  has_variable?(@body_text) &&
                    "border-purple-400 dark:border-purple-500 bg-purple-50 dark:bg-purple-900/20",
                  @body_state == :locked && "cursor-not-allowed"
                ]}
                placeholder="Request body content (optional). Use {{VARIABLE}} for substitution."
              ><%= @body_text %></textarea>
              <EditorFind.find_mirror for={@dom_prefix <> "test_request_body"} />
            </div>
            <.masked_body_note
              id={@dom_prefix <> "test_request_body_masking"}
              ref="body:request_text_body"
              state={@body_state}
              show_hint={masked_hint?(@body_text)}
              myself={@myself}
            />
            <.field_errors
              id={@dom_prefix <> "test_request_body_errors"}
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
  attr :collab, :map, default: nil
  attr :name_suggestions, :list, default: [], doc: "the linked exchange's request header names"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def probe_request_headers(assigns) do
    # The linked exchange's names first, then the common request headers.
    assigns =
      assigns
      |> assign_masking_default()
      |> assign(:header_names, HeaderSuggestions.names(:request, assigns.name_suggestions))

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
          data-editing-node="request_headers"
          data-editing-field={name}
          class="relative flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-700 rounded border border-gray-200 dark:border-gray-600"
        >
          <EditingPresence.in_field
            collab={@collab}
            node="request_headers"
            field={name}
            class="right-8 -top-2"
            overlay
          />
          <.suggest_input
            id={"#{@dom_prefix}header-name-#{name_id(name)}"}
            value={name}
            suggestions={@header_names}
            wrapper_class="flex-1"
            phx-blur="update_request_header_name"
            phx-value-old-name={name}
            phx-target={@myself}
            placeholder="Header-Name"
            class="alternera-input-sm w-full"
          />
          <MaskedValue.masked_value
            :if={row.state == :masked}
            id={"#{@dom_prefix}header-value-#{name}"}
            ref={row.ref}
            masking={@masking}
            target={@myself}
            class="flex-1"
          />
          <div :if={row.state != :masked} class="flex-1 relative">
            <.suggest_input
              type={if sensitive?, do: "password", else: "text"}
              value={row.value}
              suggestions={HeaderSuggestions.values(:request, name)}
              phx-blur="update_request_header_value"
              phx-value-name={name}
              phx-target={@myself}
              placeholder={
                if(row.state == :open and not @masking.permitted,
                  do: "Enter a new value (stored value hidden)",
                  else: "value"
                )
              }
              id={"#{@dom_prefix}header-value-#{name}"}
              class={[
                "alternera-input-sm w-full",
                (sensitive? or row.state == :open) && "pr-8 border-amber-400 dark:border-amber-500"
              ]}
            />
            <button
              :if={sensitive?}
              type="button"
              phx-hook="TogglePasswordVisibility"
              id={"#{@dom_prefix}toggle-header-#{name}"}
              data-target={"#{@dom_prefix}header-value-#{name}"}
              class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
              title="Toggle visibility"
            >
              <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
              <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
            </button>
            <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
              <MaskedValue.open_control
                id={"#{@dom_prefix}header-value-#{name}"}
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
            class="alternera-icon-btn text-red-500 hover:text-red-700 hover:bg-red-50 dark:hover:bg-red-900/20"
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
      <.field_errors id={@dom_prefix <> "request-headers-errors"} errors={@errors} />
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
  attr :collab, :map, default: nil
  attr :name_suggestions, :list, default: [], doc: "the linked exchange's query parameter names"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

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
          data-editing-node="query_params"
          data-editing-field={name}
          class="relative flex items-center gap-2 p-2 bg-gray-50 dark:bg-gray-700 rounded border border-gray-200 dark:border-gray-600"
        >
          <EditingPresence.in_field
            collab={@collab}
            node="query_params"
            field={name}
            class="right-8 -top-2"
            overlay
          />
          <.suggest_input
            id={"#{@dom_prefix}query-param-name-#{name_id(name)}"}
            value={name}
            suggestions={@name_suggestions}
            wrapper_class="flex-1"
            phx-blur="update_request_query_param_name"
            phx-value-old-name={name}
            phx-target={@myself}
            placeholder="param_name"
            class="alternera-input-sm w-full"
          />
          <MaskedValue.masked_value
            :if={row.state == :masked}
            id={"#{@dom_prefix}query-param-value-#{name}"}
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
              id={"#{@dom_prefix}query-param-value-#{name}"}
              class={[
                "alternera-input-sm w-full",
                (sensitive? or row.state == :open) && "pr-8 border-amber-400 dark:border-amber-500"
              ]}
            />
            <button
              :if={sensitive?}
              type="button"
              phx-hook="TogglePasswordVisibility"
              id={"#{@dom_prefix}toggle-query-param-#{name}"}
              data-target={"#{@dom_prefix}query-param-value-#{name}"}
              class="absolute inset-y-0 right-0 flex items-center pr-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
              title="Toggle visibility"
            >
              <.icon name="hero-eye-slash" class="w-4 h-4 eye-closed" />
              <.icon name="hero-eye" class="w-4 h-4 eye-open hidden" />
            </button>
            <div :if={row.state == :open} class="absolute inset-y-0 right-0 flex items-center pr-1">
              <MaskedValue.open_control
                id={"#{@dom_prefix}query-param-value-#{name}"}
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
            class="alternera-icon-btn text-red-500 hover:text-red-700 hover:bg-red-50 dark:hover:bg-red-900/20"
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
      <.field_errors id={@dom_prefix <> "query-params-errors"} errors={@errors} />
    </div>
    """
  end

  defp exchange_not_found?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  defp exchange_not_found?(_error), do: false

  # The preview's tenant rides with its exchange, so a json_schema
  # assertion's registry schemas are read for it (`AssertionBuilder`
  # `evaluate_assertion_live/2`, `Testing.AssertionSchemas`).
  defp with_tenant(exchange_data, socket) when is_map(exchange_data),
    do: Map.put(exchange_data, :tenant_id, socket.assigns[:tenant_id])

  defp with_tenant(exchange_data, _socket), do: exchange_data
end
