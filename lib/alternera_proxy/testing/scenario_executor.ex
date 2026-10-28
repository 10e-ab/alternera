defmodule AlterneraProxy.Testing.ScenarioExecutor do
  @moduledoc """
  Executes scenarios by orchestrating test steps.

  Handles:
  - Enabling/disabling mocks
  - Running request tests
  - Verifying assert triggers
  - Wait delays
  - Result aggregation
  - Cleanup on completion (always disables mocks that were enabled)
  """

  require Logger

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Testing.{ProbeExecutor, Scenario, ScenarioExecution, Test, TestExecution}

  @doc """
  Executes a scenario and records the results.

  If the scenario has environment_ids configured, it runs once per environment.
  If no environments are configured, it runs once with global variables only.

  Options:
  - :triggered_by - :manual (default), :scheduled, :webhook, :api
  - :actor - the actor performing the operation

  Returns:
  - {:ok, [execution]} for single environment (or global)
  - {:ok, [executions]} for multiple environments
  - {:error, reason} if all executions fail
  """
  def execute(%Scenario{} = scenario, tenant_id, opts \\ []) do
    triggered_by = Keyword.get(opts, :triggered_by, :manual)
    actor = Keyword.get(opts, :actor)
    # `%{environment_id => execution_id}` — lets a caller that answers before
    # the run finishes (the webhook) hand out ids that will really exist.
    execution_ids = Keyword.get(opts, :execution_ids, %{})

    environment_ids = environment_ids(scenario)

    Logger.info(
      "[ScenarioExecutor] Executing scenario #{scenario.id} (#{scenario.name}) " <>
        "for #{length(environment_ids)} environment(s)"
    )

    # Execute for each environment
    results =
      Enum.map(environment_ids, fn environment_id ->
        execute_for_environment(
          scenario,
          tenant_id,
          environment_id,
          triggered_by,
          actor,
          Map.get(execution_ids, environment_id)
        )
      end)

    # Aggregate results
    successes = Enum.filter(results, fn {status, _} -> status == :ok end)
    failures = Enum.filter(results, fn {status, _} -> status == :error end)

    cond do
      Enum.empty?(failures) ->
        {:ok, Enum.map(successes, fn {:ok, exec} -> exec end)}

      Enum.empty?(successes) ->
        # All failed, return first error
        {:error, elem(hd(failures), 1)}

      true ->
        # Partial success
        {:ok, Enum.map(successes, fn {:ok, exec} -> exec end)}
    end
  end

  @doc """
  The environments a scenario runs for: its `environment_ids`, or `[nil]`
  (one global run) when it names none. One `ScenarioExecution` row is
  created per entry.

  Deduplicated, because nothing validates uniqueness on the way in — the
  attribute is a plain `{:array, :uuid}` writable over JSON:API and MCP — and
  a repeated environment is a data error rather than a request for two
  identical runs. It used to be worse than a wasted run: a caller that
  pre-mints one execution id per environment (the webhook) handed the same id
  to both entries, so the second `Ash.create` collided on the primary key and
  was swallowed by the partial-success aggregation above, leaving a promised
  execution id that never existed.
  """
  @spec environment_ids(Scenario.t()) :: [String.t() | nil]
  def environment_ids(%Scenario{environment_ids: ids}) when is_list(ids) and ids != [],
    do: Enum.uniq(ids)

  def environment_ids(%Scenario{}), do: [nil]

  defp execute_for_environment(
         scenario,
         tenant_id,
         environment_id,
         triggered_by,
         actor,
         execution_id
       ) do
    env_label = if environment_id, do: "env:#{environment_id}", else: "global"
    Logger.info("[ScenarioExecutor] Running scenario #{scenario.id} for #{env_label}")

    started_at = DateTime.utc_now()
    start_time = System.monotonic_time(:microsecond)

    do_execute(
      scenario,
      tenant_id,
      environment_id,
      triggered_by,
      actor,
      started_at,
      start_time,
      execution_id
    )
  end

  defp do_execute(
         scenario,
         tenant_id,
         environment_id,
         triggered_by,
         actor,
         started_at,
         start_time,
         execution_id
       ) do
    # Sort steps by order
    steps = Enum.sort_by(scenario.steps, & &1["order"])

    # Create execution record at START with :running status
    # This gives us an ID to pass through to probe/mock executions
    initial_attrs = %{
      tenant_id: tenant_id,
      scenario_id: scenario.id,
      execution_result: :running,
      triggered_by: triggered_by,
      started_at: started_at,
      steps_total: length(steps)
    }

    initial_changeset =
      ScenarioExecution
      |> Ash.Changeset.for_create(:create, initial_attrs,
        tenant: tenant_id,
        actor: AlterneraProxy.SystemActor.new()
      )
      |> maybe_force_execution_id(execution_id)

    case Ash.create(initial_changeset) do
      {:ok, execution} ->
        # Execute steps, passing the scenario_execution_id and environment_id
        {step_results, final_status, enabled_mocks} =
          execute_steps(
            steps,
            tenant_id,
            actor,
            scenario.failure_mode,
            started_at,
            execution.id,
            environment_id
          )

        # Disable any mocks this scenario enabled that weren't explicitly disabled.
        # Runs on every completion path (success or step failure); step executors
        # convert errors to data rather than raising, so no try/after is needed.
        cleanup_enabled_mocks(enabled_mocks, tenant_id, actor)

        # Calculate final metrics
        completed_at = DateTime.utc_now()
        duration_us = System.monotonic_time(:microsecond) - start_time

        steps_passed = Enum.count(step_results, &(&1.result == :success))
        steps_failed = Enum.count(step_results, &(&1.result in [:failure, :error]))
        steps_skipped = Enum.count(step_results, &(&1.result == :skipped))

        execution_result = determine_execution_result(final_status, steps_passed, steps_failed)

        failure_reason =
          case execution_result do
            :success -> nil
            :partial_success -> "Some steps failed but execution continued"
            _ -> find_first_failure_reason(step_results)
          end

        # Update execution record with final results
        update_attrs = %{
          execution_result: execution_result,
          completed_at: completed_at,
          duration_us: duration_us,
          step_results: step_results,
          steps_passed: steps_passed,
          steps_failed: steps_failed,
          steps_skipped: steps_skipped,
          failure_reason: failure_reason
        }

        case Ash.update(execution, update_attrs,
               tenant: tenant_id,
               actor: AlterneraProxy.SystemActor.new()
             ) do
          {:ok, updated_execution} ->
            Logger.info(
              "[ScenarioExecutor] Scenario #{scenario.id} completed: #{execution_result}"
            )

            update_scenario_execution_status(scenario, execution_result, completed_at, actor)

            # Broadcast execution result to LiveView
            Phoenix.PubSub.broadcast(
              AlterneraProxy.PubSub,
              "tenant:#{tenant_id}:scenarios",
              {:scenario_execution, updated_execution.scenario_id,
               updated_execution.execution_result}
            )

            {:ok, updated_execution}

          {:error, error} ->
            Logger.error(
              "[ScenarioExecutor] Failed to update execution record: #{inspect(error)}"
            )

            {:error, error}
        end

      {:error, error} ->
        Logger.error("[ScenarioExecutor] Failed to create execution record: #{inspect(error)}")
        {:error, error}
    end
  end

  defp execute_steps(
         steps,
         tenant_id,
         actor,
         failure_mode,
         scenario_started_at,
         scenario_execution_id,
         environment_id
       ) do
    initial_state = {[], :success, []}

    Enum.reduce_while(steps, initial_state, fn step, {results, status, enabled_mocks} ->
      step_start = DateTime.utc_now()
      step_start_mono = System.monotonic_time(:microsecond)

      step_result =
        execute_step(
          step,
          tenant_id,
          actor,
          scenario_started_at,
          scenario_execution_id,
          environment_id
        )

      step_end = DateTime.utc_now()
      step_duration = System.monotonic_time(:microsecond) - step_start_mono

      result_entry = %{
        step_order: step["order"],
        step_type: step["step_type"],
        step_name: step["name"],
        test_id: step["test_id"],
        result: step_result.result,
        started_at: step_start,
        completed_at: step_end,
        duration_us: step_duration,
        details: step_result.details,
        error_message: step_result.error_message
      }

      new_results = results ++ [result_entry]
      new_enabled_mocks = apply_mock_change(enabled_mocks, step_result)

      # Determine if we should continue
      should_stop =
        step_result.result in [:failure, :error] and
          not step_continue_on_failure?(step, failure_mode)

      if should_stop do
        # Mark remaining steps as skipped
        remaining_steps = Enum.filter(steps, &(&1["order"] > step["order"]))

        skipped_results =
          Enum.map(remaining_steps, fn s ->
            %{
              step_order: s["order"],
              step_type: s["step_type"],
              step_name: s["name"],
              test_id: s["test_id"],
              result: :skipped,
              started_at: nil,
              completed_at: nil,
              duration_us: 0,
              details: %{},
              error_message: nil
            }
          end)

        {:halt, {new_results ++ skipped_results, :stopped, new_enabled_mocks}}
      else
        new_status =
          if step_result.result in [:failure, :error], do: :partial_failure, else: status

        {:cont, {new_results, new_status, new_enabled_mocks}}
      end
    end)
  end

  # Track which mocks a scenario has enabled (and not yet explicitly disabled) so
  # `do_execute` can revert them once the scenario finishes. The delta is carried
  # on the step result map by the enable_mock/disable_mock step handlers.
  defp apply_mock_change(enabled_mocks, %{mock_change: {:enabled, test_id}}) do
    [test_id | enabled_mocks]
  end

  defp apply_mock_change(enabled_mocks, %{mock_change: {:disabled, test_id}}) do
    List.delete(enabled_mocks, test_id)
  end

  defp apply_mock_change(enabled_mocks, _step_result), do: enabled_mocks

  defp execute_step(
         %{"step_type" => "enable_mock", "test_id" => test_id},
         tenant_id,
         actor,
         _scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    Logger.debug("[ScenarioExecutor] Enabling mock #{test_id}")

    case enable_mock(test_id, tenant_id, actor) do
      {:ok, previous_state, test_info} ->
        # Signal the tracked-mock delta to execute_steps for later cleanup
        %{
          result: :success,
          details: %{
            previous_state: previous_state,
            test_name: test_info.name,
            test_id: test_id
          },
          error_message: nil,
          mock_change: {:enabled, test_id}
        }

      {:error, reason} ->
        Logger.error("[ScenarioExecutor] Failed to enable mock #{test_id}: #{reason}")
        %{result: :error, details: %{test_id: test_id}, error_message: reason}
    end
  end

  defp execute_step(
         %{"step_type" => "disable_mock", "test_id" => test_id},
         tenant_id,
         actor,
         _scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    Logger.debug("[ScenarioExecutor] Disabling mock #{test_id}")

    case disable_mock(test_id, tenant_id, actor) do
      {:ok, previous_state, test_info} ->
        # Explicitly disabled, so drop it from the tracked-for-cleanup set
        %{
          result: :success,
          details: %{
            previous_state: previous_state,
            test_name: test_info.name,
            test_id: test_id
          },
          error_message: nil,
          mock_change: {:disabled, test_id}
        }

      {:error, reason} ->
        Logger.error("[ScenarioExecutor] Failed to disable mock #{test_id}: #{reason}")
        %{result: :error, details: %{test_id: test_id}, error_message: reason}
    end
  end

  defp execute_step(
         %{"step_type" => "run_request", "test_id" => test_id},
         tenant_id,
         actor,
         _scenario_started_at,
         scenario_execution_id,
         environment_id
       ) do
    Logger.debug("[ScenarioExecutor] Running request test #{test_id}")

    case run_request_test(test_id, tenant_id, actor, scenario_execution_id, environment_id) do
      {:ok, execution, test_info} ->
        build_request_step_result(execution, test_info, tenant_id)

      {:error, reason} ->
        Logger.error(
          "[ScenarioExecutor] Failed to run request test #{test_id}: #{inspect(reason)}"
        )

        %{result: :error, details: %{}, error_message: inspect(reason)}
    end
  end

  defp execute_step(
         %{"step_type" => "verify_mock", "test_id" => test_id} = step,
         tenant_id,
         _actor,
         scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    Logger.debug("[ScenarioExecutor] Verifying mock #{test_id}")

    min_count = get_in(step, ["config", "min_count"]) || 1

    case verify_test_triggered(test_id, tenant_id, scenario_started_at, :mock) do
      {:ok, count} when count >= min_count ->
        %{
          result: :success,
          details: %{trigger_count: count, min_count: min_count},
          error_message: nil
        }

      {:ok, count} ->
        %{
          result: :failure,
          details: %{trigger_count: count, min_count: min_count},
          error_message: "Mock was triggered #{count} times, expected at least #{min_count}"
        }

      {:error, reason} ->
        Logger.error("[ScenarioExecutor] Failed to verify mock #{test_id}: #{reason}")
        %{result: :error, details: %{}, error_message: reason}
    end
  end

  defp execute_step(
         %{"step_type" => "verify_spy", "test_id" => test_id} = step,
         tenant_id,
         _actor,
         scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    Logger.debug("[ScenarioExecutor] Verifying spy #{test_id}")

    min_count = get_in(step, ["config", "min_count"]) || 1

    case verify_test_triggered(test_id, tenant_id, scenario_started_at, :spy) do
      {:ok, count} when count >= min_count ->
        %{
          result: :success,
          details: %{trigger_count: count, min_count: min_count},
          error_message: nil
        }

      {:ok, count} ->
        %{
          result: :failure,
          details: %{trigger_count: count, min_count: min_count},
          error_message: "Spy was triggered #{count} times, expected at least #{min_count}"
        }

      {:error, reason} ->
        Logger.error("[ScenarioExecutor] Failed to verify spy #{test_id}: #{reason}")
        %{result: :error, details: %{}, error_message: reason}
    end
  end

  # Legacy support for verify_assert (maps to verify_spy)
  defp execute_step(
         %{"step_type" => "verify_assert"} = step,
         tenant_id,
         actor,
         scenario_started_at,
         scenario_execution_id,
         environment_id
       ) do
    # Map verify_assert to verify_spy for backwards compatibility
    execute_step(
      Map.put(step, "step_type", "verify_spy"),
      tenant_id,
      actor,
      scenario_started_at,
      scenario_execution_id,
      environment_id
    )
  end

  defp execute_step(
         %{"step_type" => "wait_ms", "config" => %{"duration_ms" => duration}},
         _tenant_id,
         _actor,
         _scenario_started_at,
         _scenario_execution_id,
         _environment_id
       )
       when is_integer(duration) and duration > 0 do
    Logger.debug("[ScenarioExecutor] Waiting #{duration}ms")
    Process.sleep(duration)
    %{result: :success, details: %{waited_ms: duration}, error_message: nil}
  end

  defp execute_step(
         %{"step_type" => "wait_ms"} = step,
         _tenant_id,
         _actor,
         _scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    # Warning, not error: a tenant authored this step, and ScenarioScheduler
    # retries scheduled scenarios every minute. The tenant sees the :error
    # step result below.
    Logger.warning("[ScenarioExecutor] Invalid wait_ms step: #{inspect(step)}")
    %{result: :error, details: %{}, error_message: "Invalid duration_ms configuration"}
  end

  defp execute_step(
         step,
         _tenant_id,
         _actor,
         _scenario_started_at,
         _scenario_execution_id,
         _environment_id
       ) do
    # Warning, not error: a tenant authored this step, and ScenarioScheduler
    # retries scheduled scenarios every minute. The tenant sees the :error
    # step result below.
    Logger.warning("[ScenarioExecutor] Unknown step type: #{inspect(step)}")
    %{result: :error, details: %{}, error_message: "Unknown step type: #{step["step_type"]}"}
  end

  # Helper functions

  defp build_request_step_result(execution, test_info, tenant_id) do
    snapshot = execution.request_snapshot || %{}

    status_code =
      snapshot["status_code"] || extract_status_code_from_assertions(execution.assertion_results)

    {headers, query_params} = get_request_details_from_exchange(execution, test_info, tenant_id)

    details = %{
      execution_id: execution.id,
      response_time_us: execution.response_time_us,
      assertion_results: execution.assertion_results,
      test_name: test_info.name,
      target_url: test_info.target_url,
      request_method: test_info.request_method,
      request_headers: headers,
      query_params: query_params,
      request_body: test_info.request_body,
      status_code: status_code,
      response_headers: snapshot["headers"],
      response_body: snapshot["body_preview"],
      http_exchange_id: execution.http_exchange_id
    }

    result = if execution.execution_result == :success, do: :success, else: :failure
    %{result: result, details: details, error_message: execution.failure_reason}
  end

  defp get_request_details_from_exchange(execution, test_info, tenant_id) do
    case execution.http_exchange_id do
      nil ->
        {test_info.request_headers, test_info.query_params}

      exchange_id ->
        case Ash.get(AlterneraProxy.Proxy.HttpExchange, exchange_id,
               tenant: tenant_id,
               actor: AlterneraProxy.SystemActor.new()
             ) do
          {:ok, exchange} ->
            {exchange.request_headers || test_info.request_headers,
             exchange.query_params || test_info.query_params}

          _ ->
            {test_info.request_headers, test_info.query_params}
        end
    end
  end

  defp enable_mock(test_id, tenant_id, actor) do
    case Ash.get(Test, test_id, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, test} ->
        previous_state = test.enabled
        test_info = %{name: test.name}

        case Ash.update(test, %{enabled: true},
               actor: actor,
               tenant: tenant_id,
               actor: AlterneraProxy.SystemActor.new()
             ) do
          {:ok, _} -> {:ok, previous_state, test_info}
          {:error, e} -> {:error, "Failed to enable: #{inspect(e)}"}
        end

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, "Mock not found"}

      {:error, e} ->
        {:error, "Failed to load mock: #{inspect(e)}"}
    end
  end

  defp disable_mock(test_id, tenant_id, actor) do
    case Ash.get(Test, test_id, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, test} ->
        previous_state = test.enabled
        test_info = %{name: test.name}

        case Ash.update(test, %{enabled: false},
               actor: actor,
               tenant: tenant_id,
               actor: AlterneraProxy.SystemActor.new()
             ) do
          {:ok, _} -> {:ok, previous_state, test_info}
          {:error, e} -> {:error, "Failed to disable: #{inspect(e)}"}
        end

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, "Mock not found"}

      {:error, e} ->
        {:error, "Failed to load mock: #{inspect(e)}"}
    end
  end

  defp run_request_test(test_id, tenant_id, actor, scenario_execution_id, environment_id) do
    case Ash.get(Test, test_id, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, test} when test.type == :probe ->
        test_info = %{
          name: test.name,
          target_url: test.target_url,
          request_method: test.target_method,
          request_body: test.request_text_body,
          request_headers: test.request_headers,
          query_params: test.query_params
        }

        case ProbeExecutor.execute(test, tenant_id,
               triggered_by: :manual,
               actor: actor,
               scenario_execution_id: scenario_execution_id,
               environment_id: environment_id
             ) do
          {:ok, execution} -> {:ok, execution, test_info}
          {:error, reason} -> {:error, reason}
        end

      {:ok, test} ->
        {:error, "Test #{test_id} is not a request test (type: #{test.type})"}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, "Request test not found"}

      {:error, e} ->
        {:error, "Failed to load test: #{inspect(e)}"}
    end
  end

  defp verify_test_triggered(test_id, tenant_id, since, execution_type) do
    import Ash.Query

    # Count executions for this test since the scenario started
    query =
      TestExecution
      |> filter(test_id == ^test_id and id >= ^UUIDv7.from_datetime(since))
      |> filter(execution_type == ^execution_type)

    case Ash.count(query, tenant: tenant_id, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, count} -> {:ok, count}
      {:error, e} -> {:error, inspect(e)}
    end
  end

  defp cleanup_enabled_mocks(enabled_mocks, tenant_id, actor) do
    Enum.each(enabled_mocks, fn test_id ->
      Logger.debug("[ScenarioExecutor] Cleanup: disabling mock #{test_id}")

      case disable_mock(test_id, tenant_id, actor) do
        {:ok, _, _} ->
          :ok

        {:error, reason} ->
          Logger.warning("[ScenarioExecutor] Cleanup failed for mock #{test_id}: #{reason}")
      end
    end)
  end

  defp step_continue_on_failure?(step, scenario_failure_mode) do
    # Step-level override takes precedence
    case step["continue_on_failure"] do
      true -> true
      false -> false
      nil -> scenario_failure_mode == :continue_all_steps
    end
  end

  defp determine_execution_result(:stopped, _passed, _failed), do: :failure
  defp determine_execution_result(:partial_failure, _passed, _failed), do: :partial_success
  defp determine_execution_result(:success, _passed, 0), do: :success
  defp determine_execution_result(:success, _passed, _failed), do: :partial_success

  defp find_first_failure_reason(step_results) do
    case Enum.find(step_results, &(&1.result in [:failure, :error])) do
      nil -> nil
      step -> step.error_message || "Step #{step.step_order} (#{step.step_type}) failed"
    end
  end

  defp update_scenario_execution_status(scenario, execution_result, completed_at, actor) do
    case Ash.update(
           scenario,
           %{last_executed_at: completed_at, last_execution_status: execution_result},
           actor: actor,
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, _} ->
        :ok

      {:error, e} ->
        Logger.error("[ScenarioExecutor] Failed to update scenario status: #{inspect(e)}")
    end
  end

  # Extract status code from assertion results if there's a status_code assertion
  defp extract_status_code_from_assertions(nil), do: nil

  defp extract_status_code_from_assertions(%{"assertions" => assertions})
       when is_list(assertions) do
    case Enum.find(assertions, fn a -> a["assertion_type"] == "status_code" end) do
      %{"details" => %{"actual" => actual}} when is_integer(actual) -> actual
      _ -> nil
    end
  end

  defp extract_status_code_from_assertions(_), do: nil

  # The primary key is not writable, so a caller-supplied id is forced in.
  defp maybe_force_execution_id(changeset, nil), do: changeset

  defp maybe_force_execution_id(changeset, execution_id),
    do: Ash.Changeset.force_change_attribute(changeset, :id, execution_id)
end
