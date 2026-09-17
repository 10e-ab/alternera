defmodule ReactiveProxy.Testing.ProbeExecutor do
  @moduledoc """
  Executes probe-type tests through the proxy and validates responses.

  Probe tests send HTTP requests through the proxy at localhost:8888,
  which allows them to trigger mocks and get recorded in traffic logs.
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Proxy.InternalAuth
  alias ReactiveProxy.Testing.Assertions.Evaluator
  alias ReactiveProxy.Testing.AuthHeaderWriter
  alias ReactiveProxy.Testing.AuthHostMatcher
  alias ReactiveProxy.Testing.AuthTokenCache
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.TestExecutor
  alias ReactiveProxy.Testing.VariableSubstitutor

  # Distinct failure marker for host-auth token acquisition failures so the
  # execution record (and tests) can identify them (025 FR-019).
  @auth_token_fetch_failed "auth_token_fetch_failed"

  @proxy_host "127.0.0.1"
  @default_timeout 30_000

  # Known HTTP methods (RFC 9110 + RFC 5789) - prevents atom table exhaustion
  # Req accepts only lowercase method atoms (:get, :post, ...) — an uppercase
  # atom raises ArgumentError inside Req and fails the probe.
  @known_methods %{
    "GET" => :get,
    "HEAD" => :head,
    "POST" => :post,
    "PUT" => :put,
    "DELETE" => :delete,
    "CONNECT" => :connect,
    "OPTIONS" => :options,
    "TRACE" => :trace,
    "PATCH" => :patch
  }

  @doc """
  Executes a request test and records the results.

  Options:
  - :triggered_by - :manual (default) or :scheduled
  - :actor - the actor performing the operation (for Ash)
  - :scenario_execution_id - ID of the scenario execution (if run as part of scenario)
  - :environment_id - ID of the environment to use for variable substitution (nil = global only)

  Returns {:ok, test_execution} on success, {:error, reason} on failure.
  """
  def execute(%Test{} = test, tenant_id, opts \\ []) do
    triggered_by = Keyword.get(opts, :triggered_by, :manual)
    actor = Keyword.get(opts, :actor)
    scenario_execution_id = Keyword.get(opts, :scenario_execution_id)
    # A scenario run passes its own environment (nil for the global-only
    # run); a manual or scheduled run uses the one chosen in the editor.
    environment_id = Keyword.get(opts, :environment_id, test.environment_id)
    timeout = test.timeout_ms || @default_timeout

    # Load variables for the specified environment (or global only if nil)
    variables = VariableSubstitutor.load_variables(tenant_id, environment_id)

    # Substitute variables in test configuration
    case substitute_test_config(test, variables) do
      {:ok, substituted_test, variables_used} ->
        execute_with_substituted_config(
          test,
          substituted_test,
          tenant_id,
          environment_id,
          variables,
          variables_used,
          triggered_by,
          actor,
          scenario_execution_id,
          timeout
        )

      {:error, :missing_variable, missing_var} ->
        # Create a failed execution record for missing variable
        create_missing_variable_execution(
          test,
          tenant_id,
          environment_id,
          missing_var,
          triggered_by,
          actor,
          scenario_execution_id
        )
    end
  end

  defp execute_with_substituted_config(
         original_test,
         substituted_test,
         tenant_id,
         environment_id,
         variables,
         variables_used,
         triggered_by,
         actor,
         scenario_execution_id,
         timeout
       ) do
    Logger.info(
      "[ProbeExecutor] Executing probe test #{original_test.id} (#{original_test.name}) to #{substituted_test.target_url}"
    )

    case apply_host_auth(original_test, substituted_test, tenant_id, environment_id) do
      {:ok, authed_test} ->
        run_substituted_request(
          original_test,
          authed_test,
          tenant_id,
          environment_id,
          variables,
          variables_used,
          triggered_by,
          actor,
          scenario_execution_id,
          timeout
        )

      {:error, detail} ->
        # Token acquisition failed: the probe MUST NOT be sent unauthorized.
        create_auth_failure_execution(
          original_test,
          tenant_id,
          environment_id,
          detail,
          triggered_by,
          actor,
          scenario_execution_id
        )
    end
  end

  defp run_substituted_request(
         original_test,
         substituted_test,
         tenant_id,
         environment_id,
         variables,
         variables_used,
         triggered_by,
         actor,
         scenario_execution_id,
         timeout
       ) do
    request_sent_at = DateTime.utc_now()
    start_time = System.monotonic_time(:microsecond)

    result =
      try do
        execute_request(substituted_test, tenant_id, timeout, scenario_execution_id)
      catch
        kind, reason ->
          Logger.error("[ProbeExecutor] Request failed with #{kind}: #{inspect(reason)}")

          {:error, :error, "Request failed: #{inspect(reason)}"}
      end

    response_received_at = DateTime.utc_now()
    execution_duration_us = System.monotonic_time(:microsecond) - start_time

    {execution_result, assertion_results, failure_reason, response_snapshot} =
      case result do
        {:ok, response} ->
          evaluate_response(original_test, response, variables, tenant_id)

        {:error, :timeout, message} ->
          {:timeout, %{}, message, %{}}

        {:error, :error, message} ->
          {:error, %{}, message, %{}}
      end

    # Create the test execution record
    execution_attrs = %{
      tenant_id: tenant_id,
      test_id: original_test.id,
      scenario_execution_id: scenario_execution_id,
      environment_id: environment_id,
      variables_used: variables_used,
      match_type: :conditions,
      matched_conditions: %{},
      execution_type: :probe,
      execution_result: execution_result,
      assertion_results: assertion_results,
      failure_reason: failure_reason,
      execution_duration_us: execution_duration_us,
      response_time_us: execution_duration_us,
      request_snapshot: response_snapshot,
      triggered_by: triggered_by,
      request_sent_at: request_sent_at,
      response_received_at: response_received_at
    }

    case Ash.create(TestExecution, execution_attrs,
           tenant: tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, execution} ->
        # Update the test's last execution info
        update_test_execution_status(original_test, execution_result, actor)

        # Note: Mock/spy executions are now linked to scenario_execution_id at creation time
        # via the REACTIVE-PROXY-SCENARIO-EXECUTION-ID header (recorded synchronously)

        # Broadcast execution result to LiveView
        Phoenix.PubSub.broadcast(
          ReactiveProxy.PubSub,
          "tenant:#{tenant_id}:tests",
          {:test_execution, execution.test_id, execution.execution_result}
        )

        {:ok, execution}

      {:error, error} ->
        Logger.error("[ProbeExecutor] Failed to create execution record: #{inspect(error)}")
        {:error, error}
    end
  end

  defp execute_request(test, tenant_id, timeout, scenario_execution_id) do
    url = test.target_url
    method = Map.get(@known_methods, String.upcase(test.target_method || "GET"), :get)

    # Build headers with identification
    base_headers =
      (test.request_headers || %{})
      |> Map.put("REACTIVE-PROXY-REQUEST-TEST-ID", test.id)

    # Add scenario execution ID if present (to link mock executions)
    headers =
      if scenario_execution_id do
        Map.put(base_headers, "REACTIVE-PROXY-SCENARIO-EXECUTION-ID", scenario_execution_id)
      else
        base_headers
      end
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    # Build request body
    body = get_request_body(test)

    # Attribute the probe to the test's tenant via a single-use loopback token
    # (`Proxy-Authorization: Internal <token>`). Loopback IP auth would attribute
    # the probe to whoever owns 127.0.0.1, not the test's tenant. Sent via Mint's
    # `:proxy_headers` so it rides the CONNECT for https and the absolute-form
    # request for http; the proxy consumes it and never forwards it upstream.
    token = InternalAuth.issue(tenant_id, record_exchange: true)

    # Configure Req to use proxy
    # Use decode_body: false to get raw response body as string
    # (Req auto-decodes JSON to maps otherwise, breaking our assertions)
    req_opts = [
      method: method,
      url: url,
      headers: headers,
      body: body,
      connect_options:
        [
          proxy: {:http, @proxy_host, HttpProxyServer.bound_port(), []},
          proxy_headers: [{"proxy-authorization", "Internal " <> token}],
          timeout: timeout
        ] ++ inner_tls_opts(url),
      receive_timeout: timeout,
      retry: false,
      decode_body: false
    ]

    case Req.request(req_opts) do
      {:ok, response} ->
        Logger.debug(
          "[ProbeExecutor] Response received: status=#{response.status}, " <>
            "body_type=#{typeof(response.body)}, body_size=#{body_size(response.body)}"
        )

        {:ok, response}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout, "Request timed out after #{timeout}ms"}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error, :error, "Transport error: #{inspect(reason)}"}

      {:error, error} ->
        {:error, :error, "Request failed: #{inspect(error)}"}
    end
  end

  # The inner TLS (through the CONNECT tunnel) terminates at the proxy's forged
  # MITM leaf, which can never verify against public roots — skip verification.
  # This is only safe because the proxy FORCES interception of internal traffic
  # (`Connect.should_intercept_connect?/3` returns true for `method: "internal"`
  # regardless of the tenant's ignored_hosts/record_selected config), so this
  # request can never fall through to a raw passthrough tunnel where verify_none
  # would apply to the real upstream and expose the injected credentials. The
  # real upstream certificate is verified on the proxy→upstream leg per the
  # tenant's `ssl_verification_mode`. TLS-only options would error on the
  # plain-TCP transport, so add them only for https.
  defp inner_tls_opts("https://" <> _rest), do: [transport_opts: [verify: :verify_none]]
  defp inner_tls_opts(_url), do: []

  defp get_request_body(test) do
    cond do
      test.request_text_body && test.request_text_body != "" ->
        test.request_text_body

      test.request_binary_body ->
        test.request_binary_body

      test.request_body_file_path ->
        # Goes through BodyStorage rather than File.read/1 so the storage-root
        # containment check applies: the column is API-writable and the content
        # is about to be sent to the test's (also API-set) target_url.
        case BodyStorage.retrieve_body(%{
               storage_type: :file,
               file_path: test.request_body_file_path
             }) do
          {:ok, content} ->
            content

          {:error, reason} ->
            Logger.warning(
              "[ProbeExecutor] Failed to read request body file #{test.request_body_file_path}: #{inspect(reason)}"
            )

            nil
        end

      true ->
        nil
    end
  end

  defp evaluate_response(test, response, variables, tenant_id) do
    # Build response map for evaluator
    # Keys must match what assertions expect:
    # - :status (StatusCodeAssertion)
    # - :response_text_body (ResponseBodyAssertion)
    # - :headers (ResponseHeaderAssertion)
    # - :response_time_us (ResponseTimeAssertion)
    response_map = %{
      status: response.status,
      headers: Map.new(response.headers),
      response_text_body: response.body,
      response_time_us: 0
    }

    # Build response snapshot for debugging
    response_snapshot = %{
      status_code: response.status,
      headers: Map.new(response.headers),
      body_preview: truncate_body(response.body, 1000)
    }

    # Evaluate assertions if any (with variable substitution)
    # Probes assert like any other test, so the tenant's global ignore paths
    # apply here too.
    case Evaluator.evaluate(test.assertions, %{}, response_map,
           variables: variables,
           global_ignore_fields: TestExecutor.tenant_assertion_ignore_patterns(tenant_id)
         ) do
      {:success, details} ->
        {:success, details, nil, response_snapshot}

      {:failure, details} ->
        failure_reason = build_failure_reason(details)
        {:failure, details, failure_reason, response_snapshot}
    end
  end

  defp truncate_body(body, max_length) when is_binary(body) do
    if String.valid?(body) do
      if String.length(body) > max_length do
        String.slice(body, 0, max_length) <> "..."
      else
        body
      end
    else
      "[Binary data: #{byte_size(body)} bytes]"
    end
  end

  defp truncate_body(_, _), do: nil

  defp build_failure_reason(details) do
    failed_assertions =
      (details[:assertions] || [])
      |> Enum.filter(fn a -> a[:passed] == false end)
      |> Enum.map(fn a ->
        reason = a[:reason] || "Assertion failed"
        type = a[:assertion_type] || "unknown"
        "#{type}: #{reason}"
      end)

    case failed_assertions do
      [] -> "Assertion group failed"
      reasons -> Enum.join(reasons, "; ")
    end
  end

  defp update_test_execution_status(test, result, actor) do
    update_attrs = %{
      last_executed_at: DateTime.utc_now(),
      last_execution_status: result
    }

    case Ash.update(test, update_attrs, actor: actor) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("[ProbeExecutor] Failed to update test execution status: #{inspect(error)}")

        :error
    end
  end

  defp typeof(value) when is_binary(value), do: "binary"
  defp typeof(value) when is_map(value), do: "map"
  defp typeof(value) when is_list(value), do: "list"
  defp typeof(nil), do: "nil"
  defp typeof(_), do: "other"

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(_), do: 0

  # Substitute variables in test configuration (url, headers, body)
  defp substitute_test_config(test, variables) do
    all_placeholders = collect_all_placeholders(test)

    case find_missing_variable(all_placeholders, variables) do
      {:missing, var} ->
        {:error, :missing_variable, var}

      :ok ->
        substituted_test = apply_substitutions(test, variables)
        variables_used = build_variables_used_map(all_placeholders, variables)
        {:ok, substituted_test, variables_used}
    end
  end

  defp collect_all_placeholders(test) do
    VariableSubstitutor.extract_variables(test.target_url || "") ++
      extract_map_placeholders(test.request_headers) ++
      VariableSubstitutor.extract_variables(test.request_text_body || "")
  end

  defp find_missing_variable(placeholders, variables) do
    case Enum.find(Enum.uniq(placeholders), &(not Map.has_key?(variables, &1))) do
      nil -> :ok
      var -> {:missing, var}
    end
  end

  defp apply_substitutions(test, variables) do
    substituted_url = VariableSubstitutor.substitute(test.target_url || "", variables)

    substituted_headers =
      VariableSubstitutor.substitute_map(test.request_headers || %{}, variables)

    substituted_body = VariableSubstitutor.substitute(test.request_text_body || "", variables)

    %{
      test
      | target_url: substituted_url,
        request_headers: substituted_headers,
        request_text_body: if(substituted_body == "", do: nil, else: substituted_body)
    }
  end

  defp build_variables_used_map(placeholders, variables) do
    placeholders
    |> Enum.uniq()
    |> Enum.map(&mask_variable_value(&1, variables))
    |> Map.new()
  end

  defp mask_variable_value(var, variables) do
    case Map.get(variables, var) do
      %{value: _value, is_secret: true} -> {var, "••••••••"}
      %{value: value} -> {var, value}
      _ -> {var, nil}
    end
  end

  # Extract variable placeholders from map values
  defp extract_map_placeholders(nil), do: []

  defp extract_map_placeholders(map) when is_map(map) do
    map
    |> Enum.flat_map(fn
      {_key, value} when is_binary(value) ->
        VariableSubstitutor.extract_variables(value)

      _ ->
        []
    end)
  end

  # Host-bound authorization (025): when the probe's substituted target host
  # matches an enabled AuthProfile, ensure a valid token and inject it into the
  # Authorization header (preserving any existing header-name casing). Returns
  # the (possibly header-updated) test, or an error detail when token
  # acquisition fails so the caller can fail the probe loudly (FR-016/017/019).
  defp apply_host_auth(test, substituted_test, tenant_id, environment_id) do
    if host_auth_enabled?(test) do
      host = AuthHostMatcher.host_of(substituted_test.target_url || "")

      case AuthHostMatcher.match(tenant_id, host) do
        {:ok, profile} ->
          ensure_and_inject(substituted_test, tenant_id, profile, environment_id)

        :nomatch ->
          {:ok, substituted_test}
      end
    else
      {:ok, substituted_test}
    end
  end

  defp host_auth_enabled?(%Test{use_host_auth: false}), do: false
  defp host_auth_enabled?(_test), do: true

  defp ensure_and_inject(substituted_test, tenant_id, profile, environment_id) do
    case AuthTokenCache.ensure_token(tenant_id, profile, environment_id) do
      {:ok, %{token: token, header_prefix: prefix}} ->
        headers =
          AuthHeaderWriter.put_authorization(
            substituted_test.request_headers || %{},
            AuthHeaderWriter.header_value(prefix, token)
          )

        {:ok, %{substituted_test | request_headers: headers}}

      {:error, %{detail: detail}} ->
        {:error, detail}
    end
  end

  # Create a failed execution record when host-auth token acquisition fails.
  # Logged at warning, not error: the cause is always tenant configuration (bad
  # client credentials, wrong token_url), which an operator reading logs/error.log
  # cannot act on -- and a scheduled probe retries every minute, so error level here
  # floods the log until the tenant fixes their own profile. The tenant-visible
  # signal is the :error execution record and the PubSub broadcast below.
  defp create_auth_failure_execution(
         test,
         tenant_id,
         environment_id,
         detail,
         triggered_by,
         actor,
         scenario_execution_id
       ) do
    Logger.warning(
      "[ProbeExecutor] Host-auth token acquisition failed for test #{test.id} (#{test.name}): #{detail}"
    )

    now = DateTime.utc_now()

    execution_attrs = %{
      tenant_id: tenant_id,
      test_id: test.id,
      scenario_execution_id: scenario_execution_id,
      environment_id: environment_id,
      variables_used: %{},
      match_type: :conditions,
      matched_conditions: %{},
      execution_type: :probe,
      execution_result: :error,
      assertion_results: %{},
      failure_reason: "#{@auth_token_fetch_failed}: #{detail}",
      execution_duration_us: 0,
      response_time_us: 0,
      request_snapshot: %{},
      triggered_by: triggered_by,
      request_sent_at: now,
      response_received_at: now
    }

    case Ash.create(TestExecution, execution_attrs,
           tenant: tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, execution} ->
        update_test_execution_status(test, :error, actor)

        Phoenix.PubSub.broadcast(
          ReactiveProxy.PubSub,
          "tenant:#{tenant_id}:tests",
          {:test_execution, execution.test_id, execution.execution_result}
        )

        {:ok, execution}

      {:error, error} ->
        Logger.error("[ProbeExecutor] Failed to create execution record: #{inspect(error)}")
        {:error, error}
    end
  end

  # Create a failed execution record when a variable is missing.
  # Logged at warning, not error: the cause is always tenant configuration (a
  # variable that is unset or typo'd in the test), which an operator reading
  # logs/error.log cannot act on -- and a scheduled probe retries every minute, so
  # error level here floods the log until the tenant fixes their own test. The
  # tenant-visible signal is the :error execution record and the PubSub broadcast below.
  defp create_missing_variable_execution(
         test,
         tenant_id,
         environment_id,
         missing_var,
         triggered_by,
         actor,
         scenario_execution_id
       ) do
    Logger.warning(
      "[ProbeExecutor] Missing variable '#{missing_var}' in test #{test.id} (#{test.name})"
    )

    now = DateTime.utc_now()

    execution_attrs = %{
      tenant_id: tenant_id,
      test_id: test.id,
      scenario_execution_id: scenario_execution_id,
      environment_id: environment_id,
      variables_used: %{},
      match_type: :conditions,
      matched_conditions: %{},
      execution_type: :probe,
      execution_result: :error,
      assertion_results: %{},
      failure_reason: "Missing variable: {{#{missing_var}}}",
      execution_duration_us: 0,
      response_time_us: 0,
      request_snapshot: %{},
      triggered_by: triggered_by,
      request_sent_at: now,
      response_received_at: now
    }

    case Ash.create(TestExecution, execution_attrs,
           tenant: tenant_id,
           actor: ReactiveProxy.SystemActor.new()
         ) do
      {:ok, execution} ->
        update_test_execution_status(test, :error, actor)

        Phoenix.PubSub.broadcast(
          ReactiveProxy.PubSub,
          "tenant:#{tenant_id}:tests",
          {:test_execution, execution.test_id, execution.execution_result}
        )

        {:ok, execution}

      {:error, error} ->
        Logger.error("[ProbeExecutor] Failed to create execution record: #{inspect(error)}")
        {:error, error}
    end
  end
end
