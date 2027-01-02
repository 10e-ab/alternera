defmodule Alternera.Pipelines.ProxyHook do
  @moduledoc """
  Pipelines as the proxy sees them (`Proxy.Interceptors.PipelineHook`).

  Hands each callback to the module that does the work.
  """

  @behaviour Alternera.Proxy.Interceptors.PipelineHook

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.BodyMatch
  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Pipelines.ExecutionBuffer
  alias Alternera.Pipelines.OverLimitNotices
  alias Alternera.Pipelines.PhasePlace
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Runtime
  alias Alternera.Pipelines.StepOutcomes
  alias Alternera.Pipelines.StepWatchdog
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Flight
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.ResponseFill
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.DraftCall
  alias Alternera.SystemActor

  require Ash.Query
  require Logger

  @impl true
  defdelegate decide(request, tenant_id, body?, opts), to: BodyMatch
  @impl true
  defdelegate decide_without_steps(request, tenant_id, body?, opts), to: BodyMatch
  @impl true
  defdelegate with_body(request, tenant_id, body, opts), to: BodyMatch

  @impl true
  defdelegate exchange(request), to: Runner
  @impl true
  defdelegate needs_phase?(pipelines, phase), to: Runner
  @impl true
  defdelegate uses_exchange?(pipelines), to: Runner
  @impl true
  defdelegate keep_request_body?(pipelines), to: Runner
  @impl true
  defdelegate charge_phase(exchange, phase, us), to: Runner
  @impl true
  defdelegate max_call_depth, to: Runner
  @impl true
  defdelegate max_step_timeout_ms, to: Runner, as: :max_timeout_ms
  @impl true
  def decision_pdict_entries,
    do: StepWatchdog.pdict_entries() ++ Engine.instance_pdict_entries()

  @impl true
  def inline_pdict_entries,
    do: PhasePlace.pdict_entries() ++ Engine.instance_pdict_entries()

  @impl true
  defdelegate decision_place(request, tenant_id, opts), to: PhasePlace, as: :decision
  @impl true
  defdelegate learn_decision_place(tenant_id), to: PhasePlace, as: :learn_later
  @impl true
  defdelegate phase_inline?(pipelines, phase, body, exchange), to: PhasePlace
  @impl true
  defdelegate small_body?(body), to: PhasePlace, as: :small?

  @impl true
  defdelegate kill_pending?, to: StepWatchdog

  @impl true
  def stopped_decision(pid, request) do
    case StepWatchdog.verdict(pid) do
      nil ->
        :none

      verdict ->
        emit_killed(verdict, request)
        {:ok, failed_request(request, Runner.killed_step_stop(verdict, request))}
    end
  end

  @impl true
  def decision_failed(request, type, message) do
    failed_request(request, Runner.fail_closed_stop(Error.new(type, message), request))
  end

  # A send of a draft, with a token or from the app, is refused instead: going
  # on, it would reach the upstream with nothing of the draft run.
  @impl true
  def decision_errored(request) do
    if DraftCall.runs_draft?(Map.get(request, :auth_info)),
      do: decision_failed(request, "crashed", "the draft's pipelines could not be decided"),
      else: Map.put(request, :directives, EnvironmentSettings.for_request(request))
  end

  @impl true
  def stopped_phase(pid, exchange) do
    case StepWatchdog.verdict(pid) do
      nil ->
        :none

      verdict ->
        emit_killed(verdict, exchange && Map.get(exchange, :request))
        {:ok, failed_exchange(exchange, &Runner.killed_step_stop(verdict, &1))}
    end
  end

  # `[:alternera, :pipelines, :step, :killed]`: a step of a served
  # exchange the watchdog killed, for the Metrics tab's step timeouts
  # (`Telemetry.PerformanceMetrics`). Its outcome went with the killed
  # process, so the exchange's own event (`Streaming.Recording`) cannot
  # count it the way it counts a step that stopped itself.
  defp emit_killed(verdict, request) do
    :telemetry.execute(
      [:alternera, :pipelines, :step, :killed],
      %{count: 1},
      %{
        tenant_id: request && Map.get(request, :tenant_id),
        pipeline_id: verdict.pipeline_id,
        step_id: verdict.step_id,
        plugin: verdict.plugin,
        phase: verdict.phase
      }
    )
  end

  @impl true
  def phase_failed(exchange, type, message) do
    failed_exchange(exchange, &Runner.fail_closed_stop(Error.new(type, message), &1))
  end

  @impl true
  def refused_phase(exchange, type, message, status, opts) do
    error = Error.new(type, message, status: status, retry_after_ms: opts[:retry_after_ms])
    failed_exchange(exchange, &Runner.fail_closed_stop(error, &1))
  end

  # The exchange with the stop a phase that could not run leaves, built
  # from the exchange's request (the answer's content type and id).
  defp failed_exchange(exchange, stop) do
    exchange = exchange || Runner.exchange(nil)
    Map.put(exchange, :stop, stop.(Map.get(exchange, :request)))
  end

  # The request as the engine hands one back whose cascade could not run
  # (`Evaluator`'s compiled failure): the stop in `:pipeline_result`, and
  # the fields the exchange's metadata reads (`ExchangeMetadata.from_engine/3`),
  # the directives those of the environment the request runs in.
  defp failed_request(request, stop) do
    Map.merge(request, %{
      pipeline_result: stop,
      record_execution: true,
      directives: EnvironmentSettings.for_request(request)
    })
  end

  @impl true
  defdelegate run_response(pipelines, response, exchange), to: Runner
  @impl true
  defdelegate upstream_failure(pipelines, type, message, status, exchange), to: Runner

  @impl true
  defdelegate plan_body(pipelines, phase, exchange, content_type), to: Runner
  @impl true
  defdelegate run_body(pipelines, phase, body, content_type, exchange, opts), to: Runner
  @impl true
  defdelegate refuses_unheld?(pipeline), to: Runner
  @impl true
  defdelegate warns_over_limit?(pipeline), to: Runner
  @impl true
  defdelegate holding_body_steps?(pipelines, phase), to: Runner
  @impl true
  defdelegate handles_only?(pipeline, phase), to: Runner
  @impl true
  defdelegate runs_unheld?(pipelines, phase, opts), to: Runner
  @impl true
  defdelegate stream_start(filters), to: Runner
  @impl true
  defdelegate stream_chunk(filters, chunk), to: Runner
  @impl true
  defdelegate stream_finish(filters), to: Runner
  @impl true
  defdelegate stream_abort(filters, reason), to: Runner
  @impl true
  defdelegate stream_outcomes(outcomes, summaries), to: Runner
  @impl true
  defdelegate stream_failed(outcomes, failure), to: Runner
  @impl true
  defdelegate stream_body_failure?(failure), to: Runner

  @impl true
  defdelegate new_error(type, message, opts), to: Error, as: :new
  @impl true
  defdelegate fail_closed_type(request, failing, content_type), to: Runner
  @impl true
  defdelegate fail_closed_answer(error, request, type), to: Runner

  @impl true
  defdelegate record_outcomes(pipelines, phase, outcomes), to: StepOutcomes, as: :record
  @impl true
  defdelegate record_stop(pipelines, stop), to: StepOutcomes
  @impl true
  defdelegate record_body_index(pipelines, exchange), to: StepOutcomes
  @impl true
  defdelegate by_handler(applied, handled), to: StepOutcomes
  @impl true
  defdelegate costs(pipelines), to: StepOutcomes
  @impl true
  defdelegate step_timeouts(pipelines), to: StepOutcomes, as: :timeouts

  @impl true
  defdelegate response_fills(exchange), to: Runner
  @impl true
  defdelegate abandon_response_fills(exchange), to: Runner
  @impl true
  defdelegate store_local_fills(exchange, body), to: Runner
  @impl true
  defdelegate open_fill(fills, head), to: ResponseFill, as: :open
  @impl true
  defdelegate feed_fill(fill, bytes), to: ResponseFill, as: :feed
  @impl true
  defdelegate fill_trailers(fill, trailers), to: ResponseFill, as: :trailers
  @impl true
  defdelegate fill_keeping?(fill), to: ResponseFill, as: :keeping?
  @impl true
  defdelegate finalize_fill(fill), to: ResponseFill, as: :finalize
  @impl true
  defdelegate discard_fill(fill, reason), to: ResponseFill, as: :discard
  @impl true
  defdelegate release_flights(owner), to: Flight, as: :release

  @impl true
  defdelegate new_token, to: WireSecrets
  @impl true
  defdelegate references?(text), to: WireSecrets
  @impl true
  defdelegate resolve_head(request_line, headers_block, tenant_id, token), to: WireSecrets
  @impl true
  defdelegate resolve_headers(headers, tenant_id, token), to: WireSecrets
  @impl true
  defdelegate resolve_url(url, tenant_id, token), to: WireSecrets
  @impl true
  defdelegate resolve_body(body, tenant_id, token), to: WireSecrets
  @impl true
  defdelegate unstamp(text), to: WireSecrets
  @impl true
  defdelegate unstamp_term(term), to: WireSecrets
  @impl true
  defdelegate unstamp_exchange(prepared_request, response), to: WireSecrets

  @impl true
  defdelegate execution_rows(applied_pipelines, opts), to: Engine
  @impl true
  defdelegate save_pipeline_executions(pipelines, exchange_id, tenant_id, opts), to: Engine
  @impl true
  defdelegate build_execution_records(rows, exchange_id, tenant_id, redaction), to: Engine
  @impl true
  defdelegate save_execution_records(records, exchange_id), to: Engine

  @impl true
  def execution_records_written(records, show?) do
    Enum.each(records, fn record ->
      Engine.execution_written(record)
      if show?, do: Engine.broadcast_execution(record)
    end)
  end

  @impl true
  defdelegate applied_revisions(pipelines), to: Revisions, as: :applied
  @impl true
  defdelegate record_exchanges?(tenant_id), to: Evaluator

  # id => name of the tenant's pipelines among `ids`; a pipeline deleted
  # meanwhile has none. A failed read is logged and names nothing.
  @impl true
  def pipeline_names(tenant_id, ids) do
    Pipeline
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, found} ->
        Map.new(found, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "Failed to read pipeline names for tenant #{tenant_id}'s snapshots: #{inspect(error)}"
        )

        %{}
    end
  end

  @impl true
  def forget(tenant_id) do
    Cache.clear(tenant_id)
    Evaluator.invalidate_eval_mode_cache(tenant_id)
    Limits.invalidate(tenant_id)
    :ok
  end

  @impl true
  def warm(tenant_id, environments) do
    Evaluator.warm(tenant_id, Engine.warm(tenant_id, environments))
    AccessTable.entries(tenant_id, :live)
    # Reads all of the tenant's stores' settings, whichever is asked for.
    Limits.mode(tenant_id, {:named, ""})

    for {id, source} <- environments do
      AccessTable.entries(tenant_id, if(source == "saves", do: :saved, else: {:environment, id}))
    end

    :ok
  end

  @impl true
  def runtime_children do
    [
      # Pipeline engine for processing request transformations
      Engine,
      # Compiled pipelines runtime manager for hot-code reloading
      Runtime,
      # Compilation supervisor for managing rule compilation
      CompilationSupervisor
    ] ++
      if(OverLimitNotices.enabled?(),
        # The tenant notification of a pipeline that warns on a body
        # over its limit, written once a minute from in-memory counts.
        do: [OverLimitNotices],
        else: []
      )
  end

  @impl true
  def ring_owner(key), do: Store.Ring.owner(key)

  @impl true
  def service_children do
    [
      # The pipeline store's writers (one partition owns a tenant's
      # writes) and its sweeper (expired rows; at start, the cached
      # bodies an earlier run spilled). Spec 062; the tables are the
      # application's.
      Store.writers_child_spec(),
      # Which node owns a synchronized store's key: its `:pg` scope, then
      # the ring, which joins once the writers above can answer.
      Store.Ring.pg_child_spec(),
      Store.Ring,
      # This node's copy of persistent stores' recent reads and counts.
      Store.ReadCache,
      # Its copies of whole persistent stores, for reads from memory and
      # for an outage of the database.
      Store.Copies,
      # The cache containers' single flights (a partition per key).
      Flight.child_spec_partitioned(),
      Store.Sweeper,
      # The Async steps' runs in flight and their slots.
      Alternera.Pipelines.AsyncRuns,
      # The trigger engine, after the ring whose owners it reads. It stops
      # first, so its runners' runs end while the rest is still up.
      Alternera.Pipelines.Triggers.Supervisor
    ]
  end

  # Before ExchangeBuffer on purpose: children stop in reverse order, so this
  # stops after it, and the executions ExchangeBuffer queues while it drains
  # at shutdown are still written. Off (the test suite) leaves
  # `Pipelines.Engine` writing each exchange's executions from a task.
  @impl true
  def recording_children do
    if Application.get_env(:alternera, :pipeline_execution_buffer_enabled, true) do
      buffer_config = Application.get_env(:alternera, :pipeline_execution_buffer, [])
      [{ExecutionBuffer, buffer_config}]
    else
      []
    end
  end

  @impl true
  def recording_buffer,
    do: {:pipeline_execution_buffer, ExecutionBuffer, :pipeline_execution_buffer}
end
