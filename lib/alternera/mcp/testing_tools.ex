defmodule Alternera.Mcp.TestingTools do
  @moduledoc """
  MCP tools for managing tests (mocks, spies, and probes) via the MCP protocol.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Compression
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Matching.Conditions
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Conventions
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Testing.Explore
  alias Alternera.Testing.MockScriptStarter
  alias Alternera.Testing.Scenario
  alias Alternera.Testing.ScenarioExecution
  alias Alternera.Testing.ScenarioExecutor
  alias Alternera.Testing.ScenarioMasking
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestDocument
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestFromExchange
  alias Alternera.Testing.TestMasking
  alias Alternera.Testing.TestMatcher
  require Ash.Query
  require Logger

  # The serve-time codings named in the two `response_content_encoding`
  # argument descriptions, from the one list `Test`'s constraint is built
  # from — so a coding added there is offered here without a second edit.
  @serve_time_codings Enum.join(Compression.serve_time_encodings(), ", ")

  # The three shapes of a test's host_pattern (Alternera.HostPattern).
  @host_pattern_shapes "an exact host (api.example.com), *.example.com for every host " <>
                         "below example.com, or a pattern (a glob such as " <>
                         "api-*.example.com, or a regular expression starting with ^), " <>
                         "each optionally followed by :port"

  alias Alternera.Mcp.DraftGuard
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.TestGuide

  actions do
    action :list_tests, :map do
      description """
      List tests (mocks and spies) with optional filtering, in the order
      the matcher tries them (priority, then the oldest first).

      Each row is short: id, name, type, enabled, priority, host_pattern,
      conditions as one line each, status_code, updated_at and the last
      execution's result. detail: true answers the whole test, as get_test.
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

      argument :detail, :boolean do
        description "true: each test whole (default false: short rows)"
        default false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          limit = input.arguments[:limit] || 100
          # One more than asked: whether there are more is `truncated`.
          query = build_tests_query(Map.put(input.arguments, :limit, limit + 1))

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          with {:ok, tests} <- Ash.read(query, read_opts),
               {:ok, total} <- count_tests(input.arguments, read_opts) do
            scope = MaskingAccess.scope(actor, tenant_id)
            format = if input.arguments[:detail], do: &format_test/1, else: &format_row/1
            shown = Enum.take(tests, limit)
            results = Enum.map(shown, &(&1 |> TestMasking.mask(scope) |> format.()))

            {:ok,
             %{
               tests: results,
               count: length(results),
               total: total,
               truncated: length(tests) > limit
             }}
          else
            {:error, error} ->
              ErrorLog.log("list tests", error)
              {:error, "Failed to list tests: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_tests: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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

      argument :as_text, :boolean do
        description "true: the test as text (YAML), the form check_test_changes and " <>
                      "save_test_changes take, with its updated_at"

        default false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.get(
                 Test,
                 input.arguments[:test_id],
                 Keyword.put(read_opts, :load, [:last_execution_result])
               ) do
            {:ok, nil} ->
              {:error, "Test not found"}

            {:ok, test} when input.arguments.as_text == true ->
              scope = MaskingAccess.scope(actor, tenant_id)

              {:ok,
               %{
                 id: test.id,
                 name: test.name,
                 type: to_string(test.type),
                 updated_at: test.updated_at,
                 text: Explore.text(test, scope)
               }}

            {:ok, test} ->
              scope = MaskingAccess.scope(actor, tenant_id)
              masked = TestMasking.mask(test, scope)
              {:ok, masked |> format_test() |> with_script_starter(masked, test)}

            {:error, error} ->
              ErrorLog.log("get test", error)
              {:error, "Failed to get test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_test: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :get_test_guide, :string do
      description """
      How to write a mock or a spy (`Mcp.TestGuide.brief/0`): the condition rows,
      a mock's answer and response_script, a spy's assertions, with
      examples a test runs. Not for a pipeline test: that goes in tests on
      check_pipeline_text.
      """

      run fn _input, _context -> {:ok, TestGuide.brief()} end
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

      argument :host_pattern, :string do
        description "The host the test answers for, checked before the conditions: " <>
                      @host_pattern_shapes <> ". Omit for any host."
      end

      argument :conditions, :map do
        description "What a request must have to match, every row of it; without any, the " <>
                      "test matches only a request that names it in its test-id header, " <>
                      "however host_pattern is set. An object of " <>
                      "numbered rows, such as " <>
                      ~s({"0": {"type": "method", "operator": "equals", "value": "GET"}, ) <>
                      ~s("1": {"type": "path", "operator": "equals", "pattern": "/health"}}. ) <>
                      "method takes a value; path, url and host a pattern with the operator " <>
                      "equals, starts_with, contains, regex or wildcard (url also " <>
                      "equals_without_query); header and query a field and a value."

        default %{}
      end

      argument :assertions, :map do
        description "Assertions configuration for spy tests"
        default %{}
      end

      argument :status_code, :integer do
        description "HTTP status code for mock response: a final status, 200..599 (a 1xx is refused); 200 when omitted. A spy does not need it"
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

      argument :concurrency_limit, :integer do
        description "Mock only: how many requests it answers at once, per proxy node, counted through the response delay (1..100000); past it a request queues or is refused"
      end

      argument :queue_size, :integer do
        description "Mock only: how many requests may wait for a free place under concurrency_limit (0..10000); 0 or unset refuses at once"
      end

      argument :queue_timeout_ms, :integer do
        description "Mock only: how long a request may wait in the queue, 0..60000 ms; unset is 30000"
      end

      argument :over_limit_status, :integer do
        description "Mock only: the status answered when the queue is full or the wait runs out, 200..599; unset is 503"
      end

      argument :response_content_encoding, :string do
        description "Content-Encoding re-applied to the body at serve time when the request accepts it: #{@serve_time_codings}; negotiate picks the client's preferred coding (null = serve as stored)"
      end

      argument :response_script, :string do
        description "Mock only: a Lua script run on every serve. It reads req (method, path, query, headers, body, client_ip, timestamp) and res (the stored status, headers, content_type, body); it returns the body as a string (a second value sets the Content-Type; json.encode sets application/json), or the whole response as a table { status = 201, headers = { Location = \"/x\" }, body = json.encode(...) }, each field optional (a missing one keeps the stored value; body is always a string); fail(type, message, status) answers an error. Returning nothing sends the stored response. Same Lua and helpers as a pipeline Script step (json, xml, obj, arr, map, store.*, tenant.var). get_test has a response_script_starter"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          unless tenant_id do
            throw({:error, "Tenant context required for creating tests"})
          end

          with {:error, message} <- check_conditions(input.arguments[:conditions]),
               do: throw({:error, message})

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
            host_pattern: input.arguments[:host_pattern],
            conditions: input.arguments[:conditions],
            assertions: input.arguments[:assertions],
            # 200 when not given, as the editor's New test starts: every test
            # stores one, and a spy, which answers nothing, has no reason to name it.
            status_code: input.arguments[:status_code] || 200,
            response_headers: input.arguments[:response_headers],
            response_text_body: input.arguments[:response_text_body],
            response_delay_ms: input.arguments[:response_delay_ms],
            concurrency_limit: input.arguments[:concurrency_limit],
            queue_size: input.arguments[:queue_size],
            queue_timeout_ms: input.arguments[:queue_timeout_ms],
            over_limit_status: input.arguments[:over_limit_status],
            response_content_encoding: input.arguments[:response_content_encoding],
            response_script: input.arguments[:response_script]
          }

          # Remove nil values
          attrs = Map.reject(attrs, fn {_k, v} -> is_nil(v) end)

          create_opts = [actor: actor, tenant: tenant_id]

          case Ash.create(Test, attrs, create_opts) do
            {:ok, test} ->
              scope = MaskingAccess.scope(actor, tenant_id)

              {:ok,
               test
               |> TestMasking.mask(scope)
               |> format_test()
               |> warn_unconditioned(test)
               |> Conventions.with_warnings(:test_name, test.name, tenant_id)}

            {:error, error} ->
              ErrorLog.log("create test", error)
              {:error, "Failed to create test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_test: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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

      argument :host_pattern, :string do
        description "Updated host the test answers for: " <>
                      @host_pattern_shapes <> "; pass \"*\" for any host. Omit to keep it."
      end

      argument :conditions, :map do
        description "Replaces the conditions, in create_test's shape: " <>
                      ~s({"0": {"type": "method", "operator": "equals", "value": "GET"}, ) <>
                      ~s("1": {"type": "path", "operator": "equals", "pattern": "/health"}})
      end

      argument :assertions, :map do
        description "Updated assertion configurations"
      end

      argument :status_code, :integer do
        description "Updated HTTP status code; a mock's must be a final status, 200..599"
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

      argument :concurrency_limit, :integer do
        description "Mock only: how many requests it answers at once, per proxy node, counted through the response delay (1..100000); past it a request queues or is refused"
      end

      argument :queue_size, :integer do
        description "Mock only: how many requests may wait for a free place under concurrency_limit (0..10000); 0 or unset refuses at once"
      end

      argument :queue_timeout_ms, :integer do
        description "Mock only: how long a request may wait in the queue, 0..60000 ms; unset is 30000"
      end

      argument :over_limit_status, :integer do
        description "Mock only: the status answered when the queue is full or the wait runs out, 200..599; unset is 503"
      end

      argument :response_content_encoding, :string do
        description "Content-Encoding re-applied at serve time (#{@serve_time_codings}, or negotiate for the client's preference); pass \"\" to clear"
      end

      argument :response_script, :string do
        description "Updated mock response script (see create_test); pass \"\" to remove it and serve the stored response"
      end

      argument :expected_updated_at, :string do
        description "ISO 8601 timestamp: the test's `updated_at` as you last read it, copied exactly (microseconds included; a rounded value never matches). The update is refused (the error starts with `stale`) if the test changed since; the error gives the current updated_at and who changed it. Omit to update regardless"
      end

      argument :force, :boolean do
        description "true to save although people or agents have the test's draft open. Their unsaved drafts are not discarded but go stale: each editor shows the test changed and must take this version or overwrite it. Omit to be refused with `editing_session_open`, naming them, and join their draft with join_editing_session (kind \"test\") instead"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          tenant_id = context.tenant

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          with :ok <- check_conditions(input.arguments[:conditions]),
               {:ok, expected} <-
                 DraftGuard.parse_expected_updated_at(
                   input.arguments[:expected_updated_at],
                   "update_test"
                 ) do
            case Ash.get(Test, input.arguments[:test_id], read_opts) do
              {:ok, nil} ->
                {:error, "Test not found"}

              {:ok, test} ->
                # Build update attributes from provided arguments
                attrs =
                  input.arguments
                  |> Map.drop([:test_id, :expected_updated_at, :force])
                  |> Map.reject(fn {_k, v} -> is_nil(v) end)
                  |> maybe_convert_type()
                  |> then(&if expected, do: Map.put(&1, :expected_updated_at, expected), else: &1)

                update_opts = [actor: actor, tenant: tenant_id]

                with :ok <-
                       DraftGuard.check(
                         test.tenant_id,
                         :test,
                         test.id,
                         input.arguments[:force] == true,
                         actor
                       ) do
                  case Ash.update(test, attrs, update_opts) do
                    {:ok, updated_test} ->
                      scope = MaskingAccess.scope(actor, tenant_id)

                      {:ok,
                       updated_test
                       |> TestMasking.mask(scope)
                       |> format_test()
                       |> Conventions.with_warnings(
                         :test_name,
                         input.arguments[:name] && updated_test.name,
                         tenant_id
                       )}

                    {:error, error} ->
                      ErrorLog.log("update test", error)

                      {:error,
                       DraftGuard.stale_message(error, "test") ||
                         "Failed to update test: #{inspect(error)}"}
                  end
                end

              {:error, error} ->
                ErrorLog.log("get test for update", error)
                {:error, "Failed to get test: #{inspect(error)}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in update_test: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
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
                  ErrorLog.log("delete test", error)
                  {:error, "Failed to delete test: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get test for deletion", error)
              {:error, "Failed to get test: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_test: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :list_test_executions, :map do
      description """
      List test execution history with optional filtering.

      Shows when tests matched requests and their results, newest first.
      Without test_id only the latest period is read: one day, week or month,
      as the tenant partitions its traffic. Values the tenant masks come
      masked to a caller who may not see them.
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

          query = build_executions_query(input.arguments, tenant_id)

          read_opts =
            if tenant_id do
              [actor: actor, tenant: tenant_id]
            else
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              scope = MaskingAccess.scope(actor, tenant_id)
              results = Enum.map(executions, &format_execution(&1, scope))
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list test executions", error)
              {:error, "Failed to list test executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_test_executions: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end

    action :create_test_from_exchange, :map do
      description """
      Create a test from an existing HTTP exchange.

      This copies the request and response data from a captured HTTP exchange
      to create a new mock or spy test. The test will be linked to the
      original exchange via created_from_request_id.

      Not a pipeline test: to prove what a pipeline does to this request,
      call get_pipeline_text with exchange_id.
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
              # Feature 038: an aborted exchange is not what the endpoint serves.
              unless TestFromExchange.completed?(exchange) do
                throw({:error, TestFromExchange.not_completed_message(exchange)})
              end

              # Check if exchange has a response
              unless exchange.status_code do
                throw({:error, "Exchange has no response yet"})
              end

              if type_atom == :mock and not TestFromExchange.mockable_status?(exchange) do
                throw({:error, TestFromExchange.not_mockable_status_message(exchange)})
              end

              test_params =
                TestFromExchange.params(exchange, type_atom, tenant_id,
                  name: input.arguments[:name],
                  enabled: input.arguments[:enabled],
                  priority: input.arguments[:priority]
                )

              create_opts = [actor: actor, tenant: tenant_id]

              case Ash.create(Test, test_params, create_opts) do
                {:ok, test} ->
                  scope = MaskingAccess.scope(actor, tenant_id)

                  masked = TestMasking.mask(test, scope)

                  {:ok,
                   masked
                   |> format_test_with_exchange_info(exchange, scope)
                   |> with_source_check(test, exchange)
                   |> with_script_starter(masked, test)}

                {:error, error} ->
                  ErrorLog.log("create test from exchange", error)
                  {:error, "Failed to create test: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get exchange", error)
              {:error, "Failed to get exchange: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_test_from_exchange: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, scenarios} ->
              results = Enum.map(scenarios, &format_scenario_summary/1)
              {:ok, %{scenarios: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list scenarios", error)
              {:error, "Failed to list scenarios: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_scenarios: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.get(Scenario, input.arguments[:scenario_id], read_opts) do
            {:ok, nil} ->
              {:error, "Scenario not found"}

            {:ok, scenario} ->
              {:ok, format_scenario(scenario)}

            {:error, error} ->
              ErrorLog.log("get scenario", error)
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_scenario: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              ErrorLog.log("create scenario", error)
              {:error, "Failed to create scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_scenario: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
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
                  ErrorLog.log("update scenario", error)
                  {:error, "Failed to update scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get scenario for update", error)
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_scenario: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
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
                  ErrorLog.log("delete scenario", error)
                  {:error, "Failed to delete scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get scenario for deletion", error)
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_scenario: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
                  {:ok, format_scenario_execution(execution, actor)}

                {:error, error} ->
                  ErrorLog.log("execute scenario", error)
                  {:error, "Failed to execute scenario: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get scenario", error)
              {:error, "Failed to get scenario: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in run_scenario: #{Exception.message(error)}")
            ToolFailure.rescued(error)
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
              [actor: Alternera.SystemActor.new()]
            end

          case Ash.read(query, read_opts) do
            {:ok, executions} ->
              results = Enum.map(executions, &format_scenario_execution(&1, actor))
              {:ok, %{executions: results, count: length(results)}}

            {:error, error} ->
              ErrorLog.log("list scenario executions", error)
              {:error, "Failed to list scenario executions: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_scenario_executions: #{Exception.message(error)}")
            ToolFailure.rescued(error)
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :list_tests,
             :get_test,
             :get_test_guide,
             :list_test_executions,
             :list_scenarios,
             :get_scenario,
             :list_scenario_executions
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :create_test,
             :update_test,
             :delete_test,
             :create_test_from_exchange,
             :create_scenario,
             :update_scenario,
             :delete_scenario,
             :run_scenario
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # Private helper functions

  defp build_tests_query(arguments) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    Test
    |> apply_type_filter(arguments[:type])
    |> exclude_probes_unless_enabled()
    |> apply_enabled_filter(arguments[:enabled])
    |> sort(priority: :asc, inserted_at: :asc)
    # One correlated lookup per returned test, as the Tests page does.
    |> load(:last_execution_result)
    |> limit(limit)
  end

  defp count_tests(arguments, read_opts) do
    Test
    |> apply_type_filter(arguments[:type])
    |> exclude_probes_unless_enabled()
    |> apply_enabled_filter(arguments[:enabled])
    |> Ash.count(read_opts)
  end

  defp apply_type_filter(query, nil), do: query
  defp apply_type_filter(query, ""), do: query

  defp apply_type_filter(query, type) do
    import Ash.Query
    type_atom = String.to_existing_atom(type)
    filter(query, type == ^type_atom)
  end

  # Probes are an unfinished feature behind `Features.probes_enabled?/0`;
  # with the flag off, list_tests does not return them.
  defp exclude_probes_unless_enabled(query) do
    import Ash.Query

    if Alternera.Features.probes_enabled?() do
      query
    else
      filter(query, type != :probe)
    end
  end

  defp apply_enabled_filter(query, nil), do: query

  defp apply_enabled_filter(query, enabled) do
    import Ash.Query
    filter(query, enabled == ^enabled)
  end

  defp build_executions_query(arguments, tenant_id) do
    import Ash.Query

    limit = Map.get(arguments, :limit) || 100

    TestExecution
    |> apply_test_id_filter(arguments[:test_id])
    |> apply_execution_result_filter(arguments[:execution_result])
    |> apply_execution_type_filter(arguments[:execution_type])
    |> bound_executions(arguments[:test_id], tenant_id)
    # The assertions name the headers and params the results are about.
    |> load(:test)
    |> sort(id: :desc)
    |> limit(limit)
  end

  # The executions table is partitioned by time and refuses a read without a
  # bound (`TimeRangeRequired`).
  defp bound_executions(query, test_id, tenant_id) when test_id in [nil, ""] do
    import Ash.Query

    floor = tenant_id |> TrafficQuery.default_lookback_start() |> UUIDv7.from_datetime()
    filter(query, id >= ^floor)
  end

  defp bound_executions(query, _test_id, _tenant_id),
    do: TrafficQuery.all_history(query, "the latest executions of one test, for its history")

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
      host_pattern: test.host_pattern,
      conditions: test.conditions,
      assertions: test.assertions,
      status_code: test.status_code,
      response_headers: test.response_headers,
      response_text_body: test.response_text_body,
      response_delay_ms: test.response_delay_ms,
      concurrency_limit: test.concurrency_limit,
      queue_size: test.queue_size,
      queue_timeout_ms: test.queue_timeout_ms,
      over_limit_status: test.over_limit_status,
      response_content_encoding: test.response_content_encoding,
      response_script: test.response_script,
      update_available: test.update_available,
      inserted_at: test.inserted_at,
      updated_at: test.updated_at
    }
    |> put_last_execution_result(test)
  end

  # list_tests' short row: what tells tests apart and what they match, the
  # conditions one line each; get_test (or detail: true) has the rest.
  defp format_row(test) do
    %{
      id: test.id,
      name: test.name,
      type: to_string(test.type),
      enabled: test.enabled,
      priority: test.priority,
      host_pattern: test.host_pattern,
      conditions: condition_lines(test.conditions),
      updated_at: test.updated_at
    }
    |> then(&if(test.type == :mock, do: Map.put(&1, :status_code, test.status_code), else: &1))
    |> then(&if(test.update_available, do: Map.put(&1, :update_available, true), else: &1))
    |> put_last_execution_result(test)
  end

  defp condition_lines(conditions) do
    for row <- TestDocument.condition_rows(conditions), is_map(row) do
      [
        row["type"],
        row["field"] || row["name"],
        row["operator"],
        row["pattern"] || row["value"],
        if(row["enabled"] == false, do: "(off)")
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map_join(" ", &to_string/1)
    end
  end

  # The aggregate is loaded where tests are read (list_tests, get_test); a
  # test returned by a write does not carry it, and then the key is left out
  # rather than answering nil, which would read as "no execution since the
  # last save".
  defp put_last_execution_result(formatted, %{last_execution_result: result})
       when not is_struct(result, Ash.NotLoaded),
       do: Map.put(formatted, :last_execution_result, result && to_string(result))

  defp put_last_execution_result(formatted, _test), do: formatted

  defp format_execution(execution, scope) do
    %{
      id: execution.id,
      test_id: execution.test_id,
      http_exchange_id: execution.http_exchange_id,
      match_type: to_string(execution.match_type),
      matched_conditions:
        TestDisplayMasking.matched_conditions(execution.matched_conditions, scope),
      execution_type: to_string(execution.execution_type),
      execution_result: to_string(execution.execution_result),
      assertion_results: TestDisplayMasking.assertion_results(execution, scope),
      failure_reason: TestDisplayMasking.failure_reason(execution, scope),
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

  # Format test with additional exchange info for create_test_from_exchange.
  # `test` is expected already masked (TestMasking.mask/2); the source
  # exchange's URL is masked here with the same scope, since its query
  # string can carry the same values the exchange masking hides elsewhere.
  defp format_test_with_exchange_info(test, exchange, scope) do
    format_test(test)
    |> Map.merge(%{
      created_from_exchange: %{
        exchange_id: exchange.id,
        method: exchange.method,
        url: DataMasker.mask_url_query(exchange.url, scope),
        status_code: exchange.status_code,
        captured_at: exchange.created_at
      }
    })
  end

  # The check the test editor shows beside each condition of a test linked to
  # an exchange (its mismatch badge): every condition evaluated against the
  # exchange's own request with `TestMatcher.evaluate_condition_with_details/2`.
  # A mock or spy built from an exchange that sent no test-id header gets a
  # freshly minted one as a condition (`TestIdHeader`), so it answers only a
  # request that sends that header, not the exchange it came from; the editor
  # says so on that condition before the operator saves, and an agent reads it
  # here, after the create, where it can still change the conditions.
  defp with_source_check(result, %{type: type} = test, exchange) when type in [:mock, :spy] do
    request = source_request(exchange)

    mismatches =
      for {key, condition} <- Enum.sort_by(test.conditions || %{}, &elem(&1, 0)),
          is_map(condition),
          Map.get(condition, "enabled", true) != false,
          match?({:no_match, _}, TestMatcher.evaluate_condition_with_details(condition, request)) do
        %{condition: key, type: condition["type"], field: condition["field"]}
        |> Map.reject(fn {_k, v} -> is_nil(v) end)
      end

    if mismatches == [] do
      Map.put(result, :matches_source_exchange, true)
    else
      Map.merge(result, %{
        matches_source_exchange: false,
        mismatched_conditions: mismatches,
        warning:
          "The exchange this #{type} was made from does not meet these conditions, so the " <>
            "#{type} does not match requests like it: a test-id header condition matches only " <>
            "a request that sends that header. To match requests like the exchange, call " <>
            "update_test with conditions that leave these out (conditions replaces the whole set)."
      })
    end
  end

  defp with_source_check(result, _test, _exchange), do: result

  # A mock without a script gets the mock editor's *Convert to script*
  # (`MockScriptStarter`): its stored answer written out as the Lua that
  # sends it, to make it dynamic by replacing a value with an expression.
  # It writes the body's values, so it is built from the test as the
  # caller sees it: a body masking changed is left out of the script (which
  # then sends the stored one, `res.body`), never written with a token in
  # place of the value it stands for.
  defp with_script_starter(result, masked, %{type: :mock, response_script: script} = test)
       when script in [nil, ""] do
    body = if masked.response_text_body == test.response_text_body, do: test.response_text_body

    Map.merge(result, %{
      response_script_starter:
        MockScriptStarter.starter(%{
          status: test.status_code,
          headers: masked.response_headers || %{},
          body: body,
          content_type: test.response_content_type
        }),
      note:
        "To make this mock's answer depend on the request, save response_script_starter as " <>
          "response_script with update_test and change only the values that depend on it: it " <>
          "sends the stored answer as it is until you do. To answer other paths too, give its " <>
          "path row operator starts_with (a prefix) or regex: equals matches its one path only."
    })
  end

  defp with_script_starter(result, _masked, _test), do: result

  defp source_request(exchange) do
    uri = URI.parse(exchange.url || "")
    query = uri.query

    %{
      method: exchange.method || "",
      url: exchange.url,
      path: uri.path || "/",
      host: uri.host || "",
      scheme: uri.scheme || "http",
      protocol: uri.scheme || "http",
      port: uri.port,
      headers: exchange.request_headers || %{},
      query_string: query,
      query_params: if(query, do: URI.decode_query(query), else: %{}),
      body: "",
      client_ip: exchange.client_ip || ""
    }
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

  # A field the caller's role may not see (Scenario's field policy on the
  # webhook token) is reported as absent rather than as a struct.
  defp visible_field(%Ash.ForbiddenField{}), do: nil
  defp visible_field(value), do: value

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
      webhook_token: visible_field(scenario.webhook_token),
      last_executed_at: scenario.last_executed_at,
      last_execution_status: format_atom(scenario.last_execution_status),
      inserted_at: scenario.inserted_at,
      updated_at: scenario.updated_at
    }
  end

  # The steps hold recorded values: masked for the caller, by the tenant of
  # the execution (a list without a tenant spans several).
  defp format_scenario_execution(execution, actor) do
    scope = MaskingAccess.scope(actor, execution.tenant_id)
    execution = ScenarioMasking.mask(execution, scope)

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

  # A mock or spy without conditions answers only a request that names it
  # in its test-id header, which a caller rarely means: say so in the
  # result, where an assistant reads it right after the call.
  defp warn_unconditioned(result, %{type: type, conditions: conditions})
       when type in [:mock, :spy] and conditions in [nil, %{}, []] do
    Map.put(
      result,
      :warning,
      "This #{type} has no conditions, so it matches only a request that names it in its " <>
        "test-id header, whatever its host_pattern. To match requests by method and path, " <>
        "set conditions with update_test."
    )
  end

  defp warn_unconditioned(result, _test), do: result

  # A condition row with no type, or one no matcher reads, never matches
  # and is saved without a word; refused here instead, naming the row, so
  # an assistant that guessed the shape can correct it. The legacy types
  # the matcher still reads are accepted.
  @condition_types Conditions.types() ++
                     ~w(headers scheme header_exists header_equals query_param_exists
                        user_agent content_type)

  defp check_conditions(conditions) when is_map(conditions) do
    conditions
    |> Enum.sort()
    |> Enum.find_value(:ok, fn
      {key, %{"type" => type} = row} when type in @condition_types ->
        missing_part(key, type, row)

      {key, row} ->
        {:error,
         "Condition #{inspect(key)} #{inspect(row)} has no known \"type\". Each row is " <>
           ~s({"type": "path", "operator": "equals", "pattern": "/health"} or ) <>
           ~s({"type": "method", "operator": "equals", "value": "GET"}; types: ) <>
           Enum.join(Conditions.types(), ", ") <> "."}
    end)
  end

  defp check_conditions(_conditions), do: :ok

  # A row of a known type without what its type compares, read as the
  # matcher reads it (`Conditions.host_pattern/1`, `field_name/2`): such a
  # row matches no request, and the test is saved inert. A model wrote
  # `"path": "/orders/1"` for a path row's pattern, and the spy it saved
  # never matched.
  defp missing_part(key, type, row) when type in ["path", "url", "host"] do
    if Conditions.host_pattern(row) == "",
      do:
        {:error,
         "Condition #{inspect(key)} #{inspect(row)} has no pattern: a #{type} row compares " <>
           ~s("pattern", such as {"type": "#{type}", "operator": "equals", "pattern": ) <>
           ~s("#{example_pattern(type)}"}.)}
  end

  defp missing_part(key, "method", row) do
    unless is_binary(row["value"]) and row["value"] != "",
      do:
        {:error,
         "Condition #{inspect(key)} #{inspect(row)} has no value: a method row is " <>
           ~s({"type": "method", "operator": "equals", "value": "GET"}.)}
  end

  defp missing_part(key, type, row) when type in ["header", "query"] do
    if is_nil(Conditions.field_name(row, String.to_existing_atom(type))),
      do:
        {:error,
         "Condition #{inspect(key)} #{inspect(row)} names no #{type}: give its name as " <>
           ~s("field" and the value as "value", such as {"type": "#{type}", "field": ) <>
           ~s("X-Team", "operator": "equals", "value": "shop"}.)}
  end

  defp missing_part(_key, _type, _row), do: nil

  defp example_pattern("path"), do: "/health"
  defp example_pattern("url"), do: "http://api.example.com/health"
  defp example_pattern("host"), do: "api.example.com"
end
