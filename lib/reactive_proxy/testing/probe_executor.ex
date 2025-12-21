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

    Logger.info(
      "[ProbeExecutor] Executing probe test #{test.id} (#{test.name}) to #{test.target_url}"
    )

    request_sent_at = DateTime.utc_now()
    start_time = System.monotonic_time(:millisecond)

    result =
      try do
        execute_request(test, tenant_id, timeout, scenario_execution_id)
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
          evaluate_response(test, response)

        {:error, :timeout, message} ->
          {:timeout, %{}, message, %{}}

        {:error, :error, message} ->
          {:error, %{}, message, %{}}
      end

    # Create the test execution record
    execution_attrs = %{
      tenant_id: tenant_id,
      test_id: test.id,
      scenario_execution_id: scenario_execution_id,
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
        update_test_execution_status(test, execution_result, actor)

        # Link any mock executions that happened during this probe to the scenario
        if scenario_execution_id do
          link_mock_executions_to_scenario(
            tenant_id,
            scenario_execution_id,
            request_sent_at,
            response_received_at
          )
        end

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

  # Link mock executions that happened during the probe window to the scenario execution
  defp link_mock_executions_to_scenario(tenant_id, scenario_execution_id, start_time, end_time) do
    import Ecto.Query

    # Find mock test executions without a scenario_execution_id that happened during the probe
    query =
      from te in "test_executions",
        where: te.tenant_id == ^tenant_id,
        where: te.execution_type == "mock",
        where: is_nil(te.scenario_execution_id),
        where: te.inserted_at >= ^start_time,
        where: te.inserted_at <= ^end_time,
        select: te.id

    case ReactiveProxy.Repo.all(query) do
      [] ->
        :ok

      execution_ids ->
        Logger.info(
          "[ProbeExecutor] Linking #{length(execution_ids)} mock executions to scenario #{scenario_execution_id}"
        )

        from(te in "test_executions", where: te.id in ^execution_ids)
        |> ReactiveProxy.Repo.update_all(set: [scenario_execution_id: scenario_execution_id])

        :ok
    end
  rescue
    error ->
      Logger.error("[ProbeExecutor] Failed to link mock executions: #{inspect(error)}")
      :ok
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
end
