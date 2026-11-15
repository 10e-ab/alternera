defmodule AlterneraProxy.Mcp.ScheduleTools do
  @moduledoc """
  MCP tools for pipeline schedules (`Pipelines.Schedule`): list them, read
  one with its last runs, save (create or change, switching it on or off
  among the rest), delete, and start one run now.

  The tools run with `authorize?: false`, as the other admin tools do: the
  role is checked by this resource's policies (`tenant_admin` to write), and
  `Schedules.Validate` refuses what a save in the UI would. Saving a schedule is free; it runs only where `pipeline_schedules`
  is licensed, which the answers say.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.Schedule
  alias AlterneraProxy.Pipelines.Schedules
  alias AlterneraProxy.Pipelines.Schedules.Lease

  @fields Schedule.writable_fields()

  actions do
    action :list_pipeline_schedules, :map do
      description """
      List the tenant's pipeline schedules: each one's pipeline, mode and
      timing, whether it is on, its counts of runs done, empty, failed and
      skipped, and its last run. `running` says whether schedules run on
      this installation (the pipeline_schedules licence).
      """

      run fn _input, context ->
        with_context(context, "list_pipeline_schedules", fn tenant_id, opts ->
          with {:ok, schedules} <- Schedule.list_for_tenant(tenant_id, opts),
               {:ok, states} <- states(tenant_id) do
            {:ok,
             %{
               schedules: Enum.map(schedules, &format(&1, Map.get(states, &1.id), last_runs: 1)),
               count: length(schedules),
               running: Schedules.running?()
             }}
          else
            {:error, error} -> failed("list pipeline schedules", error)
          end
        end)
      end
    end

    action :get_pipeline_schedule, :map do
      description """
      One pipeline schedule with its settings, its counters and its last 50
      runs (time, outcome done/empty/failed, duration, the error of a failed
      one, the exchange id of a recorded one), newest first.
      """

      argument :schedule_id, :uuid, allow_nil?: false, description: "UUID of the schedule"

      run fn input, context ->
        with_context(context, "get_pipeline_schedule", fn tenant_id, opts ->
          with {:ok, schedule} <- Ash.get(Schedule, input.arguments.schedule_id, opts),
               {:ok, states} <- states(tenant_id) do
            {:ok, format(schedule, Map.get(states, schedule.id), last_runs: :all)}
          else
            {:error, error} -> failed("get pipeline schedule", error)
          end
        end)
      end
    end

    action :save_pipeline_schedule, :map do
      description """
      Create a pipeline schedule, or change one (schedule_id). A run calls
      the pipeline (private or not) the way a Call step does, with `inputs`
      as its call inputs, inside an exchange made as proxy_user_id and
      recorded under http://schedules.alternera/<name>; its upstream is
      never dialed. A run is empty when the pipeline returns nothing (a
      queue poll that brought no message), failed on a status of 400 or
      more or no answer. A new schedule is off unless enabled is true.
      Only the arguments passed change. The tenant's max_scheduled_runs
      bounds the sum of max_parallel over its enabled schedules.
      """

      argument :schedule_id, :uuid, description: "The schedule to change; omitted creates one"

      argument :name, :string,
        description: "Unique in the tenant: letters, digits, _ . -, 1-64 (required to create)"

      argument :description, :string, description: "What it is for"

      argument :pipeline_id, :uuid,
        description: "The pipeline each run calls (required to create)"

      argument :proxy_user_id, :uuid,
        description:
          "The proxy user a run is made as, active and granted to pipelines (required to create)"

      argument :enabled, :boolean, description: "Whether it runs"

      argument :mode, :atom do
        description "cron, interval (default), continuous (the next run starts as the last ends) or consume (one run per message of source, settled by the run's status)"
        constraints one_of: [:cron, :interval, :continuous, :consume]
      end

      argument :cron, :string,
        description: "cron mode: 5 fields (minute hour day month weekday) or 6 with seconds first"

      argument :timezone, :string, description: "cron mode: IANA zone, default Etc/UTC"

      argument :interval_ms, :integer,
        description: "interval mode: ms from one run's start to the next, 1000-86400000"

      argument :max_parallel, :integer,
        description:
          "Runs in flight at once, 1-100; in continuous mode the number of loops; in consume mode the messages in flight"

      argument :overlap, :atom do
        description "cron/interval, a run due while one runs: skip (default), coalesce (once after) or allow (up to max_parallel)"
        constraints one_of: [:skip, :coalesce, :allow]
      end

      argument :placement, :atom do
        description "continuous and consume: one_node (default, never two nodes at once) or spread (loops over the nodes)"
        constraints one_of: [:one_node, :spread]
      end

      argument :timeout_ms, :integer,
        description: "A run's limit in ms, covering a long poll and the work, 1000-900000"

      argument :inputs, :map,
        description: "Input name => value; a value may hold {{VAR}} and {{secret.NAME}}"

      argument :record_runs, :boolean,
        description: "Record each run and the calls it makes (default true)"

      argument :idle_delay_ms, :integer, description: "continuous: ms to wait after an empty run"

      argument :backoff_base_ms, :integer,
        description: "After a failure the next waits this times 2^(failures-1), in ms"

      argument :backoff_max_ms, :integer, description: "The longest backoff wait, in ms"

      argument :notify_after_failures, :integer,
        description: "Failures in a row before the tenant is notified"

      argument :source, :string,
        description:
          "consume: the plugin id of the message source (sqs); each message's body reaches the pipeline as the run's request body, the rest as the json input message"

      argument :source_settings, :map,
        description:
          "consume: the source's settings by its plugin's names; {{VAR}} allowed, {{secret.NAME}} only in a field the source reveals"

      argument :retry_base_ms, :integer,
        description:
          "consume: a retried message comes back after this times 2^(deliveries-1), in ms, unless Retry-After says"

      argument :retry_max_ms, :integer,
        description: "consume: the longest wait before a retried message comes back, in ms"

      argument :batch_size, :integer,
        description:
          "consume: messages one poll receives, 1 to the source's batch (10 for SQS), run max_parallel at once, the rest waiting on the node; unset (null) receives as many as are free. Each message is held timeout_ms x ceil(batch_size / max_parallel) + 30000 ms, which must fit the source's longest hold"

      argument :record_source_calls, :atom do
        description "consume: which of the source's own broker calls are recorded as exchanges, in a trace whose id is the schedule's id: off (default), messages (receives that brought messages and every settle call; nothing while idle) or all (empty polls too: one row per long poll while idle, about 4,320 a day for a source that waits 20 s, as Amazon SQS and Anypoint MQ do). Any other mode takes only off"
        constraints one_of: [:off, :messages, :all]
      end

      run fn input, context ->
        with_context(context, "save_pipeline_schedule", fn tenant_id, opts ->
          attrs = Map.take(input.arguments, @fields)

          case Map.get(input.arguments, :schedule_id) do
            nil -> create(attrs, tenant_id, opts)
            id -> update(id, attrs, opts)
          end
        end)
      end
    end

    action :delete_pipeline_schedule, :map do
      description "Delete a pipeline schedule and its state. A run in flight finishes."
      argument :schedule_id, :uuid, allow_nil?: false, description: "UUID of the schedule"

      run fn input, context ->
        with_context(context, "delete_pipeline_schedule", fn _tenant_id, opts ->
          with {:ok, schedule} <- Ash.get(Schedule, input.arguments.schedule_id, opts),
               :ok <- Ash.destroy(schedule, opts) do
            {:ok, %{deleted: true, id: schedule.id, name: schedule.name}}
          else
            {:error, error} -> failed("delete pipeline schedule", error)
          end
        end)
      end
    end

    action :run_pipeline_schedule_now, :map do
      description """
      Start one run of an enabled schedule now, on the node that runs it,
      besides its own timing. Read its outcome with get_pipeline_schedule
      a moment later.
      """

      argument :schedule_id, :uuid, allow_nil?: false, description: "UUID of the schedule"

      run fn input, context ->
        with_context(context, "run_pipeline_schedule_now", fn _tenant_id, opts ->
          with {:ok, schedule} <- Ash.get(Schedule, input.arguments.schedule_id, opts),
               :ok <- enabled(schedule),
               :ok <- Schedules.run_now(schedule) do
            {:ok, %{started: true, id: schedule.id, name: schedule.name}}
          else
            {:error, message} when is_binary(message) ->
              Logger.warning("MCP run_pipeline_schedule_now refused: #{message}")
              {:error, message}

            {:error, error} ->
              failed("run pipeline schedule", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_pipeline_schedules, :get_pipeline_schedule]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([
             :save_pipeline_schedule,
             :delete_pipeline_schedule,
             :run_pipeline_schedule_now
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  defp create(attrs, tenant_id, opts) do
    Schedule
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, tenant_id), opts)
    |> Ash.create()
    |> saved("create pipeline schedule")
  end

  defp update(id, attrs, opts) do
    with {:ok, schedule} <- Ash.get(Schedule, id, opts) do
      schedule
      |> Ash.Changeset.for_update(:update, attrs, opts)
      |> Ash.update()
    end
    |> saved("update pipeline schedule")
  end

  defp saved({:ok, schedule}, _operation),
    do: {:ok, schedule |> format(nil, last_runs: 0) |> Map.put(:running, Schedules.running?())}

  defp saved({:error, error}, operation), do: failed(operation, error)

  defp enabled(%Schedule{enabled: true}), do: :ok
  defp enabled(_off), do: {:error, "the schedule is off: save it with enabled true to run it"}

  defp failed(operation, error) do
    ErrorLog.log(operation, error)
    {:error, "Failed to #{operation}: #{ErrorMessage.detailed(error)}"}
  end

  defp states(tenant_id), do: Schedules.states(tenant_id, authorize?: false)

  defp format(schedule, state, last_runs: shown) do
    schedule
    |> Map.take([:id, :inserted_at, :updated_at | @fields])
    |> Map.merge(counters(state))
    |> Map.put(:last_runs, runs(state, shown))
  end

  defp counters(nil),
    do: %{started: 0, done: 0, empty: 0, failed: 0, skipped: 0, failures_in_row: 0, node: nil}

  defp counters(state) do
    state
    |> Map.take([:started, :done, :empty, :failed, :skipped, :failures_in_row])
    |> Map.put(:node, Lease.node_name(state.lease_node))
  end

  defp runs(nil, _shown), do: []
  defp runs(_state, 0), do: []
  defp runs(state, :all), do: state.last_runs || []
  defp runs(state, count), do: Enum.take(state.last_runs || [], count)

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, actor: Map.get(context, :actor), tenant: tenant_id, authorize?: false)
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      {:error, "Error processing request: #{Exception.message(error)}"}
  end
end
