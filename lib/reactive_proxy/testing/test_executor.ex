defmodule ReactiveProxy.Testing.TestExecutor do
  @moduledoc """
  Executes tests (mocks and assertions) against requests.
  Handles response generation for mocks and validation for assertions.
  """

  require Logger
  alias ReactiveProxy.Testing.{Test, TestExecution, TestMatcher}
  alias ReactiveProxy.BodyStorage

  @doc """
  Main entry point for test execution.
  Finds matching test and executes it based on type.
  """
  def execute(request, tenant_id) do
    start_time = System.monotonic_time(:millisecond)

    case TestMatcher.find_matching_test(request, tenant_id) do
      {:ok, test, match_info} ->
        matching_duration = System.monotonic_time(:millisecond) - start_time

        # Execute based on test type
        result =
          case test.type do
            :mock ->
              execute_mock(test, request, tenant_id)

            :assert ->
              execute_assert(test, request, tenant_id)

            _ ->
              {:error, :unknown_test_type}
          end

        execution_duration = System.monotonic_time(:millisecond) - start_time - matching_duration

        # Record execution asynchronously
        record_execution(
          test,
          request,
          match_info,
          result,
          matching_duration,
          execution_duration,
          tenant_id
        )

        result

      error ->
        error
    end
  end

  @doc """
  Gets a test response by ID (for backward compatibility).
  """
  def get_test_response(test_id, tenant_id) do
    Logger.debug(
      "[TestExecutor] get_test_response called with test_id=#{test_id}, tenant_id=#{tenant_id}"
    )

    case Ash.get(Test, test_id, actor: :system, authorize?: false, tenant: tenant_id) do
      {:ok, test} when not is_nil(test) and test.enabled == true and test.type == :mock ->
        Logger.debug("[TestExecutor] Test found and enabled: #{test.name}")
        execute_mock(test, %{}, tenant_id)

      {:ok, test} when not is_nil(test) and test.enabled == false ->
        Logger.debug("[TestExecutor] Test found but disabled: #{test.name}")
        {:error, :test_disabled}

      {:ok, test} when not is_nil(test) and test.type != :mock ->
        Logger.debug("[TestExecutor] Test found but not a mock: #{test.name}, type=#{test.type}")
        {:error, :not_a_mock}

      {:error, reason} ->
        Logger.warning("[TestExecutor] Ash.get returned error: #{inspect(reason)}")
        {:error, :test_not_found}

      other ->
        Logger.warning("[TestExecutor] Ash.get returned unexpected result: #{inspect(other)}")
        {:error, :test_not_found}
    end
  rescue
    e ->
      Logger.error("[TestExecutor] Exception in get_test_response: #{inspect(e)}")
      {:error, :test_not_found}
  end

  @doc """
  Executes a mock test - returns a predefined response.
  """
  def execute_mock(test, _request, _tenant_id) do
    Logger.info("[TestExecutor] Executing mock test: #{test.name || test.id}")

    # Apply response delay if configured
    if test.response_delay_ms && test.response_delay_ms > 0 do
      Process.sleep(test.response_delay_ms)
    end

    # Increment match count asynchronously
    Task.start(fn ->
      increment_match_count(test)
    end)

    # Build response
    with {:ok, response_body} <- retrieve_response_body(test) do
      {:ok, build_mock_response(test, response_body)}
    else
      {:error, reason} ->
        Logger.error("[TestExecutor] Failed to retrieve test body: #{inspect(reason)}")
        {:error, :retrieval_error, "Failed to retrieve test body: #{inspect(reason)}"}
    end
  end

  @doc """
  Executes an assert test - validates the request/response.
  For now, just logs that assertion would be performed.
  Full implementation will come in Phase 4.
  """
  def execute_assert(test, _request, _tenant_id) do
    Logger.info("[TestExecutor] Would execute assert test: #{test.name || test.id}")

    # Increment match count
    Task.start(fn ->
      increment_match_count(test)
    end)

    # TODO: Implement actual assertion logic
    # For now, just return success to not interfere with the request
    {:assert, :success, %{test_id: test.id, test_name: test.name}}
  end

  # Private functions

  defp increment_match_count(test) do
    case Ash.update(test, %{},
           action: :increment_match_count,
           actor: :system,
           authorize?: false
         ) do
      {:ok, updated_test} ->
        Logger.debug("[TestExecutor] Updated test match count to #{updated_test.match_count}")

      {:error, error} ->
        Logger.error("[TestExecutor] Failed to update match count: #{inspect(error)}")
    end
  end

  defp retrieve_response_body(test) do
    case test.response_storage_type do
      :inline_text ->
        {:ok, test.response_text_body || ""}

      :inline_binary ->
        {:ok, test.response_binary_body || ""}

      :file ->
        if test.response_body_file_path do
          BodyStorage.retrieve_body(%{
            storage_type: :file,
            file_path: test.response_body_file_path
          })
        else
          {:ok, ""}
        end

      nil ->
        # No body stored
        {:ok, ""}

      _ ->
        Logger.warning("Unknown storage type: #{inspect(test.response_storage_type)}")
        {:ok, ""}
    end
  end

  defp build_mock_response(test, body) do
    # Extract URL from conditions if available
    original_url = extract_url_from_conditions(test.conditions)

    %{
      status_code: test.status_code || 200,
      headers: test.response_headers || %{},
      body: body,
      # Metadata about the test
      metadata: %{
        test_id: test.id,
        test_name: test.name,
        test_type: :mock,
        original_request_id: test.created_from_request_id,
        original_url: original_url,
        original_method: test.method,
        original_timestamp: test.inserted_at,
        mocked_at: DateTime.utc_now(),
        match_count: (test.match_count || 0) + 1,
        response_delay_ms: test.response_delay_ms
      }
    }
  end

  defp extract_url_from_conditions(conditions) when is_map(conditions) do
    # Find URL condition and extract pattern
    Enum.find_value(conditions, nil, fn {_key, condition} ->
      if is_map(condition) && condition["type"] == "url" do
        condition["pattern"]
      else
        nil
      end
    end)
  end

  defp extract_url_from_conditions(_), do: nil

  defp record_execution(
         test,
         request,
         match_info,
         result,
         matching_duration,
         execution_duration,
         tenant_id
       ) do
    Task.start(fn ->
      execution_data = %{
        tenant_id: tenant_id,
        test_id: test.id,
        http_exchange_id: request[:id],
        match_type: match_info.match_type,
        matched_conditions: match_info.matched_conditions,
        execution_type: test.type,
        execution_result: determine_execution_result(result),
        matching_duration_ms: matching_duration,
        execution_duration_ms: execution_duration,
        request_snapshot: build_request_snapshot(request)
      }

      # Add assertion results if this was an assert
      execution_data =
        case result do
          {:assert, _status, assertion_results} ->
            Map.put(execution_data, :assertion_results, assertion_results)

          _ ->
            execution_data
        end

      try do
        execution =
          TestExecution.create!(execution_data,
            actor: :system,
            authorize?: false,
            tenant: tenant_id
          )

        Logger.debug("[TestExecutor] Recorded test execution: #{execution.id}")
      rescue
        error ->
          Logger.error("[TestExecutor] Failed to record execution: #{inspect(error)}")
      end
    end)
  end

  defp determine_execution_result(result) do
    case result do
      {:ok, _} -> :success
      {:assert, :success, _} -> :success
      {:assert, :failure, _} -> :failure
      {:error, _} -> :error
      {:error, _, _} -> :error
      _ -> :error
    end
  end

  defp build_request_snapshot(request) do
    %{
      method: request[:method],
      path: request[:path],
      host: request[:host],
      query_string: request[:query_string],
      headers: sanitize_headers(request[:headers] || %{}),
      timestamp: DateTime.utc_now()
    }
  end

  defp sanitize_headers(headers) do
    # Remove sensitive headers from snapshot
    headers
    |> Map.drop(["authorization", "Authorization", "cookie", "Cookie"])
    |> Map.take(["user-agent", "User-Agent", "content-type", "Content-Type", "accept", "Accept"])
  end

  @doc """
  Creates a Req.Response struct from the test response data.
  """
  def create_response(test_response) do
    %Req.Response{
      status: test_response.status_code,
      headers: prepare_response_headers(test_response),
      body: test_response.body
    }
  end

  @doc """
  Creates an error response for test failures.
  """
  def create_error_response(status_code, error_message, test_id \\ nil) do
    body =
      Jason.encode!(%{
        error: error_message,
        test_id: test_id,
        timestamp: DateTime.utc_now()
      })

    %Req.Response{
      status: status_code,
      headers: %{
        "Content-Type" => ["application/json"],
        "Reactive-Proxy-Test-Error" => ["true"]
      },
      body: body
    }
  end

  defp prepare_response_headers(test_response) do
    # Start with original headers
    original_headers = test_response.headers || %{}

    # Add test metadata headers
    metadata_headers = %{
      "Reactive-Proxy-Test-Executed" => "true",
      "Reactive-Proxy-Test-Id" => to_string(test_response.metadata.test_id),
      "Reactive-Proxy-Test-Type" => to_string(test_response.metadata.test_type),
      "Reactive-Proxy-Test-Match-Count" => to_string(test_response.metadata.match_count),
      "Reactive-Proxy-Test-Executed-At" => to_string(test_response.metadata.mocked_at)
    }

    # Add test name if present
    metadata_headers =
      if test_response.metadata.test_name do
        Map.put(metadata_headers, "Reactive-Proxy-Test-Name", test_response.metadata.test_name)
      else
        metadata_headers
      end

    # Add delay if configured
    metadata_headers =
      if test_response.metadata.response_delay_ms do
        Map.put(
          metadata_headers,
          "Reactive-Proxy-Test-Delay-Ms",
          to_string(test_response.metadata.response_delay_ms)
        )
      else
        metadata_headers
      end

    # Merge headers
    Map.merge(original_headers, metadata_headers)
    |> Enum.map(fn {k, v} ->
      {k, List.wrap(v)}
    end)
    |> Enum.into(%{})
  end
end
