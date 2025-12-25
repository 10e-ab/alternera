defmodule ReactiveProxy.Testing.ProbeExecutor do
  @moduledoc """
  Executes probe-type tests through the proxy and validates responses.

  Probe tests send HTTP requests through the proxy at localhost:8888,
  which allows them to trigger mocks and get recorded in traffic logs.
  """

  require Logger

  alias ReactiveProxy.Testing.Assertions.Evaluator
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.VariableSubstitutor

  @proxy_host "127.0.0.1"
  @proxy_port 8888
  @default_timeout 30_000

  @doc """
  Executes a request test and records the results.

  Options:
  - :triggered_by - :manual (default) or :scheduled
  - :actor - the actor performing the operation (for Ash)
  - :scenario_execution_id - ID of the scenario execution (if run as part of scenario)

  Returns {:ok, test_execution} on success, {:error, reason} on failure.
  """
  def execute(%Test{} = test, tenant_id, opts \\ []) do
    triggered_by = Keyword.get(opts, :triggered_by, :manual)
    actor = Keyword.get(opts, :actor)
    scenario_execution_id = Keyword.get(opts, :scenario_execution_id)
    timeout = test.timeout_ms || @default_timeout

    # Load variables for the tenant's active environment
    active_env_id = get_active_environment_id(tenant_id)
    variables = VariableSubstitutor.load_variables(tenant_id, active_env_id)

    # Substitute variables in test configuration
    case substitute_test_config(test, variables) do
      {:ok, substituted_test, variables_used} ->
        execute_with_substituted_config(
          test,
          substituted_test,
          tenant_id,
          active_env_id,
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
          active_env_id,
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
         variables_used,
         triggered_by,
         actor,
         scenario_execution_id,
         timeout
       ) do
    Logger.info(
      "[ProbeExecutor] Executing probe test #{original_test.id} (#{original_test.name}) to #{substituted_test.target_url}"
    )

    request_sent_at = DateTime.utc_now()
    start_time = System.monotonic_time(:millisecond)

    result =
      try do
        execute_request(substituted_test, tenant_id, timeout, scenario_execution_id)
      catch
        kind, reason ->
          Logger.error("[ProbeExecutor] Request failed with #{kind}: #{inspect(reason)}")

          {:error, :error, "Request failed: #{inspect(reason)}"}
      end

    response_received_at = DateTime.utc_now()
    execution_duration_ms = System.monotonic_time(:millisecond) - start_time

    {execution_result, assertion_results, failure_reason, response_snapshot} =
      case result do
        {:ok, response} ->
          evaluate_response(original_test, response)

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
      execution_duration_ms: execution_duration_ms,
      response_time_ms: execution_duration_ms,
      request_snapshot: response_snapshot,
      triggered_by: triggered_by,
      request_sent_at: request_sent_at,
      response_received_at: response_received_at
    }

    case Ash.create(TestExecution, execution_attrs, tenant: tenant_id, authorize?: false) do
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
    method = String.downcase(test.target_method || "GET") |> String.to_existing_atom()

    # Build headers with identification
    base_headers =
      (test.request_headers || %{})
      |> Map.put("REACTIVE-PROXY-REQUEST-TEST-ID", test.id)
      |> Map.put("REACTIVE-PROXY-REQUEST-TEST-TENANT", tenant_id)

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

    # Configure Req to use proxy
    # Use decode_body: false to get raw response body as string
    # (Req auto-decodes JSON to maps otherwise, breaking our assertions)
    req_opts = [
      method: method,
      url: url,
      headers: headers,
      body: body,
      connect_options: [
        proxy: {:http, @proxy_host, @proxy_port, []},
        timeout: timeout
      ],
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

  defp get_request_body(test) do
    cond do
      test.request_text_body && test.request_text_body != "" ->
        test.request_text_body

      test.request_binary_body ->
        test.request_binary_body

      test.request_body_file_path ->
        case File.read(test.request_body_file_path) do
          {:ok, content} -> content
          {:error, _} -> nil
        end

      true ->
        nil
    end
  end

  defp evaluate_response(test, response) do
    # Build response map for evaluator
    # Keys must match what assertions expect:
    # - :status (StatusCodeAssertion)
    # - :response_text_body (ResponseBodyAssertion)
    # - :headers (ResponseHeaderAssertion)
    # - :response_time_ms (ResponseTimeAssertion)
    response_map = %{
      status: response.status,
      headers: Map.new(response.headers),
      response_text_body: response.body,
      response_time_ms: 0
    }

    # Build response snapshot for debugging
    response_snapshot = %{
      status_code: response.status,
      headers: Map.new(response.headers),
      body_preview: truncate_body(response.body, 1000)
    }

    # Evaluate assertions if any
    case Evaluator.evaluate(test.assertions, %{}, response_map) do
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

    case Ash.update(test, update_attrs, actor: actor, authorize?: false) do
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

  # Get the active environment ID for a tenant
  defp get_active_environment_id(tenant_id) do
    case ReactiveProxy.Testing.Environment.get_active(tenant: tenant_id, authorize?: false) do
      {:ok, env} -> env.id
      {:error, _} -> nil
    end
  end

  # Substitute variables in test configuration (url, headers, body)
  defp substitute_test_config(test, variables) do
    # Track which variables are used
    all_placeholders =
      VariableSubstitutor.extract_variables(test.target_url || "") ++
        extract_map_placeholders(test.request_headers) ++
        VariableSubstitutor.extract_variables(test.request_text_body || "")

    # Check for missing variables
    missing =
      all_placeholders
      |> Enum.uniq()
      |> Enum.find(fn var -> not Map.has_key?(variables, var) end)

    if missing do
      {:error, :missing_variable, missing}
    else
      # Substitute in all fields
      substituted_url = VariableSubstitutor.substitute(test.target_url || "", variables)

      substituted_headers =
        VariableSubstitutor.substitute_map(test.request_headers || %{}, variables)

      substituted_body = VariableSubstitutor.substitute(test.request_text_body || "", variables)

      # Build variables_used map with masked values for secrets
      variables_used =
        all_placeholders
        |> Enum.uniq()
        |> Enum.map(fn var ->
          case Map.get(variables, var) do
            %{value: _value, is_secret: true} -> {var, "••••••••"}
            %{value: value} -> {var, value}
            _ -> {var, nil}
          end
        end)
        |> Map.new()

      # Create a modified test struct with substituted values
      substituted_test = %{
        test
        | target_url: substituted_url,
          request_headers: substituted_headers,
          request_text_body: if(substituted_body == "", do: nil, else: substituted_body)
      }

      {:ok, substituted_test, variables_used}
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

  # Create a failed execution record when a variable is missing
  defp create_missing_variable_execution(
         test,
         tenant_id,
         environment_id,
         missing_var,
         triggered_by,
         actor,
         scenario_execution_id
       ) do
    Logger.error(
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
      execution_duration_ms: 0,
      response_time_ms: 0,
      request_snapshot: %{},
      triggered_by: triggered_by,
      request_sent_at: now,
      response_received_at: now
    }

    case Ash.create(TestExecution, execution_attrs, tenant: tenant_id, authorize?: false) do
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
