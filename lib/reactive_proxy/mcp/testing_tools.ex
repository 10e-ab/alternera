defmodule ReactiveProxy.Mcp.TestingTools do
  @moduledoc """
  MCP tools for managing tests (mocks and assertions) via the MCP protocol.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Proxy.HttpExchange
  require Ash.Query
  require Logger

  # List of illegal/reserved headers that should never be set in tests
  @illegal_headers [
    "content-length",
    "transfer-encoding",
    "date",
    "connection",
    "keep-alive",
    "host",
    "te",
    "trailer",
    "upgrade",
    "proxy-authenticate",
    "proxy-authorization"
  ]

  actions do
    action :list_tests, :map do
      description """
      List tests (mocks and assertions) with optional filtering.

      Supports filtering by:
      - type: "mock" or "assert"
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """

      argument :type, :string do
        description "Filter by test type: 'mock' or 'assert'"
      end

      argument :enabled, :boolean do
        description "Filter by enabled status"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          query = build_tests_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.read(query, read_opts) do
            {:ok, tests} ->
              results = Enum.map(tests, &format_test/1)
              {:ok, %{tests: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list tests: #{inspect(error)}")
              {:error, "Failed to list tests: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_tests: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_test, :map do
      description """
      Get a specific test by ID.

      Returns the full test details including conditions, assertions, and response configuration.
      """

      argument :test_id, :string do
        description "UUID of the test to retrieve"
        allow_nil? false
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.get(Test, input.arguments[:test_id], read_opts) do
            {:ok, nil} ->
              {:error, "Test not found"}

            {:ok, test} ->
              {:ok, format_test(test)}

            {:error, error} ->
              Logger.error("Failed to get test: #{inspect(error)}")
              {:error, "Failed to get test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_test: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_test, :map do
      description """
      Create a new test (mock or assertion).

      For mock tests, specify status_code and optionally response_headers, response_text_body.
      For assertion tests, specify assertions configuration.
      Both types can use conditions for matching.
      """

      argument :name, :string do
        description "Optional name for the test"
      end

      argument :description, :string do
        description "Optional description of what this test is for"
      end

      argument :type, :string do
        description "Type of test: 'mock' or 'assert'"
        allow_nil? false
      end

      argument :enabled, :boolean do
        description "Whether this test is active (default: true)"
        default true
      end

      argument :priority, :integer do
        description "Priority for test ordering, lower = higher priority (default: 100)"
        default 100
      end

      argument :conditions, :map do
        description "Matching conditions (method, url patterns, headers, etc.)"
        default %{}
      end

      argument :assertions, :map do
        description "Assertion configurations for assert-type tests"
        default %{}
      end

      argument :status_code, :integer do
        description "HTTP status code for mock response"
      end

      argument :response_headers, :map do
        description "Response headers for mock response"
        default %{}
      end

      argument :response_text_body, :string do
        description "Text body for mock response"
      end

      argument :response_delay_ms, :integer do
        description "Delay before returning response in milliseconds"
        default 0
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          unless tenant_id do
            {:error, "Tenant context required for creating tests"}
          end

          # Convert type string to atom
          type_atom =
            case input.arguments[:type] do
              "mock" -> :mock
              "assert" -> :assert
              other -> raise "Invalid test type: #{other}"
            end

          # Build create attributes
          attrs = %{
            tenant_id: tenant_id,
            name: input.arguments[:name],
            description: input.arguments[:description],
            type: type_atom,
            enabled: input.arguments[:enabled],
            priority: input.arguments[:priority],
            conditions: input.arguments[:conditions],
            assertions: input.arguments[:assertions],
            status_code: input.arguments[:status_code],
            response_headers: input.arguments[:response_headers],
            response_text_body: input.arguments[:response_text_body],
            response_delay_ms: input.arguments[:response_delay_ms]
          }

          # Remove nil values
          attrs = Map.reject(attrs, fn {_k, v} -> is_nil(v) end)

          create_opts = [actor: tenant, tenant: tenant_id, authorize?: false]

          case Ash.create(Test, attrs, create_opts) do
            {:ok, test} ->
              {:ok, format_test(test)}

            {:error, error} ->
              Logger.error("Failed to create test: #{inspect(error)}")
              {:error, "Failed to create test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_test: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_test, :map do
      description """
      Update an existing test.

      Only provided fields will be updated. Pass null/nil to clear a field.
      """

      argument :test_id, :string do
        description "UUID of the test to update"
        allow_nil? false
      end

      argument :name, :string do
        description "Updated name for the test"
      end

      argument :description, :string do
        description "Updated description"
      end

      argument :type, :string do
        description "Updated type: 'mock' or 'assert'"
      end

      argument :enabled, :boolean do
        description "Updated enabled status"
      end

      argument :priority, :integer do
        description "Updated priority"
      end

      argument :conditions, :map do
        description "Updated matching conditions"
      end

      argument :assertions, :map do
        description "Updated assertion configurations"
      end

      argument :status_code, :integer do
        description "Updated HTTP status code"
      end

      argument :response_headers, :map do
        description "Updated response headers"
      end

      argument :response_text_body, :string do
        description "Updated response body"
      end

      argument :response_delay_ms, :integer do
        description "Updated response delay"
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.get(Test, input.arguments[:test_id], read_opts) do
            {:ok, nil} ->
              {:error, "Test not found"}

            {:ok, test} ->
              # Build update attributes from provided arguments
              attrs =
                input.arguments
                |> Map.drop([:test_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)
                |> maybe_convert_type()

              update_opts = [actor: tenant, tenant: tenant_id, authorize?: false]

              case Ash.update(test, attrs, update_opts) do
                {:ok, updated_test} ->
                  {:ok, format_test(updated_test)}

                {:error, error} ->
                  Logger.error("Failed to update test: #{inspect(error)}")
                  {:error, "Failed to update test: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get test for update: #{inspect(error)}")
              {:error, "Failed to get test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_test: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_test, :map do
      description """
      Delete a test by ID.

      Returns confirmation of deletion.
      """

      argument :test_id, :string do
        description "UUID of the test to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.get(Test, input.arguments[:test_id], read_opts) do
            {:ok, nil} ->
              {:error, "Test not found"}

            {:ok, test} ->
              delete_opts = [actor: tenant, tenant: tenant_id, authorize?: false]

              case Ash.destroy(test, delete_opts) do
                :ok ->
                  {:ok, %{deleted: true, test_id: input.arguments[:test_id]}}

                {:error, error} ->
                  Logger.error("Failed to delete test: #{inspect(error)}")
                  {:error, "Failed to delete test: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get test for deletion: #{inspect(error)}")
              {:error, "Failed to get test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_test: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :list_test_executions, :map do
      description """
      List test execution history with optional filtering.

      Shows when tests matched requests and their results.
      """

      argument :test_id, :string do
        description "Filter by specific test ID"
      end

      argument :execution_result, :string do
        description "Filter by result: 'success', 'failure', or 'error'"
      end

      argument :execution_type, :string do
        description "Filter by type: 'mock' or 'assert'"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          query = build_executions_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              results = Enum.map(executions, &format_execution/1)
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list test executions: #{inspect(error)}")
              {:error, "Failed to list test executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_test_executions: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_test_from_exchange, :map do
      description """
      Create a test from an existing HTTP exchange.

      This copies the request and response data from a captured HTTP exchange
      to create a new mock or assert test. The test will be linked to the
      original exchange via created_from_request_id.
      """

      argument :exchange_id, :string do
        description "UUID of the HTTP exchange to create test from"
        allow_nil? false
      end

      argument :type, :string do
        description "Type of test to create: 'mock' or 'assert'"
        allow_nil? false
      end

      argument :name, :string do
        description "Optional custom name for the test (auto-generated if not provided)"
      end

      argument :enabled, :boolean do
        description "Whether this test is active (default: true)"
        default true
      end

      argument :priority, :integer do
        description "Priority for test ordering (default: 100)"
        default 100
      end

      run fn input, context ->
        try do
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          # Convert type string to atom
          type_atom =
            case input.arguments[:type] do
              "mock" -> :mock
              "assert" -> :assert
              other -> throw({:error, "Invalid test type: #{other}"})
            end

          read_opts = [actor: tenant, tenant: tenant_id, authorize?: false]

          # Fetch the exchange
          case Ash.get(HttpExchange, input.arguments[:exchange_id], read_opts) do
            {:ok, nil} ->
              {:error, "Exchange not found"}

            {:ok, exchange} ->
              # Check if exchange has a response
              unless exchange.status_code do
                throw({:error, "Exchange has no response yet"})
              end

              # Generate test name if not provided
              url_string = exchange.url || "/"
              uri = URI.parse(url_string)

              url_without_query =
                if uri.query do
                  String.replace(url_string, "?#{uri.query}", "")
                else
                  url_string
                end

              test_name =
                input.arguments[:name] ||
                  case type_atom do
                    :mock -> "Mock #{exchange.method} #{url_without_query}"
                    :assert -> "Assertion #{exchange.method} #{url_without_query}"
                  end

              # Filter out illegal response headers
              filtered_response_headers = filter_response_headers(exchange.response_headers)

              # Build conditions based on exchange
              base_conditions = %{
                "0" => %{
                  "type" => "method",
                  "operator" => "equals",
                  "value" => exchange.method || "GET"
                },
                "1" => %{
                  "type" => "url",
                  "operator" => "equals_without_query",
                  "pattern" => exchange.url || "/"
                }
              }

              # For mocks, add a REACTIVE-PROXY-MOCK-ID header condition
              conditions =
                if type_atom == :mock do
                  mock_id = Ash.UUID.generate()

                  Map.put(base_conditions, "2", %{
                    "type" => "header",
                    "field" => "REACTIVE-PROXY-MOCK-ID",
                    "operator" => "equals",
                    "value" => mock_id
                  })
                else
                  base_conditions
                end

              # Build test params from exchange
              test_params = %{
                tenant_id: tenant_id,
                name: test_name,
                description: "Created from exchange #{exchange.id}",
                enabled: input.arguments[:enabled],
                type: type_atom,
                priority: input.arguments[:priority],
                conditions: conditions,
                request_headers: exchange.request_headers,
                query_params: exchange.query_params,
                request_text_body: exchange.request_text_body,
                request_binary_body: exchange.request_binary_body,
                request_body_file_path: exchange.request_body_file_path,
                request_content_type: exchange.request_content_type,
                request_body_size: exchange.request_body_size,
                request_storage_type: exchange.request_storage_type,
                request_is_truncated: exchange.request_is_truncated,
                status_code: exchange.status_code,
                response_headers: filtered_response_headers,
                response_text_body: exchange.response_text_body,
                response_binary_body: exchange.response_binary_body,
                response_body_file_path: exchange.response_body_file_path,
                response_content_type: exchange.response_content_type,
                response_body_size: exchange.response_body_size,
                response_storage_type: exchange.response_storage_type,
                response_is_truncated: exchange.response_is_truncated,
                response_time_ms: exchange.response_time_ms,
                response_delay_ms: 0,
                assertions: %{},
                client_ip: exchange.client_ip,
                user_agent: exchange.user_agent,
                created_from_request_id: exchange.id
              }

              create_opts = [actor: tenant, tenant: tenant_id, authorize?: false]

              case Ash.create(Test, test_params, create_opts) do
                {:ok, test} ->
                  {:ok, format_test_with_exchange_info(test, exchange)}

                {:error, error} ->
                  Logger.error("Failed to create test from exchange: #{inspect(error)}")
                  {:error, "Failed to create test: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get exchange: #{inspect(error)}")
              {:error, "Failed to get exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_test_from_exchange: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end
  end

  # Private helper functions

  defp build_tests_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    Test
    |> apply_type_filter(arguments[:type])
    |> apply_enabled_filter(arguments[:enabled])
    |> sort(priority: :asc, inserted_at: :asc)
    |> limit(limit)
  end

  defp apply_type_filter(query, nil), do: query
  defp apply_type_filter(query, ""), do: query

  defp apply_type_filter(query, type) do
    import Ash.Query
    type_atom = String.to_existing_atom(type)
    filter(query, type == ^type_atom)
  end

  defp apply_enabled_filter(query, nil), do: query

  defp apply_enabled_filter(query, enabled) do
    import Ash.Query
    filter(query, enabled == ^enabled)
  end

  defp build_executions_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    TestExecution
    |> apply_test_id_filter(arguments[:test_id])
    |> apply_execution_result_filter(arguments[:execution_result])
    |> apply_execution_type_filter(arguments[:execution_type])
    |> sort(inserted_at: :desc)
    |> limit(limit)
  end

  defp apply_test_id_filter(query, nil), do: query
  defp apply_test_id_filter(query, ""), do: query

  defp apply_test_id_filter(query, test_id) do
    import Ash.Query
    filter(query, test_id == ^test_id)
  end

  defp apply_execution_result_filter(query, nil), do: query
  defp apply_execution_result_filter(query, ""), do: query

  defp apply_execution_result_filter(query, result) do
    import Ash.Query
    result_atom = String.to_existing_atom(result)
    filter(query, execution_result == ^result_atom)
  end

  defp apply_execution_type_filter(query, nil), do: query
  defp apply_execution_type_filter(query, ""), do: query

  defp apply_execution_type_filter(query, type) do
    import Ash.Query
    type_atom = String.to_existing_atom(type)
    filter(query, execution_type == ^type_atom)
  end

  defp format_test(test) do
    %{
      id: test.id,
      name: test.name,
      description: test.description,
      type: to_string(test.type),
      enabled: test.enabled,
      priority: test.priority,
      conditions: test.conditions,
      assertions: test.assertions,
      status_code: test.status_code,
      response_headers: test.response_headers,
      response_text_body: test.response_text_body,
      response_delay_ms: test.response_delay_ms,
      inserted_at: test.inserted_at,
      updated_at: test.updated_at
    }
  end

  defp format_execution(execution) do
    %{
      id: execution.id,
      test_id: execution.test_id,
      http_exchange_id: execution.http_exchange_id,
      match_type: to_string(execution.match_type),
      matched_conditions: execution.matched_conditions,
      execution_type: to_string(execution.execution_type),
      execution_result: to_string(execution.execution_result),
      assertion_results: execution.assertion_results,
      failure_reason: execution.failure_reason,
      matching_duration_ms: execution.matching_duration_ms,
      execution_duration_ms: execution.execution_duration_ms,
      response_time_ms: execution.response_time_ms,
      inserted_at: execution.inserted_at
    }
  end

  defp maybe_convert_type(attrs) do
    case Map.get(attrs, :type) do
      nil ->
        attrs

      "mock" ->
        Map.put(attrs, :type, :mock)

      "assert" ->
        Map.put(attrs, :type, :assert)

      other ->
        raise "Invalid test type: #{other}"
    end
  end

  # Filter out illegal headers from flat header map
  defp filter_response_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {name, _value} ->
      downcased = String.downcase(to_string(name))
      # Filter out illegal headers and any reactive-proxy-* headers
      downcased in @illegal_headers || String.starts_with?(downcased, "reactive-proxy-")
    end)
    |> Map.new()
  end

  defp filter_response_headers(_), do: %{}

  # Format test with additional exchange info for create_test_from_exchange
  defp format_test_with_exchange_info(test, exchange) do
    format_test(test)
    |> Map.merge(%{
      created_from_exchange: %{
        exchange_id: exchange.id,
        method: exchange.method,
        url: exchange.url,
        status_code: exchange.status_code,
        captured_at: exchange.created_at
      }
    })
  end
end
