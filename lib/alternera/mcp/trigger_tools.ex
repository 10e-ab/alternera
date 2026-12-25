defmodule Alternera.Mcp.TriggerTools do
  @moduledoc """
  MCP tools for pipeline triggers (`Pipelines.Trigger`): list them, read
  one with its last runs, save (create or change, switching it on or off
  among the rest), delete, and start one run now.

  The tools run with `authorize?: false`, as the other admin tools do: the
  role is checked by this resource's policies (`tenant_admin` or `developer` to write), and
  `Triggers.Validate` refuses what a save in the UI would. The answers say
  whether triggers run on this installation.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Lease

  @fields Trigger.writable_fields()

  json_api do
    type "pipeline-trigger"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/pipeline-triggers", :list_pipeline_triggers
      route :post, "/pipeline-triggers", :save_pipeline_trigger
      route :get, "/pipeline-triggers/:trigger_id", :get_pipeline_trigger
      route :delete, "/pipeline-triggers/:trigger_id", :delete_pipeline_trigger
      route :post, "/pipeline-triggers/:trigger_id/run", :run_pipeline_trigger_now
    end
  end

  actions do
    action :list_pipeline_triggers, :map do
      description """
      List the tenant's pipeline triggers: each one's pipeline, mode and
      timing, whether it is on, its counts of runs done, empty, failed and
      skipped, and its last run. `running` says whether triggers run on
      this installation.
      """

      argument :environment_id, :uuid, description: "Whose state; Live if omitted"

      run fn input, context ->
        with_context(context, "list_pipeline_triggers", fn tenant_id, opts ->
          with {:ok, triggers} <- Trigger.list_for_tenant(tenant_id, opts),
               {:ok, states} <- states(tenant_id, input.arguments) do
            {:ok,
             %{
               triggers: Enum.map(triggers, &format(&1, Map.get(states, &1.id), last_runs: 1)),
               count: length(triggers),
               running: Triggers.running?()
             }}
          else
            {:error, error} -> failed("list pipeline triggers", error)
          end
        end)
      end
    end

    action :get_pipeline_trigger, :map do
      description """
      One pipeline trigger with its settings, its counters and its last 50
      runs (time, outcome done/empty/failed, duration, the error of a failed
      one, the exchange id of a recorded one), newest first.
      """

      argument :trigger_id, :uuid, allow_nil?: false, description: "UUID of the trigger"
      argument :environment_id, :uuid, description: "Whose state; Live if omitted"

      run fn input, context ->
        with_context(context, "get_pipeline_trigger", fn tenant_id, opts ->
          with {:ok, trigger} <- Ash.get(Trigger, input.arguments.trigger_id, opts),
               {:ok, states} <- states(tenant_id, input.arguments) do
            {:ok, format(trigger, Map.get(states, trigger.id), last_runs: :all)}
          else
            {:error, error} -> failed("get pipeline trigger", error)
          end
        end)
      end
    end

    action :save_pipeline_trigger, :map do
      description """
      Create a pipeline trigger, or change one (trigger_id). A run calls
      the pipeline (private or not) the way a Call step does, with `inputs`
      as its call inputs, inside an exchange made as as_client_id and
      recorded under http://triggers.alternera/<name>; its upstream is
      never dialed. A run is empty when the pipeline returns nothing (a
      queue poll that brought no message), failed on a status of 400 or
      more or no answer. A new trigger is off unless enabled is true.
      Only the arguments passed change. The tenant's max_trigger_runs
      bounds the sum of max_parallel over its enabled triggers.
      """

      argument :trigger_id, :uuid, description: "The trigger to change; omitted creates one"

      argument :name, :string,
        description: "Unique in the tenant: letters, digits, _ . -, 1-64 (required to create)"

      argument :description, :string, description: "What it is for"

      argument :pipeline_id, :uuid,
        description: "The pipeline each run calls (required to create)"

      argument :as_client_id, :uuid,
        description:
          "The client a run is made as, active and granted to pipelines (required to create)"

      argument :enabled, :boolean, description: "Whether it runs"

      argument :mode, :atom do
        description "cron, interval (default), continuous (the next run starts as the last ends): the schedule modes; or source (one run per message its source delivers, settled by the run's status). An update keeps a schedule a schedule and a source trigger a source trigger"
        constraints one_of: [:cron, :interval, :continuous, :source]
      end

      argument :cron, :string,
        description: "cron mode: 5 fields (minute hour day month weekday) or 6 with seconds first"

      argument :timezone, :string, description: "cron mode: IANA zone, default Etc/UTC"

      argument :interval_ms, :integer,
        description: "interval mode: ms from one run's start to the next, 1000-86400000"

      argument :max_parallel, :integer,
        description:
          "Runs in flight at once, 1-100; in continuous mode the number of loops; in source mode the messages in flight"

      argument :overlap, :atom do
        description "cron/interval, a run due while one runs: skip (default), coalesce (once after) or allow (up to max_parallel)"
        constraints one_of: [:skip, :coalesce, :allow]
      end

      argument :placement, :atom do
        description "continuous and source: one_node (default, never two nodes at once) or spread (loops over the nodes)"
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
          "source: the plugin id of the message source (sqs); each message's body reaches the pipeline as the run's request body, the rest as the json input message"

      argument :source_settings, :map,
        description:
          "source: the source's settings by its plugin's names; {{VAR}} allowed, {{secret.NAME}} only in a field the source reveals"

      argument :retry_base_ms, :integer,
        description:
          "source: a retried message comes back after this times 2^(deliveries-1), in ms, unless Retry-After says"

      argument :retry_max_ms, :integer,
        description: "source: the longest wait before a retried message comes back, in ms"

      argument :batch_size, :integer,
        description:
          "source: messages one poll receives, 1 to the source's batch (10 for SQS), run max_parallel at once, the rest waiting on the node; unset (null) receives as many as are free. Each message is held timeout_ms x ceil(batch_size / max_parallel) + 30000 ms, which must fit the source's longest hold"

      argument :poll_wait_ms, :integer,
        description:
          "source: how long one poll waits for a first message, 1000-60000 ms, at most the source's own longest (20000 for SQS, Anypoint MQ and Camel; a longer one is refused); unset (null) waits that longest. Shorter answers an empty poll sooner, so an idle trigger polls more often"

      argument :runs_in_live, :boolean, description: "Runs in Live (default true)"

      argument :environment_ids, {:array, :uuid},
        description: "Named environments it also runs in, each apart"

      argument :record_source_calls, :atom do
        description "source: which of the source's own broker calls are recorded as exchanges, in a trace whose id is the trigger's id: off (default), messages (receives that brought messages and every settle call; nothing while idle) or all (empty polls too: one row per long poll while idle, about 4,320 a day for a source that waits 20 s, as Amazon SQS and Anypoint MQ do). Any other mode takes only off"
        constraints one_of: [:off, :messages, :all]
      end

      run fn input, context ->
        with_context(context, "save_pipeline_trigger", fn tenant_id, opts ->
          attrs = Map.take(input.arguments, @fields)

          case Map.get(input.arguments, :trigger_id) do
            nil -> create(attrs, tenant_id, opts)
            id -> update(id, attrs, opts)
          end
        end)
      end
    end

    action :delete_pipeline_trigger, :map do
      description "Delete a pipeline trigger and its state. A run in flight finishes."
      argument :trigger_id, :uuid, allow_nil?: false, description: "UUID of the trigger"

      run fn input, context ->
        with_context(context, "delete_pipeline_trigger", fn _tenant_id, opts ->
          with {:ok, trigger} <- Ash.get(Trigger, input.arguments.trigger_id, opts),
               :ok <- Ash.destroy(trigger, opts) do
            {:ok, %{deleted: true, id: trigger.id, name: trigger.name}}
          else
            {:error, error} -> failed("delete pipeline trigger", error)
          end
        end)
      end
    end

    action :run_pipeline_trigger_now, :map do
      description """
      Start one run of a trigger now, besides its own timing: an enabled
      one's on the node that runs it, one that is off on this node, to try
      it before it is switched on. Read its outcome with
      get_pipeline_trigger a moment later.
      """

      argument :trigger_id, :uuid, allow_nil?: false, description: "UUID of the trigger"
      argument :environment_id, :uuid, description: "Where it runs; Live if omitted"

      run fn input, context ->
        with_context(context, "run_pipeline_trigger_now", fn _tenant_id, opts ->
          with {:ok, trigger} <- Ash.get(Trigger, input.arguments.trigger_id, opts),
               :ok <- Triggers.run_now(trigger, Map.get(input.arguments, :environment_id)) do
            {:ok, %{started: true, id: trigger.id, name: trigger.name}}
          else
            {:error, message} when is_binary(message) ->
              Logger.warning("MCP run_pipeline_trigger_now refused: #{message}")
              {:error, message}

            {:error, error} ->
              failed("run pipeline trigger", error)
          end
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_pipeline_triggers, :get_pipeline_trigger]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :save_pipeline_trigger,
             :delete_pipeline_trigger,
             :run_pipeline_trigger_now
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  defp create(attrs, tenant_id, opts) do
    Trigger
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, tenant_id), opts)
    |> Ash.create()
    |> saved("create pipeline trigger")
  end

  defp update(id, attrs, opts) do
    with {:ok, trigger} <- Ash.get(Trigger, id, opts) do
      trigger
      |> Ash.Changeset.for_update(:update, attrs, opts)
      |> Ash.update()
    end
    |> saved("update pipeline trigger")
  end

  defp saved({:ok, trigger}, _operation),
    do: {:ok, trigger |> format(nil, last_runs: 0) |> Map.put(:running, Triggers.running?())}

  defp saved({:error, error}, operation), do: failed(operation, error)

  defp failed(operation, error) do
    ErrorLog.log(operation, error)
    {:error, "Failed to #{operation}: #{ErrorMessage.detailed(error)}"}
  end

  defp states(tenant_id, arguments) do
    Triggers.states(tenant_id,
      authorize?: false,
      environment_id: Map.get(arguments, :environment_id)
    )
  end

  defp format(trigger, state, last_runs: shown) do
    trigger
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
      ToolFailure.rescued(error)
  end
end
