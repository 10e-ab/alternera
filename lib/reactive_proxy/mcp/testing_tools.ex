defmodule ReactiveProxy.Mcp.TestingTools do
  @moduledoc """
  MCP tools for managing tests (mocks, spies, and probes) via the MCP protocol.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing.Scenario
  alias ReactiveProxy.Testing.ScenarioExecution
  alias ReactiveProxy.Testing.ScenarioExecutor
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.TestsCompiler
  alias ReactiveProxy.Testing.TestsRuntime
  alias ReactiveProxy.Testing.TestsStorage
  require Ash.Query
  require Logger

  actions do
    action :list_tests, :map do
      description """
      List tests (mocks and spies) with optional filtering.

      Supports filtering by:
      - type: "mock" or "spy"
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """

      argument :type, :string do
        description "Filter by test type: 'mock' or 'spy'"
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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_tests_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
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
      Create a new test (mock or spy).

      For mock tests, specify status_code and optionally response_headers, response_text_body.
      For spy tests, specify assertions configuration to validate traffic.
      Both types can use conditions for matching requests.
      """

      argument :name, :string do
        description "Optional name for the test"
      end

      argument :description, :string do
        description "Optional description of what this test is for"
      end

      argument :type, :string do
        description "Type of test: 'mock' or 'spy'"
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
        description "Assertions configuration for spy tests"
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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for creating tests"})
          end

          # Convert type string to atom
          type_atom =
            case input.arguments[:type] do
              "mock" -> :mock
              "spy" -> :spy
              "assert" -> :spy
              other -> throw({:error, "Invalid test type: #{other}. Use 'mock' or 'spy'"})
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

          create_opts = [actor: actor, tenant: tenant_id]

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
        catch
          {:error, msg} -> {:error, msg}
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
        description "Updated type: 'mock' or 'spy'"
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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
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

              update_opts = [actor: actor, tenant: tenant_id]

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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Test, input.arguments[:test_id], read_opts) do
            {:ok, nil} ->
              {:error, "Test not found"}

            {:ok, test} ->
              delete_opts = [actor: actor, tenant: tenant_id]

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
        description "Filter by type: 'mock' or 'spy'"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_executions_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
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
      to create a new mock or spy test. The test will be linked to the
      original exchange via created_from_request_id.
      """

      argument :exchange_id, :string do
        description "UUID of the HTTP exchange to create test from"
        allow_nil? false
      end

      argument :type, :string do
        description "Type of test to create: 'mock' or 'spy'"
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
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          # Convert type string to atom
          type_atom =
            case input.arguments[:type] do
              "mock" -> :mock
              "spy" -> :spy
              # Keep "assert" as backwards-compat alias for "spy"
              "assert" -> :spy
              other -> throw({:error, "Invalid test type: #{other}. Use 'mock' or 'spy'"})
            end

          read_opts = [actor: actor, tenant: tenant_id]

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
                  "#{exchange.method} #{url_without_query}"

              # Filter out illegal response headers
              filtered_response_headers = filter_response_headers(exchange.response_headers)

              # Build conditions based on exchange (method + URL matching)
              mock_id = if type_atom == :mock, do: Ash.UUID.generate(), else: nil

              conditions = %{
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

              conditions =
                if mock_id do
                  Map.put(conditions, "2", %{
                    "type" => "header",
                    "field" => "REACTIVE-PROXY-TEST-ID",
                    "operator" => "equals",
                    "value" => mock_id
                  })
                else
                  conditions
                end

              # Add mock header to request_headers for scenario replay
              request_headers =
                if mock_id do
                  (exchange.request_headers || %{})
                  |> Map.put("REACTIVE-PROXY-TEST-ID", mock_id)
                else
                  exchange.request_headers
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
                request_headers: request_headers,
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
                response_time_us: exchange.response_time_us,
                response_delay_ms: 0,
                assertions: %{},
                client_ip: exchange.client_ip,
                user_agent: exchange.user_agent,
                created_from_request_id: exchange.id
              }

              create_opts = [actor: actor, tenant: tenant_id]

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

    # Scenario MCP Tools

    action :list_scenarios, :map do
      description """
      List scenarios with optional filtering.

      Supports filtering by:
      - enabled: true or false
      - schedule_enabled: true or false
      - limit: maximum number of results (default 100)
      """

      argument :enabled, :boolean do
        description "Filter by enabled status"
      end

      argument :schedule_enabled, :boolean do
        description "Filter by schedule enabled status"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_scenarios_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, scenarios} ->
              results = Enum.map(scenarios, &format_scenario_summary/1)
              {:ok, %{scenarios: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list scenarios: #{inspect(error)}")
              {:error, "Failed to list scenarios: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_scenarios: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_scenario, :map do
      description """
      Get a specific scenario by ID.

      Returns the full scenario details including steps configuration.
      """

      argument :scenario_id, :string do
        description "UUID of the scenario to retrieve"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Scenario, input.arguments[:scenario_id], read_opts) do
            {:ok, nil} ->
              {:error, "Scenario not found"}

            {:ok, scenario} ->
              {:ok, format_scenario(scenario)}

            {:error, error} ->
              Logger.error("Failed to get scenario: #{inspect(error)}")
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_scenario: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_scenario, :map do
      description """
      Create a new scenario.

      A scenario orchestrates multiple test types into an executable workflow.
      Steps are executed in order and can include: enable_mock, disable_mock,
      run_request, verify_assert, wait_ms.
      """

      argument :name, :string do
        description "Name for the scenario"
        allow_nil? false
      end

      argument :description, :string do
        description "Optional description of what this scenario tests"
      end

      argument :failure_mode, :string do
        description "How to handle step failures: 'stop_on_first_failure' (default) or 'continue_all_steps'"
        default "stop_on_first_failure"
      end

      argument :steps, {:array, :map} do
        description "Array of step configurations"
        default []
      end

      argument :enabled, :boolean do
        description "Whether this scenario can be executed (default: true)"
        default true
      end

      argument :cron_schedule, :string do
        description "Cron expression for scheduled execution (e.g., '*/5 * * * *')"
      end

      argument :schedule_enabled, :boolean do
        description "Whether scheduled execution is enabled (default: false)"
        default false
      end

      argument :webhook_enabled, :boolean do
        description "Whether webhook triggering is enabled (default: false)"
        default false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for creating scenarios"})
          end

          # Convert failure_mode string to atom
          failure_mode_atom =
            case input.arguments[:failure_mode] do
              "stop_on_first_failure" -> :stop_on_first_failure
              "continue_all_steps" -> :continue_all_steps
              other -> throw({:error, "Invalid failure_mode: #{other}"})
            end

          attrs = %{
            tenant_id: tenant_id,
            name: input.arguments[:name],
            description: input.arguments[:description],
            failure_mode: failure_mode_atom,
            steps: input.arguments[:steps] || [],
            enabled: input.arguments[:enabled],
            cron_schedule: input.arguments[:cron_schedule],
            schedule_enabled: input.arguments[:schedule_enabled],
            webhook_enabled: input.arguments[:webhook_enabled]
          }

          # Remove nil values
          attrs = Map.reject(attrs, fn {_k, v} -> is_nil(v) end)

          create_opts = [actor: actor, tenant: tenant_id]

          case Ash.create(Scenario, attrs, create_opts) do
            {:ok, scenario} ->
              {:ok, format_scenario(scenario)}

            {:error, error} ->
              Logger.error("Failed to create scenario: #{inspect(error)}")
              {:error, "Failed to create scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_scenario: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :update_scenario, :map do
      description """
      Update an existing scenario.

      Only provided fields will be updated.
      """

      argument :scenario_id, :string do
        description "UUID of the scenario to update"
        allow_nil? false
      end

      argument :name, :string do
        description "Updated name for the scenario"
      end

      argument :description, :string do
        description "Updated description"
      end

      argument :failure_mode, :string do
        description "Updated failure mode: 'stop_on_first_failure' or 'continue_all_steps'"
      end

      argument :steps, {:array, :map} do
        description "Updated steps array"
      end

      argument :enabled, :boolean do
        description "Updated enabled status"
      end

      argument :cron_schedule, :string do
        description "Updated cron schedule"
      end

      argument :schedule_enabled, :boolean do
        description "Updated schedule enabled status"
      end

      argument :webhook_enabled, :boolean do
        description "Updated webhook enabled status"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Scenario, input.arguments[:scenario_id], read_opts) do
            {:ok, nil} ->
              {:error, "Scenario not found"}

            {:ok, scenario} ->
              attrs =
                input.arguments
                |> Map.drop([:scenario_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)
                |> maybe_convert_failure_mode()

              update_opts = [actor: actor, tenant: tenant_id]

              case Ash.update(scenario, attrs, update_opts) do
                {:ok, updated_scenario} ->
                  {:ok, format_scenario(updated_scenario)}

                {:error, error} ->
                  Logger.error("Failed to update scenario: #{inspect(error)}")
                  {:error, "Failed to update scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get scenario for update: #{inspect(error)}")
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_scenario: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_scenario, :map do
      description """
      Delete a scenario by ID.

      Returns confirmation of deletion.
      """

      argument :scenario_id, :string do
        description "UUID of the scenario to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.get(Scenario, input.arguments[:scenario_id], read_opts) do
            {:ok, nil} ->
              {:error, "Scenario not found"}

            {:ok, scenario} ->
              delete_opts = [actor: actor, tenant: tenant_id]

              case Ash.destroy(scenario, delete_opts) do
                :ok ->
                  {:ok, %{deleted: true, scenario_id: input.arguments[:scenario_id]}}

                {:error, error} ->
                  Logger.error("Failed to delete scenario: #{inspect(error)}")
                  {:error, "Failed to delete scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get scenario for deletion: #{inspect(error)}")
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_scenario: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :run_scenario, :map do
      description """
      Execute a scenario and return the results.

      Runs the scenario steps in order, tracking results and handling failures
      according to the configured failure_mode.
      """

      argument :scenario_id, :string do
        description "UUID of the scenario to execute"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for running scenarios"})
          end

          read_opts = [actor: actor, tenant: tenant_id]

          case Ash.get(Scenario, input.arguments[:scenario_id], read_opts) do
            {:ok, nil} ->
              {:error, "Scenario not found"}

            {:ok, scenario} ->
              unless scenario.enabled do
                throw({:error, "Scenario is disabled"})
              end

              case ScenarioExecutor.execute(scenario, tenant_id,
                     triggered_by: :api,
                     actor: actor
                   ) do
                {:ok, execution} ->
                  {:ok, format_scenario_execution(execution)}

                {:error, error} ->
                  Logger.error("Failed to execute scenario: #{inspect(error)}")
                  {:error, "Failed to execute scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get scenario: #{inspect(error)}")
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in run_scenario: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :list_scenario_executions, :map do
      description """
      List scenario execution history with optional filtering.

      Shows when scenarios were executed and their results.
      """

      argument :scenario_id, :string do
        description "Filter by specific scenario ID"
      end

      argument :execution_result, :string do
        description "Filter by result: 'success', 'failure', 'error', 'partial_success', 'cancelled'"
      end

      argument :triggered_by, :string do
        description "Filter by trigger: 'manual', 'scheduled', 'webhook', 'api'"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          query = build_scenario_executions_query(input.arguments)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: ReactiveProxy.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              results = Enum.map(executions, &format_scenario_execution/1)
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              Logger.error("Failed to list scenario executions: #{inspect(error)}")
              {:error, "Failed to list scenario executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_scenario_executions: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    # Test Compilation MCP Tools

    action :compile_tests, :map do
      description """
      Compile tests for the current tenant into optimized BEAM bytecode.

      Mocks and spies compile into separate modules; this compiles each type
      that has tests. The compiled tests use pattern matching for faster
      request matching. The new versions are NOT auto-activated — use
      set_active_version to switch to them.

      Options:
      - name: optional label for the compiled version(s), shown in version lists
      - include_disabled: include disabled tests (default true; they carry a
        runtime enabled-check, so toggling a test later needs no recompile)
      - runtime_toggling: compile in the runtime enabled-check (default true).
        false builds a static version: only currently-enabled tests, no
        enabled-check in the module (implies include_disabled false) — later
        enable/disable toggles need a recompile to take effect
      - test_ids: compile only these test ids instead of all tests

      Returns the compiled version per test type.
      """

      argument :name, :string do
        description "Optional label for the compiled version(s)"
      end

      argument :include_disabled, :boolean do
        default true
        description "Include disabled tests in the compiled module (default true)"
      end

      argument :runtime_toggling, :boolean do
        default true

        description "Compile in the runtime enabled-check (default true); " <>
                      "false builds a static version that ignores later toggles"
      end

      argument :test_ids, {:array, :string} do
        description "Optional list of test ids to include; defaults to all tests"
      end

      run fn input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for compiling tests"})
          end

          runtime_toggling = Map.get(input.arguments, :runtime_toggling, true)

          compile_opts = [
            name: input.arguments[:name],
            # A static module never consults the runtime enabled state, so
            # disabled tests are always left out (mirrors TestsCompiler).
            include_disabled:
              Map.get(input.arguments, :include_disabled, true) and runtime_toggling,
            runtime_toggling: runtime_toggling,
            test_ids: input.arguments[:test_ids]
          ]

          # Get all tests for the tenant; enabled/disabled filtering and
          # explicit selection are handled by the compile options
          tests =
            Test
            |> Ash.Query.for_read(:list_by_priority, %{}, actor: ReactiveProxy.SystemActor.new())
            |> Ash.read!(tenant: tenant_id)
            |> Enum.map(&test_to_map/1)

          # Only compile the types that still have tests after applying the
          # selection options, so e.g. mock-only test_ids don't fail the spy pass
          selected_ids = TestsCompiler.selected_id_set(compile_opts[:test_ids])

          candidate_types =
            Enum.filter([:mock, :spy], fn test_type ->
              Enum.any?(
                tests,
                &(&1["type"] == to_string(test_type) and
                    TestsCompiler.selectable?(&1, compile_opts[:include_disabled], selected_ids))
              )
            end)

          if candidate_types == [] do
            {:error, "No tests to compile with the given options"}
          else
            results =
              for test_type <- candidate_types do
                {test_type,
                 TestsCompiler.compile_and_store(
                   tenant_id,
                   tests,
                   [test_type: test_type] ++ compile_opts
                 )}
              end

            {oks, errors} = Enum.split_with(results, fn {_type, r} -> match?({:ok, _}, r) end)

            if errors == [] do
              {:ok,
               %{
                 success: true,
                 compiled:
                   Map.new(oks, fn {test_type, {:ok, result}} ->
                     {test_type,
                      %{
                        version: result.metadata.version,
                        name: result.metadata.name,
                        tests_count: result.metadata.tests_count,
                        compilation_time_us: result.metadata.compilation_time_us,
                        module_name: to_string(result.module_name),
                        # Tests with identical conditions to an earlier test —
                        # compiled but unreachable while the shadowing test is
                        # enabled.
                        duplicate_warnings: Map.get(result.metadata, :duplicate_warnings, [])
                      }}
                   end)
               }}
            else
              messages =
                Enum.map_join(errors, "; ", fn {test_type, {:error, error}} ->
                  "#{test_type}: #{inspect(error)}"
                end)

              Logger.error("Failed to compile tests: #{messages}")
              {:error, "Failed to compile tests: #{messages}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in compile_tests: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :get_compilation_status, :map do
      description """
      Get the current test compilation status for the tenant.

      Returns information about:
      - Current compilation status (idle, compiling, compiled, failed)
      - Whether compiled tests are enabled
      - Active version (if any)
      - Available versions
      - Last compilation time and error (if any)
      """

      run fn _input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          case TestsStorage.get_compilation_status(tenant_id) do
            {:ok, status} ->
              {:ok, format_compilation_status(status)}

            {:error, :not_found} ->
              {:ok,
               %{
                 status: "idle",
                 compiled_enabled: true,
                 active_versions: %{},
                 available_versions_by_type: %{},
                 compiled_at: nil,
                 compilation_time_us: nil,
                 error_message: nil
               }}

            {:error, error} ->
              Logger.error("Failed to get compilation status: #{inspect(error)}")
              {:error, "Failed to get compilation status: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_compilation_status: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :set_compiled_enabled, :map do
      description """
      Enable or disable compiled test execution.

      When disabled, the system uses interpreted matching regardless of
      whether compiled tests are available. This allows quick toggling
      without losing the compiled version.
      """

      argument :enabled, :boolean do
        description "Whether to enable compiled test execution"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          case TestsStorage.set_compiled_enabled(
                 tenant_id,
                 input.arguments[:enabled]
               ) do
            {:ok, status} ->
              {:ok,
               %{
                 success: true,
                 compiled_enabled: status.compiled_enabled,
                 active_version: status.active_version
               }}

            {:error, error} ->
              Logger.error("Failed to set compiled_enabled: #{inspect(error)}")
              {:error, "Failed to update setting: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in set_compiled_enabled: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :set_active_version, :map do
      description """
      Set the active compiled test version for a test type (mock or spy).

      Pass a version number to activate that compiled version, or null/nil
      to disable compiled tests of that type and use interpreted matching.
      """

      argument :test_type, :string do
        allow_nil? false
        description ~s(Test type to activate the version for: "mock" or "spy")
      end

      argument :version, :integer do
        description "Version number to activate, or null to disable"
      end

      run fn input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          test_type =
            case input.arguments[:test_type] do
              "mock" ->
                :mock

              "spy" ->
                :spy

              other ->
                throw({:error, ~s(Invalid test_type #{inspect(other)}: must be "mock" or "spy")})
            end

          version = input.arguments[:version]

          # If setting a version, load the module first
          if version do
            case TestsRuntime.load_module(tenant_id, test_type, version) do
              :ok ->
                :ok

              {:error, error} ->
                throw({:error, "Failed to load version #{version}: #{inspect(error)}"})
            end
          end

          case TestsStorage.set_active_version_by_type(tenant_id, test_type, version) do
            {:ok, status} ->
              {:ok,
               %{
                 success: true,
                 active_versions: status.active_versions || %{},
                 compiled_enabled: status.compiled_enabled
               }}

            {:error, :not_found} ->
              {:error, "No compilation status found. Compile tests first."}

            {:error, error} ->
              Logger.error("Failed to set active version: #{inspect(error)}")
              {:error, "Failed to set active version: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in set_active_version: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :list_compiled_versions, :map do
      description """
      List all available compiled test versions for the tenant, per test type.

      Mocks and spies compile into separate modules with independent version
      sequences, so versions are returned per type.
      """

      run fn _input, context ->
        try do
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required"})
          end

          results =
            for test_type <- [:mock, :spy] do
              {test_type, TestsStorage.list_version_details_by_type(tenant_id, test_type)}
            end

          case Enum.find(results, fn {_type, r} -> match?({:error, _}, r) end) do
            nil ->
              versions =
                Map.new(results, fn {test_type, {:ok, details}} -> {test_type, details} end)

              {:ok,
               %{
                 versions: versions,
                 count: versions |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
               }}

            {test_type, {:error, error}} ->
              Logger.error("Failed to list #{test_type} versions: #{inspect(error)}")
              {:error, "Failed to list #{test_type} versions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_compiled_versions: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end
  end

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

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :list_tests,
             :get_test,
             :list_test_executions,
             :list_scenarios,
             :get_scenario,
             :list_scenario_executions,
             :get_compilation_status,
             :list_compiled_versions
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([
             :create_test,
             :update_test,
             :delete_test,
             :create_test_from_exchange,
             :create_scenario,
             :update_scenario,
             :delete_scenario,
             :run_scenario,
             :compile_tests,
             :set_compiled_enabled,
             :set_active_version
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end
  end

  # Private helper functions

  # Convert Test struct to map for compiler
  defp test_to_map(test) do
    %{
      "id" => test.id,
      "name" => test.name,
      "type" => to_string(test.type),
      "enabled" => test.enabled,
      "priority" => test.priority,
      "conditions" => test.conditions || %{},
      "assertions" => test.assertions || %{},
      "status_code" => test.status_code,
      "response_headers" => test.response_headers || %{},
      "response_text_body" => test.response_text_body,
      "response_binary_body" => test.response_binary_body,
      "response_delay_ms" => test.response_delay_ms || 0,
      "response_content_type" => test.response_content_type,
      # environment_id drives runtime {{VARIABLE}} loading; inserted_at
      # drives interpreted-order tie-breaking (see TestsCompiler).
      "environment_id" => test.environment_id,
      "inserted_at" => test.inserted_at,
      "updated_at" => test.updated_at
    }
  end

  defp format_compilation_status(status) do
    %{
      status: status.status,
      compiled_enabled: status.compiled_enabled,
      active_versions: status.active_versions || %{},
      available_versions_by_type: status.available_versions_by_type || %{},
      module_version: status.module_version,
      compiled_at: status.compiled_at,
      compilation_time_us: status.compilation_time_us,
      tests_hash: status.tests_hash,
      error_message: status.error_message
    }
  end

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
    |> sort(id: :desc)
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
      matching_duration_us: execution.matching_duration_us,
      execution_duration_us: execution.execution_duration_us,
      response_time_us: execution.response_time_us,
      inserted_at: execution.inserted_at
    }
  end

  defp maybe_convert_type(attrs) do
    case Map.get(attrs, :type) do
      nil ->
        attrs

      "mock" ->
        Map.put(attrs, :type, :mock)

      "spy" ->
        Map.put(attrs, :type, :spy)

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

  # Scenario helper functions

  defp build_scenarios_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    Scenario
    |> apply_scenario_enabled_filter(arguments[:enabled])
    |> apply_schedule_enabled_filter(arguments[:schedule_enabled])
    |> sort(inserted_at: :desc)
    |> limit(limit)
  end

  defp apply_scenario_enabled_filter(query, nil), do: query

  defp apply_scenario_enabled_filter(query, enabled) do
    import Ash.Query
    filter(query, enabled == ^enabled)
  end

  defp apply_schedule_enabled_filter(query, nil), do: query

  defp apply_schedule_enabled_filter(query, schedule_enabled) do
    import Ash.Query
    filter(query, schedule_enabled == ^schedule_enabled)
  end

  defp build_scenario_executions_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    ScenarioExecution
    |> apply_scenario_id_filter(arguments[:scenario_id])
    |> apply_scenario_execution_result_filter(arguments[:execution_result])
    |> apply_triggered_by_filter(arguments[:triggered_by])
    |> sort(inserted_at: :desc)
    |> limit(limit)
  end

  defp apply_scenario_id_filter(query, nil), do: query
  defp apply_scenario_id_filter(query, ""), do: query

  defp apply_scenario_id_filter(query, scenario_id) do
    import Ash.Query
    filter(query, scenario_id == ^scenario_id)
  end

  defp apply_scenario_execution_result_filter(query, nil), do: query
  defp apply_scenario_execution_result_filter(query, ""), do: query

  defp apply_scenario_execution_result_filter(query, result) do
    import Ash.Query
    result_atom = String.to_existing_atom(result)
    filter(query, execution_result == ^result_atom)
  end

  defp apply_triggered_by_filter(query, nil), do: query
  defp apply_triggered_by_filter(query, ""), do: query

  defp apply_triggered_by_filter(query, triggered_by) do
    import Ash.Query
    trigger_atom = String.to_existing_atom(triggered_by)
    filter(query, triggered_by == ^trigger_atom)
  end

  defp format_scenario_summary(scenario) do
    %{
      id: scenario.id,
      name: scenario.name,
      description: scenario.description,
      enabled: scenario.enabled,
      schedule_enabled: scenario.schedule_enabled,
      webhook_enabled: scenario.webhook_enabled,
      steps_count: length(scenario.steps || []),
      last_executed_at: scenario.last_executed_at,
      last_execution_status: format_atom(scenario.last_execution_status),
      inserted_at: scenario.inserted_at
    }
  end

  defp format_scenario(scenario) do
    %{
      id: scenario.id,
      name: scenario.name,
      description: scenario.description,
      failure_mode: to_string(scenario.failure_mode),
      steps: scenario.steps,
      enabled: scenario.enabled,
      cron_schedule: scenario.cron_schedule,
      schedule_enabled: scenario.schedule_enabled,
      webhook_enabled: scenario.webhook_enabled,
      webhook_token: scenario.webhook_token,
      last_executed_at: scenario.last_executed_at,
      last_execution_status: format_atom(scenario.last_execution_status),
      inserted_at: scenario.inserted_at,
      updated_at: scenario.updated_at
    }
  end

  defp format_scenario_execution(execution) do
    %{
      id: execution.id,
      scenario_id: execution.scenario_id,
      execution_result: to_string(execution.execution_result),
      triggered_by: to_string(execution.triggered_by),
      started_at: execution.started_at,
      completed_at: execution.completed_at,
      duration_us: execution.duration_us,
      step_results: execution.step_results,
      steps_total: execution.steps_total,
      steps_passed: execution.steps_passed,
      steps_failed: execution.steps_failed,
      steps_skipped: execution.steps_skipped,
      failure_reason: execution.failure_reason,
      inserted_at: execution.inserted_at
    }
  end

  defp maybe_convert_failure_mode(attrs) do
    case Map.get(attrs, :failure_mode) do
      nil ->
        attrs

      "stop_on_first_failure" ->
        Map.put(attrs, :failure_mode, :stop_on_first_failure)

      "continue_all_steps" ->
        Map.put(attrs, :failure_mode, :continue_all_steps)

      other ->
        raise "Invalid failure_mode: #{other}"
    end
  end

  defp format_atom(nil), do: nil
  defp format_atom(atom) when is_atom(atom), do: to_string(atom)
  defp format_atom(other), do: other
end
