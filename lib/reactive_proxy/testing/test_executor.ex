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

  If the test has request assertions configured, they are evaluated for validation/logging.
  Failed assertions are logged but do NOT prevent the mock response from being returned.
  The mock response is always returned when conditions match.
  """
  def execute_mock(test, request, tenant_id) do
    Logger.info("[TestExecutor] Executing mock test: #{test.name || test.id}")

    # Check for request assertions (for validation/logging only)
    # Request assertions are stored at test.assertions["request"]
    assertions_map = Map.get(test, :assertions, %{})
    request_assertions_structure = Map.get(assertions_map, "request", %{})

    {assertion_failed, assertion_results, test_execution_id} =
      case evaluate_request_assertions(test, request, request_assertions_structure) do
        {:ok, results} ->
          # All request assertions passed
          Logger.info(
            "[TestExecutor] Mock request assertions passed for test: #{test.name || test.id} (#{length(results)} assertions)"
          )

          # Create TestExecution record if we have assertions
          test_execution_id =
            if length(results) > 0 do
              create_mock_test_execution(test, request, tenant_id, results, :success)
            else
              nil
            end

          {false, format_assertion_results(results), test_execution_id}

        {:error, failed_assertions} ->
          # Request assertions failed - log but continue
          Logger.warning(
            "[TestExecutor] Mock request assertions failed for test: #{test.name || test.id}"
          )

          Enum.each(failed_assertions, fn {:failed, details} ->
            Logger.warning(
              "[TestExecutor] Failed assertion - type: #{details.type}, operator: #{details.operator}, reason: #{details.reason}"
            )
          end)

          # Create TestExecution record for failed assertions
          test_execution_id =
            create_mock_test_execution(test, request, tenant_id, failed_assertions, :failed)

          {true, format_assertion_results(failed_assertions), test_execution_id}
      end

    # Always return mock response, but include assertion failure metadata
    case execute_mock_response(test) do
      {:ok, response} ->
        # Add metadata about assertion results and execution
        updated_metadata =
          response.metadata
          |> Map.put(:assertion_failed, assertion_failed)
          |> Map.put(:assertion_results, assertion_results)
          |> Map.put(:test_execution_id, test_execution_id)

        updated_response = Map.put(response, :metadata, updated_metadata)

        {:ok, updated_response}

      error ->
        error
    end
  end

  # Execute the actual mock response (after assertions pass)
  defp execute_mock_response(test) do
    # Apply response delay if configured
    if test.response_delay_ms && test.response_delay_ms > 0 do
      Process.sleep(test.response_delay_ms)
    end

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
  Executes an assert test - marks the request for assertion validation.

  Unlike mock tests which return a predefined response, assert tests allow
  the request to proceed normally to the target server. The response is then
  validated against the test's assertion criteria after it's received.

  Returns `{:assert_and_continue, info}` to signal the proxy to:
  1. Let the request proceed to the target server
  2. Mark the request with test info for later assertion evaluation
  3. Evaluate assertions after receiving the response

  The actual assertion evaluation happens in `evaluate_assertions_post_response/5`.
  """
  def execute_assert(test, request, tenant_id) do
    Logger.info("[TestExecutor] Marking request for assertion test: #{test.name || test.id}")

    # Create a preliminary test execution record synchronously so we can link it to the exchange
    # Note: We set execution_result to :error initially, it will be updated after evaluation
    execution_data = %{
      tenant_id: tenant_id,
      test_id: test.id,
      http_exchange_id: request[:id],
      match_type: :conditions,
      matched_conditions: %{},
      execution_type: :assert,
      execution_result: :error,
      matching_duration_ms: 0,
      execution_duration_ms: 0,
      request_snapshot: build_request_snapshot(request)
    }

    test_execution_id =
      try do
        execution =
          TestExecution.create!(execution_data,
            actor: :system,
            authorize?: false,
            tenant: tenant_id
          )

        Logger.debug("[TestExecutor] Created preliminary assertion execution: #{execution.id}")
        execution.id
      rescue
        error ->
          Logger.error(
            "[TestExecutor] Failed to create preliminary assertion execution: #{inspect(error)}"
          )

          nil
      end

    # Return info for the proxy to continue with the request
    {:assert_and_continue,
     %{
       test_id: test.id,
       test_name: test.name,
       assertions: test.assertions,
       tenant_id: tenant_id,
       test_execution_id: test_execution_id
     }}
  end

  @doc """
  Evaluates assertions against the actual request and response.

  This is called AFTER the response is received from the target server.
  It evaluates all configured assertions and records the results without
  modifying the response sent to the client.

  ## Parameters

  - `test` - The test resource with assertion configuration
  - `request` - The request data map
  - `response` - The response data map (including status, headers, body, response_time_ms)
  - `response_time_ms` - The time taken to receive the response
  - `tenant_id` - The tenant ID for multi-tenancy

  ## Returns

  `{status, assertion_results, evaluation_duration}` tuple where:
  - status is :success or :failure
  - assertion_results is a map of assertion results
  - evaluation_duration is the time in milliseconds

  The caller should handle recording the execution asynchronously to avoid blocking the response.
  """
  def evaluate_assertions_post_response(test, request, response, response_time_ms, tenant_id) do
    start_time = System.monotonic_time(:millisecond)

    Logger.debug("[TestExecutor] Evaluating assertions for test: #{test.name || test.id}")

    # Add response time to response data for ResponseTimeAssertion
    response_with_time = Map.put(response, :response_time_ms, response_time_ms)

    # Add body fields for ResponseBodyAssertion
    # The response from the proxy has a :body field, but ResponseBodyAssertion
    # expects :response_text_body or :response_binary_body fields
    response_with_body =
      if body = Map.get(response_with_time, :body) do
        # Try to convert to text if it's valid UTF-8, otherwise treat as binary
        case String.valid?(body) do
          true ->
            response_with_time
            |> Map.put(:response_text_body, body)
            |> Map.put(:response_binary_body, nil)

          false ->
            response_with_time
            |> Map.put(:response_text_body, nil)
            |> Map.put(:response_binary_body, body)
        end
      else
        response_with_time
        |> Map.put(:response_text_body, nil)
        |> Map.put(:response_binary_body, nil)
      end

    # Evaluate all assertions using the Evaluator
    {status, assertion_results} =
      ReactiveProxy.Testing.Assertions.Evaluator.evaluate(
        test.assertions,
        request,
        response_with_body
      )

    evaluation_duration = System.monotonic_time(:millisecond) - start_time

    # Log results
    case status do
      :success ->
        Logger.info(
          "[TestExecutor] Assertion test PASSED: #{test.name || test.id} (#{evaluation_duration}ms)"
        )

      :failure ->
        Logger.warning(
          "[TestExecutor] Assertion test FAILED: #{test.name || test.id} (#{evaluation_duration}ms)"
        )

        Logger.warning(
          "[TestExecutor] Assertion failures: #{inspect(assertion_results, pretty: true)}"
        )
    end

    # Return the results - caller should record asynchronously
    {status, assertion_results, evaluation_duration, test, request, response, tenant_id}
  end

  @doc """
  Updates assertion test execution in the database with evaluation results.
  Can be called after evaluate_assertions_post_response to record results asynchronously.
  """
  def record_assertion_execution(
        _test,
        request,
        _response,
        status,
        assertion_results,
        evaluation_duration,
        tenant_id
      ) do
    # Get the test_execution_id from the request's assert_test_info
    test_execution_id = get_in(request, [:assert_test_info, :test_execution_id])

    if test_execution_id do
      # Update the existing execution with the results
      try do
        case Ash.get(TestExecution, test_execution_id,
               actor: :system,
               authorize?: false,
               tenant: tenant_id
             ) do
          {:ok, execution} ->
            # Update the execution with results
            case Ash.update(
                   execution,
                   %{
                     execution_result: if(status == :success, do: :success, else: :failure),
                     execution_duration_ms: evaluation_duration,
                     assertion_results: assertion_results,
                     http_exchange_id: request[:id]
                   },
                   actor: :system,
                   authorize?: false
                 ) do
              {:ok, updated_execution} ->
                Logger.debug(
                  "[TestExecutor] Updated assertion execution: #{updated_execution.id} with result: #{updated_execution.execution_result}"
                )

              {:error, error} ->
                Logger.error(
                  "[TestExecutor] Failed to update assertion execution: #{inspect(error)}"
                )
            end

          {:error, error} ->
            Logger.error(
              "[TestExecutor] Failed to find assertion execution #{test_execution_id}: #{inspect(error)}"
            )
        end
      rescue
        error ->
          Logger.error("[TestExecutor] Exception updating assertion execution: #{inspect(error)}")
      end
    else
      Logger.warning("[TestExecutor] No test_execution_id found in request for assertion update")
    end
  end

  # Private functions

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
    # Extract URL and method from conditions if available
    original_url = extract_url_from_conditions(test.conditions)
    original_method = extract_method_from_conditions(test.conditions)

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
        original_method: original_method,
        original_timestamp: test.inserted_at,
        mocked_at: DateTime.utc_now(),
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

  defp extract_method_from_conditions(conditions) when is_map(conditions) do
    # Find method condition and extract value
    Enum.find_value(conditions, nil, fn {_key, condition} ->
      if is_map(condition) && condition["type"] == "method" do
        condition["value"]
      else
        nil
      end
    end)
  end

  defp extract_method_from_conditions(_), do: nil

  # Evaluate request assertions for mock tests
  defp evaluate_request_assertions(_test, _request, assertions)
       when assertions == %{} or assertions == nil or assertions == [] do
    # No assertions configured, pass automatically
    {:ok, []}
  end

  defp evaluate_request_assertions(test, request, assertions) when is_list(assertions) do
    # Flat list of assertions
    results =
      Enum.map(assertions, fn assertion ->
        evaluate_single_request_assertion(test, request, assertion)
      end)

    failed = Enum.filter(results, fn {status, _} -> status == :failed end)

    if Enum.empty?(failed) do
      {:ok, results}
    else
      {:error, failed}
    end
  end

  defp evaluate_request_assertions(test, request, assertion_structure)
       when is_map(assertion_structure) do
    # This is an AssertionBuilder structure with combinator, assertions, groups
    # Flatten it to a simple list of assertions
    flat_assertions = flatten_assertion_structure(assertion_structure)
    evaluate_request_assertions(test, request, flat_assertions)
  end

  # Flatten AssertionBuilder structure to a simple list of assertions
  defp flatten_assertion_structure(structure) when is_map(structure) do
    # Get assertions at this level
    assertions = Map.get(structure, "assertions", [])

    # Get groups if they exist (for full AssertionBuilder structure)
    groups = Map.get(structure, "groups", [])

    # Recursively flatten all groups
    group_assertions =
      Enum.flat_map(groups, fn group ->
        flatten_assertion_structure(group)
      end)

    assertions ++ group_assertions
  end

  defp flatten_assertion_structure(_), do: []

  # Evaluate a single request assertion
  defp evaluate_single_request_assertion(_test, request, assertion) do
    assertion_type = Map.get(assertion, "type")

    evaluator_module =
      case assertion_type do
        "request_header" ->
          ReactiveProxy.Testing.Assertions.RequestHeaderAssertion

        "request_body" ->
          ReactiveProxy.Testing.Assertions.RequestBodyAssertion

        "request_method" ->
          ReactiveProxy.Testing.Assertions.RequestMethodAssertion

        "request_query" ->
          ReactiveProxy.Testing.Assertions.RequestQueryAssertion

        _ ->
          nil
      end

    case evaluator_module do
      nil ->
        {:failed,
         %{
           type: assertion_type,
           operator: Map.get(assertion, "operator"),
           reason: "Unknown assertion type: #{assertion_type}"
         }}

      module ->
        case apply(module, :evaluate, [assertion, request, %{}]) do
          {:ok, message} ->
            {:passed,
             %{
               type: assertion_type,
               operator: Map.get(assertion, "operator"),
               message: message
             }}

          {:error, reason} ->
            {:failed,
             %{
               type: assertion_type,
               operator: Map.get(assertion, "operator"),
               reason: reason,
               config: assertion
             }}
        end
    end
  end

  # Build 400 Bad Request response for failed assertions
  # Removed: build_assertion_failure_response - no longer needed since we always return mock response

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

  # Create a TestExecution record for mock tests with request assertions
  defp create_mock_test_execution(test, request, tenant_id, assertion_results, status) do
    try do
      # Convert status atom to string
      execution_result =
        case status do
          :success -> "success"
          :failed -> "failure"
          :failure -> "failure"
          :error -> "error"
          _ -> "error"
        end

      execution_data = %{
        tenant_id: tenant_id,
        test_id: test.id,
        http_exchange_id: request[:id],
        match_type: :conditions,
        matched_conditions: %{},
        execution_type: :mock,
        execution_result: execution_result,
        assertion_results: format_assertion_results(assertion_results),
        matching_duration_ms: 0,
        execution_duration_ms: 0,
        request_snapshot: build_request_snapshot(request)
      }

      execution =
        TestExecution.create!(execution_data,
          actor: :system,
          authorize?: false,
          tenant: tenant_id
        )

      Logger.debug(
        "[TestExecutor] Created mock test execution: #{execution.id} with #{length(assertion_results)} assertion results"
      )

      execution.id
    rescue
      error ->
        Logger.error("[TestExecutor] Failed to create mock test execution: #{inspect(error)}")
        nil
    end
  end

  # Format assertion results for storage
  # Convert list of assertion tuples to the same structure as Evaluator returns
  defp format_assertion_results(results) when is_list(results) do
    formatted_assertions =
      Enum.map(results, fn
        {:passed, details} when is_map(details) ->
          {:ok,
           %{
             "type" => "assertion",
             "assertion_type" => Map.get(details, :type),
             "operator" => Map.get(details, :operator),
             "passed" => true,
             "enabled" => true,
             "description" => "",
             "assertion_id" => Ecto.UUID.generate(),
             "message" => Map.get(details, :message)
           }}

        {:failed, details} when is_map(details) ->
          {:error,
           %{
             "type" => "assertion",
             "assertion_type" => Map.get(details, :type),
             "operator" => Map.get(details, :operator),
             "passed" => false,
             "enabled" => true,
             "description" => "",
             "assertion_id" => Ecto.UUID.generate(),
             "expected" => Map.get(details, :expected),
             "actual" => Map.get(details, :actual),
             "reason" => Map.get(details, :reason)
           }}

        other ->
          {:error,
           %{
             "type" => "assertion",
             "passed" => false,
             "enabled" => true,
             "description" => "",
             "assertion_id" => Ecto.UUID.generate(),
             "error" => inspect(other)
           }}
      end)

    passed_count = Enum.count(formatted_assertions, fn {status, _} -> status == :ok end)
    failed_count = Enum.count(formatted_assertions, fn {status, _} -> status == :error end)

    assertion_list = Enum.map(formatted_assertions, fn {_, details} -> details end)

    # Return in the same format as Evaluator.evaluate (with string keys for JSON)
    %{
      "type" => "group",
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "total" => length(results),
      "passed" => passed_count > 0,
      "failed_count" => failed_count,
      "passed_count" => passed_count,
      "assertions" => assertion_list,
      "groups" => []
    }
  end

  defp format_assertion_results(_), do: %{}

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
    # Start with original headers and normalize them
    original_headers =
      test_response.headers
      |> normalize_headers_from_db()
      |> (fn h -> h || %{} end).()

    # Add test metadata headers
    metadata_headers = %{
      "Reactive-Proxy-Test-Executed" => "true",
      "Reactive-Proxy-Test-Id" => to_string(test_response.metadata.test_id),
      "Reactive-Proxy-Test-Type" => to_string(test_response.metadata.test_type),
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

  # Normalize headers from database format to simple key-value pairs.
  # Handles both old structured format (with "name", "value", "enabled" keys)
  # and simple key-value format.
  defp normalize_headers_from_db(headers) when is_map(headers) do
    # Check if headers are in structured format (values are maps with "name" key)
    is_structured =
      headers
      |> Map.values()
      |> Enum.any?(fn v -> is_map(v) && Map.has_key?(v, "name") end)

    if is_structured do
      # Convert structured format to flat map
      headers
      |> Map.values()
      |> Enum.filter(fn header ->
        # Only include enabled headers
        Map.get(header, "enabled", true) == true
      end)
      |> Enum.map(fn header ->
        {Map.get(header, "name", ""), Map.get(header, "value", "")}
      end)
      |> Enum.reject(fn {name, _value} -> name == "" end)
      |> Map.new()
    else
      # Already in flat format, return as-is
      headers
    end
  end

  defp normalize_headers_from_db(_), do: %{}
end
