defmodule Alternera.Testing.ProbeExecutor do
  @moduledoc """
  Executes probe-type tests through the proxy and validates responses.

  Probe tests send HTTP requests through the proxy at localhost:8888,
  which allows them to trigger mocks and get recorded in traffic logs.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.DataRedactor
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Testing.Assertions.Evaluator
  alias Alternera.Testing.AssertionSchemas
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.ExecutionScopeRedaction
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestExecutor
  alias Alternera.Testing.Variable
  alias Alternera.Testing.VariableSubstitutor
  alias Alternera.VariablePlaceholders

  # Distinct failure marker for host-auth token acquisition failures so the
  # execution record (and tests) can identify them (025 FR-019).
  @auth_token_fetch_failed "auth_token_fetch_failed"

  @default_timeout 30_000

  # Known HTTP methods (RFC 9110 + RFC 5789). An unrecognized method falls back
  # to GET rather than being forwarded verbatim, so a malformed `target_method`
  # can never reach the wire.
  @known_methods ~w(GET HEAD POST PUT DELETE CONNECT OPTIONS TRACE PATCH)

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
    {variables, secret_keys} =
      VariableSubstitutor.load_variables_with_secrets(tenant_id, environment_id)

    # Substitute variables in test configuration
    case substitute_test_config(test, variables, secret_keys) do
      {:ok, substituted_test, variables_used} ->
        execute_with_substituted_config(
          test,
          substituted_test,
          tenant_id,
          environment_id,
          {variables, secret_keys},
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
         variables_and_secrets,
         variables_used,
         triggered_by,
         actor,
         scenario_execution_id,
         timeout
       ) do
    # The URL as written: the substituted one can hold a secret variable.
    Logger.info(
      "[ProbeExecutor] Executing probe test #{original_test.id} (#{original_test.name}) to " <>
        DataRedactor.redact_url_query(original_test.target_url, tenant_id)
    )

    # One trace for the probe and the token fetch it may need, so the two
    # recorded exchanges are found together (`Proxy.TraceContext`). Neither
    # is the other's parent: the token is fetched first.
    trace_id = Uniq.UUID.uuid7()

    case apply_host_auth(original_test, substituted_test, tenant_id, environment_id, trace_id) do
      {:ok, authed_test} ->
        run_substituted_request(
          original_test,
          authed_test,
          tenant_id,
          environment_id,
          variables_and_secrets,
          variables_used,
          triggered_by,
          actor,
          scenario_execution_id,
          timeout: timeout,
          trace_id: trace_id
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
         variables_and_secrets,
         variables_used,
         triggered_by,
         actor,
         scenario_execution_id,
         request_opts
       ) do
    request_sent_at = DateTime.utc_now()
    start_time = System.monotonic_time(:microsecond)

    result =
      try do
        execute_request(substituted_test, tenant_id, request_opts, scenario_execution_id)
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
          evaluate_response(original_test, response, variables_and_secrets, tenant_id)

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
           actor: Alternera.SystemActor.new()
         ) do
      {:ok, execution} ->
        # Update the test's last execution info
        update_test_execution_status(original_test, execution_result, actor)

        # Note: Mock/spy executions are now linked to scenario_execution_id at creation time
        # via the ALTERNERA-SCENARIO-EXECUTION-ID header (recorded synchronously)

        # Broadcast execution result to LiveView
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          "tenant:#{tenant_id}:tests",
          {:test_execution, execution.test_id, execution.execution_result}
        )

        {:ok, execution}

      {:error, error} ->
        Logger.error("[ProbeExecutor] Failed to create execution record: #{inspect(error)}")
        {:error, error}
    end
  end

  # `request_opts`: `:timeout`, and `:trace_id`, the trace the probe's
  # exchange is recorded in.
  defp execute_request(test, tenant_id, request_opts, scenario_execution_id) do
    timeout = Keyword.fetch!(request_opts, :timeout)

    url = test.target_url
    method = known_method(test.target_method)

    # Build headers with identification
    base_headers =
      (test.request_headers || %{})
      |> Map.put("ALTERNERA-REQUEST-TEST-ID", test.id)

    # Add scenario execution ID if present (to link mock executions)
    headers =
      if scenario_execution_id do
        Map.put(base_headers, "ALTERNERA-SCENARIO-EXECUTION-ID", scenario_execution_id)
      else
        base_headers
      end
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    # Build request body
    body = get_request_body(test)

    # Attribute the probe to the test's tenant via a single-use loopback token
    # (`Proxy-Authorization: Internal <token>`). Loopback IP auth would attribute
    # the probe to whoever owns 127.0.0.1, not the test's tenant. The token, the
    # proxy dial and the inner-TLS posture all live in `InternalHttpClient`.
    case InternalHttpClient.request(method, url, headers, body,
           tenant_id: tenant_id,
           record_exchange: true,
           redaction: true,
           trace_id: Keyword.get(request_opts, :trace_id),
           timeout: timeout
         ) do
      {:ok, response} ->
        Logger.debug(
          "[ProbeExecutor] Response received: status=#{response.status}, " <>
            "body_type=#{typeof(response.body)}, body_size=#{body_size(response.body)}"
        )

        {:ok, response}

      {:error, :timeout} ->
        {:error, :timeout, "Request timed out after #{timeout}ms"}

      {:error, reason} ->
        {:error, :error, InternalHttpClient.format_error(reason)}
    end
  end

  defp known_method(method) do
    upcased = String.upcase(method || "GET")
    if upcased in @known_methods, do: upcased, else: "GET"
  end

  # Mint returns response headers as a `[{name, value}]` list with duplicates
  # intact; the assertion layer expects the `%{name => [values]}` shape Req
  # produced (`Req.Fields.new_without_normalize_with_duplicates/1`). Grouping
  # rather than `Map.new/1` keeps multi-value headers — `set-cookie` above all
  # — which `Map.new/1` would silently collapse to the last one. Names arrive
  # already lowercased from `Mint.Core.Headers.lower_raw/1`.
  defp group_headers(headers) do
    Enum.group_by(headers, fn {name, _value} -> name end, fn {_name, value} -> value end)
  end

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

  defp evaluate_response(test, response, {variables, secret_keys}, tenant_id) do
    # Build response map for evaluator
    # Keys must match what assertions expect:
    # - :status (StatusCodeAssertion)
    # - :response_text_body (ResponseBodyAssertion)
    # - :headers (ResponseHeaderAssertion)
    # - :response_time_us (ResponseTimeAssertion)
    headers = group_headers(response.headers)

    response_map = %{
      status: response.status,
      headers: headers,
      response_text_body: response.body,
      response_time_us: 0
    }

    # Evaluate assertions if any (with variable substitution)
    # Probes assert like any other test, so the tenant's global ignore paths
    # apply here too.
    # Registry schemas as live traffic reads them (`AssertionSchemas`).
    assertions = AssertionSchemas.resolve(test.assertions, tenant_id, :live)

    {result, details} =
      Evaluator.evaluate(assertions, %{}, response_map,
        variables: variables,
        # An assertion that takes a secret reports its reference only.
        secret_keys: secret_keys,
        global_ignore_fields: TestExecutor.tenant_assertion_ignore_patterns(tenant_id)
      )

    # Judged on the real response; the execution, the failure reason and a
    # scenario's step, which is built from the execution, keep what the
    # exchange's redaction leaves.
    {details, headers, body} =
      ExecutionScopeRedaction.probe_response(
        details,
        headers,
        response.body,
        redaction_scope(test, tenant_id, response, headers)
      )

    response_snapshot = %{
      status_code: response.status,
      headers: headers,
      body_preview: truncate_body(body, 1000)
    }

    failure_reason = if result == :failure, do: build_failure_reason(details)
    {result, details, failure_reason, response_snapshot}
  end

  # The scope the probe's exchange was recorded with: the tenant's lists and
  # what the pipelines it went through add. When the proxy did not say what
  # they add, the execution keeps no value of the answer. (A stand-in for the
  # client says nothing at all: no pipeline ran.)
  defp redaction_scope(test, tenant_id, response, headers) do
    case Map.get(response, :redaction, {:ok, %{}}) do
      {:ok, directives} ->
        DataRedactor.scope(tenant_id, directives)

      :unknown ->
        Logger.warning(
          "[ProbeExecutor] The proxy did not say what the pipelines of probe #{test.id} redact, " <>
            "so its execution keeps no header or body of the answer"
        )

        DataRedactor.scope(tenant_id, %{
          redact_headers: Map.keys(headers),
          redact_response_body: ["(?s).+"]
        })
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
  defp substitute_test_config(test, variables, secret_keys) do
    all_placeholders = collect_all_placeholders(test)

    case find_missing_variable(all_placeholders, variables) do
      {:missing, var} ->
        {:error, :missing_variable, var}

      :ok ->
        substituted_test = apply_substitutions(test, variables)
        variables_used = build_variables_used_map(all_placeholders, variables, secret_keys)
        {:ok, substituted_test, variables_used}
    end
  end

  defp collect_all_placeholders(test) do
    VariablePlaceholders.extract_variables(test.target_url || "") ++
      extract_map_placeholders(test.request_headers) ++
      VariablePlaceholders.extract_variables(test.request_text_body || "")
  end

  defp find_missing_variable(placeholders, variables) do
    case Enum.find(Enum.uniq(placeholders), &(not Map.has_key?(variables, &1))) do
      nil -> :ok
      var -> {:missing, var}
    end
  end

  defp apply_substitutions(test, variables) do
    substituted_url = VariablePlaceholders.substitute(test.target_url || "", variables)

    substituted_headers =
      VariablePlaceholders.substitute_map(test.request_headers || %{}, variables)

    substituted_body = VariablePlaceholders.substitute(test.request_text_body || "", variables)

    %{
      test
      | target_url: substituted_url,
        request_headers: substituted_headers,
        request_text_body: if(substituted_body == "", do: nil, else: substituted_body)
    }
  end

  # Records what each placeholder resolved to, for the execution record. A
  # secret records the mask the Variables tab shows, never its value. A key is
  # secret when any scope defines it as secret, so a plain environment value
  # overriding a secret global is masked too. Every placeholder is present:
  # find_missing_variable/2 ran first.
  defp build_variables_used_map(placeholders, variables, secret_keys) do
    placeholders
    |> Enum.uniq()
    |> Map.new(fn var ->
      if var in secret_keys,
        do: {var, Variable.masked_value()},
        else: {var, Map.fetch!(variables, var)}
    end)
  end

  # Extract variable placeholders from map values
  defp extract_map_placeholders(nil), do: []

  defp extract_map_placeholders(map) when is_map(map) do
    map
    |> Enum.flat_map(fn
      {_key, value} when is_binary(value) ->
        VariablePlaceholders.extract_variables(value)

      _ ->
        []
    end)
  end

  # Host-bound authorization (025): when the probe's substituted target URL (host,
  # scheme and port) matches an enabled AuthProfile, ensure a valid token and inject it into the
  # Authorization header (preserving any existing header-name casing). Returns
  # the (possibly header-updated) test, or an error detail when token
  # acquisition fails so the caller can fail the probe loudly (FR-016/017/019).
  defp apply_host_auth(test, substituted_test, tenant_id, environment_id, trace_id) do
    if host_auth_enabled?(test) do
      case AuthHostMatcher.match_url(tenant_id, substituted_test.target_url) do
        {:ok, profile} ->
          ensure_and_inject(substituted_test, tenant_id, profile, environment_id, trace_id)

        :nomatch ->
          {:ok, substituted_test}
      end
    else
      {:ok, substituted_test}
    end
  end

  defp host_auth_enabled?(%Test{use_host_auth: false}), do: false
  defp host_auth_enabled?(_test), do: true

  defp ensure_and_inject(substituted_test, tenant_id, profile, environment_id, trace_id) do
    with {:ok, headers} <-
           AuthTokenCache.authorize(
             substituted_test.request_headers || %{},
             tenant_id,
             profile,
             environment_id,
             trace_id: trace_id
           ),
         do: {:ok, %{substituted_test | request_headers: headers}}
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
           actor: Alternera.SystemActor.new()
         ) do
      {:ok, execution} ->
        update_test_execution_status(test, :error, actor)

        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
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
           actor: Alternera.SystemActor.new()
         ) do
      {:ok, execution} ->
        update_test_execution_status(test, :error, actor)

        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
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
