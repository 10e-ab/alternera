defmodule Alternera.Proxy.Interceptors.PipelineHook do
  @moduledoc """
  What the proxy asks of pipelines (`Proxy.Interceptors`).

  A behaviour, and the module the proxy calls: each function hands on to the
  registered implementation. An exchange (`exchange/1`) and a response fill
  (`open_fill/2`) are the implementation's, carried by the proxy and never
  taken apart, but for the two things the proxy reads itself so a request with
  no pipelines reaches no implementation: `stop/1`, a field, and a `nil` fill,
  which the fill functions answer here. `key/1` is plain data as well.
  """

  @type exchange :: map()
  @type phase :: atom()
  @type phase_us :: map()
  @type outcome :: map()
  @type stream_failure :: map()
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.RequestEnvironment

  @type token :: String.t() | nil

  @typedoc "Whose secrets a write resolves (`secret_owner/2`)."
  @type secret_owner :: String.t() | {String.t(), String.t()} | nil
  @type fill :: struct() | nil

  # Matching and the request's steps.
  @callback decide(map(), binary() | nil, boolean(), keyword()) :: term()
  @callback decide_without_steps(map(), binary() | nil, boolean(), keyword()) ::
              {:ok, term()} | :steps
  @callback with_body(map(), binary() | nil, term(), keyword()) :: term()

  # The exchange.
  @callback exchange(map() | nil) :: exchange()
  @callback needs_phase?([map()], phase()) :: boolean()
  @callback uses_exchange?([map()]) :: boolean()
  @callback keep_request_body?([map()]) :: boolean()
  @callback charge_phase(exchange(), phase(), integer()) :: exchange()
  @callback max_call_depth() :: pos_integer()
  @callback max_step_timeout_ms() :: pos_integer()
  @callback decision_pdict_entries() :: [{term(), term()}]
  @callback inline_pdict_entries() :: [{term(), term()}]
  @callback decision_place(map(), String.t() | nil, keyword()) :: :inline | :process | :unknown
  @callback learn_decision_place(String.t()) :: :ok
  @callback phase_inline?([map()], phase(), term(), exchange() | nil) :: boolean()
  @callback small_body?(term()) :: boolean()
  @callback kill_pending?() :: boolean()
  @callback stopped_decision(pid(), map()) :: {:ok, map()} | :none
  @callback decision_failed(map(), String.t(), String.t()) :: map()
  @callback decision_errored(map()) :: map()
  @callback stopped_phase(pid(), exchange() | nil) :: {:ok, exchange()} | :none
  @callback phase_failed(exchange() | nil, String.t(), String.t()) :: exchange()
  @callback refused_phase(exchange() | nil, String.t(), String.t(), 100..599, keyword()) ::
              exchange()

  # The response.
  @callback run_response([map()], map(), exchange() | nil) :: map()
  @callback upstream_failure([map()], String.t(), String.t(), integer() | nil, exchange()) ::
              term()

  # Bodies, held and streamed.
  @callback plan_body([map()], phase(), exchange() | nil, String.t() | nil) :: term()
  @callback run_body([map()], phase(), term(), String.t() | nil, exchange() | nil, keyword()) ::
              term()
  @callback refuses_unheld?(map()) :: boolean()
  @callback warns_over_limit?(map()) :: boolean()
  @callback holding_body_steps?([map()], phase()) :: boolean()
  @callback handles_only?(map(), phase()) :: boolean()
  @callback runs_unheld?([map()], phase(), keyword()) :: boolean()
  @callback stream_start(term()) :: term()
  @callback stream_chunk(term(), iodata()) :: term()
  @callback stream_finish(term()) :: term()
  @callback stream_abort(term(), String.t()) :: :ok
  @callback stream_outcomes(term(), term()) :: term()
  @callback stream_failed(term(), stream_failure()) :: term()
  @callback stream_body_failure?(stream_failure()) :: boolean()

  # What a failure answers.
  @callback new_error(String.t(), String.t(), keyword()) :: struct()
  @callback fail_closed_type(map() | nil, map() | nil, String.t() | nil) :: term()
  @callback fail_closed_answer(struct(), map() | nil, term()) :: map()

  # What the steps did, for the recording.
  @callback record_outcomes([map()], phase(), map()) :: [map()]
  @callback record_stop([map()], map() | nil) :: [map()]
  @callback record_body_index([map()], map()) :: [map()]
  @callback by_handler([map()], map()) :: map()
  @callback costs([map()]) :: map()
  @callback step_timeouts([map()]) :: [map()]

  # The response cache's copy of the bytes passing through.
  @callback response_fills(exchange() | nil) :: [term()]
  # Not called for an exchange whose `decisions` are empty: the fills, body
  # observers and holds it gives up are all kept there.
  @callback abandon_response_fills(exchange() | nil) :: term()
  @callback store_local_fills(exchange() | nil, term()) :: exchange() | nil
  @callback open_fill(nonempty_list(), map()) :: fill()
  @callback feed_fill(struct(), iodata()) :: struct()
  @callback fill_trailers(struct(), list()) :: struct()
  @callback fill_keeping?(struct()) :: boolean()
  @callback finalize_fill(struct()) :: term()
  @callback discard_fill(struct(), String.t()) :: term()
  @callback release_flights(term()) :: term()

  # Secrets, resolved where bytes leave the proxy, and unstamped where
  # anything is kept.
  @callback new_token() :: String.t()
  @callback references?(term()) :: boolean()
  @callback resolve_head(iodata(), iodata(), secret_owner(), token()) :: term()
  @callback resolve_headers(list(), secret_owner(), token()) :: term()
  @callback resolve_url(binary(), secret_owner(), token()) :: term()
  @callback resolve_body(binary(), secret_owner(), token()) :: term()
  @callback unstamp(binary()) :: binary()
  @callback unstamp_term(term()) :: term()
  @callback unstamp_exchange(map(), term()) :: {map(), term()}

  # The recording.
  @callback execution_rows(term(), keyword()) :: list()
  @callback save_pipeline_executions(term(), term(), binary() | nil, keyword()) :: term()
  @callback build_execution_records(list(), term(), binary() | nil, term()) :: list()
  @callback save_execution_records(list(), term()) :: term()
  @callback execution_records_written(list(), boolean()) :: :ok
  @callback applied_revisions(list()) :: term()
  @callback record_exchanges?(binary()) :: boolean()
  @callback pipeline_names(binary(), [term()]) :: map()

  # Which cluster member owns a key: the pipeline store's ring, which the
  # client limits' rate shares (`ClientLimits.Rate`).
  @callback ring_owner({String.t(), String.t(), String.t()}) :: node()

  # Reads what a tenant's requests look up first into this node's caches, for
  # it and each of its environments (`{id, source}`): `SignInCopy.Loader`.
  @callback warm(binary(), [{String.t(), String.t()}]) :: :ok

  # Drops what those caches hold of a tenant, to be read again.
  @callback forget(binary()) :: :ok

  # What runs under the proxy's supervisors, at the place each list is asked for.
  @callback runtime_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback service_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback recording_children() :: [Supervisor.child_spec() | module() | {module(), term()}]
  @callback recording_buffer() :: {atom(), module(), atom()}

  @compile {:inline, impl: 0}
  defp impl, do: :persistent_term.get(__MODULE__)

  @doc "Registers the implementation (`Proxy.Interceptors.load!/0`)."
  @spec register(module()) :: :ok
  def register(module), do: :persistent_term.put(__MODULE__, module)

  @doc "Reads the pipelines of a tenant and its environments into this node's caches."
  @spec warm(binary(), [{String.t(), String.t()}]) :: :ok
  def warm(tenant_id, environments), do: impl().warm(tenant_id, environments)

  @doc "Drops the pipelines of a tenant from this node's caches."
  @spec forget(binary()) :: :ok
  def forget(tenant_id), do: impl().forget(tenant_id)

  @doc "What ended the exchange's steps, if anything did."
  @spec stop(term()) :: map() | nil
  def stop(%{stop: stop}), do: stop
  def stop(_exchange), do: nil

  @doc """
  The exchange without its stop, for a phase that runs after the codec
  acted on the last one's (the response steps on a pipeline's answer).
  """
  @spec clear_stop(term()) :: term()
  def clear_stop(%{stop: _} = exchange), do: %{exchange | stop: nil}
  def clear_stop(exchange), do: exchange

  @doc "The id a pipeline's outcomes go by: a resource's `id`, a compiled payload's `pipeline_id`."
  @spec key(map()) :: term()
  def key(pipeline), do: Map.get(pipeline, :id) || Map.get(pipeline, :pipeline_id)

  @doc """
  The member node that owns `key` (`{tenant, name, key}`, all text). This
  node when no implementation is registered (a node that runs only part of
  the application).
  """
  @spec ring_owner({String.t(), String.t(), String.t()}) :: node()
  def ring_owner(key) do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> node()
      module -> module.ring_owner(key)
    end
  end

  def decide(request, tenant_id, body?, opts), do: impl().decide(request, tenant_id, body?, opts)

  @doc """
  `decide/4` when it needs no step run, made in the calling process:
  `{:ok, decision}` for a request to a host no pipeline names, `:steps`
  when a pipeline may match, with nothing matched or run. A codec asks
  this before it starts a task for `decide/4`.
  """
  def decide_without_steps(request, tenant_id, body?, opts),
    do: impl().decide_without_steps(request, tenant_id, body?, opts)

  def with_body(request, tenant_id, body, opts),
    do: impl().with_body(request, tenant_id, body, opts)

  def exchange(request), do: impl().exchange(request)
  def needs_phase?(pipelines, phase), do: impl().needs_phase?(pipelines, phase)
  def uses_exchange?(pipelines), do: impl().uses_exchange?(pipelines)
  def keep_request_body?(pipelines), do: impl().keep_request_body?(pipelines)
  def charge_phase(exchange, phase, us), do: impl().charge_phase(exchange, phase, us)
  def max_call_depth, do: impl().max_call_depth()

  @doc "The longest timeout a step may set: the HTTP/2 codec's decision bound starts from it."
  def max_step_timeout_ms, do: impl().max_step_timeout_ms()

  @doc """
  The process-dictionary entries a process that runs a decision or a
  response phase on a codec's behalf (the codecs' decision tasks) copies
  first: the mark that lets a step's timeout stop the process
  (`Pipelines.StepWatchdog`), and a test's own engine instance.
  """
  def decision_pdict_entries, do: impl().decision_pdict_entries()

  @doc """
  `decision_pdict_entries/0` for a phase that runs in the connection's own
  process (`Proxy.Streaming.PhaseTask.inline/1`): in place of the mark that
  lets a timeout stop the process, the one that says nothing may.
  """
  def inline_pdict_entries, do: impl().inline_pdict_entries()

  @doc """
  Whether the decision for `request` may be made in the connection's own
  process (`Pipelines.PhasePlace.decision/3`): `:inline`, `:process`, or
  `:unknown`, which is `:process` with `learn_decision_place/1` after it.
  """
  def decision_place(request, tenant_id, opts),
    do: impl().decision_place(request, tenant_id, opts)

  @doc "Works out what `decision_place/3` answers for the tenant's next requests."
  def learn_decision_place(tenant_id), do: impl().learn_decision_place(tenant_id)

  @doc """
  Whether `phase` of the applied pipelines may run in the connection's own
  process, on `body` (`{body, content_encoding}`, nil for a head phase)
  within `exchange` (`Pipelines.PhasePlace.phase_inline?/4`).
  """
  def phase_inline?(pipelines, phase, body, exchange),
    do: impl().phase_inline?(pipelines, phase, body, exchange)

  @doc "Whether a body is small enough to work on in the connection's own process."
  def small_body?(body), do: impl().small_body?(body)

  @doc """
  Whether a step's timeout is about to kill the calling process for a
  step that has finished (`Pipelines.StepWatchdog.kill_pending?/0`): a
  process that runs more than one phase asks after each, and is not used
  again.
  """
  def kill_pending?, do: impl().kill_pending?()

  @doc """
  The request a decision task that died answers with, when a step's
  timeout stopped it (`Pipelines.StepWatchdog.verdict/1`): `{:ok,
  request}` with the stop that fails the exchange closed naming the step,
  as the engine hands a request back; `:none` when the process died for
  another reason.
  """
  def stopped_decision(pid, request), do: impl().stopped_decision(pid, request)

  @doc """
  The request a decision that could not be made answers with: the stop
  that fails the exchange closed with an error of `type` and `message`
  (a decision task that crashed, or ran past the codec's bound).
  """
  def decision_failed(request, type, message),
    do: impl().decision_failed(request, type, message)

  @doc """
  The request a decision that raised goes on with, as if no pipeline
  matched: what the engine hands back for such a request, with the
  settings of the environment it runs in as its directives. A draft call
  (`Proxy.DraftCall`) does not go on: it gets the stop of `decision_failed/3`.
  """
  def decision_errored(request), do: impl().decision_errored(request)

  @doc """
  The exchange a response-side phase that died answers with, when a
  step's timeout stopped the task running it: `{:ok, exchange}` with the
  stop that fails the exchange closed naming the step (`stop/1` reads
  it); `:none` when the process died for another reason.
  """
  def stopped_phase(pid, exchange), do: impl().stopped_phase(pid, exchange)

  @doc """
  The exchange a phase that could not run answers with: the stop that
  fails it closed with an error of `type` and `message`.
  """
  def phase_failed(exchange, type, message), do: impl().phase_failed(exchange, type, message)

  @doc """
  The exchange a body the codec refuses itself answers with (one over the
  instance's ceiling, one whose spool lost bytes to a full disk budget):
  the stop that fails it closed with an error of `type`, `message` and
  `status`, and `retry_after_ms:` for its `Retry-After`.
  """
  def refused_phase(exchange, type, message, status, opts),
    do: impl().refused_phase(exchange, type, message, status, opts)

  def run_response(pipelines, response, exchange),
    do: impl().run_response(pipelines, response, exchange)

  def upstream_failure(pipelines, type, message, status, exchange),
    do: impl().upstream_failure(pipelines, type, message, status, exchange)

  def plan_body(pipelines, phase, exchange, content_type),
    do: impl().plan_body(pipelines, phase, exchange, content_type)

  def run_body(pipelines, phase, body, content_type, exchange, opts),
    do: impl().run_body(pipelines, phase, body, content_type, exchange, opts)

  def refuses_unheld?(pipeline), do: impl().refuses_unheld?(pipeline)
  def warns_over_limit?(pipeline), do: impl().warns_over_limit?(pipeline)
  def holding_body_steps?(pipelines, phase), do: impl().holding_body_steps?(pipelines, phase)
  def handles_only?(pipeline, phase), do: impl().handles_only?(pipeline, phase)
  def runs_unheld?(pipelines, phase, opts), do: impl().runs_unheld?(pipelines, phase, opts)
  def stream_start(filters), do: impl().stream_start(filters)
  def stream_chunk(filters, chunk), do: impl().stream_chunk(filters, chunk)
  def stream_finish(filters), do: impl().stream_finish(filters)
  def stream_abort(filters, reason), do: impl().stream_abort(filters, reason)
  def stream_outcomes(outcomes, summaries), do: impl().stream_outcomes(outcomes, summaries)
  def stream_failed(outcomes, failure), do: impl().stream_failed(outcomes, failure)
  def stream_body_failure?(failure), do: impl().stream_body_failure?(failure)

  def new_error(type, message, opts), do: impl().new_error(type, message, opts)

  def fail_closed_type(request, failing, content_type),
    do: impl().fail_closed_type(request, failing, content_type)

  def fail_closed_answer(error, request, type),
    do: impl().fail_closed_answer(error, request, type)

  def record_outcomes(pipelines, phase, outcomes),
    do: impl().record_outcomes(pipelines, phase, outcomes)

  def record_stop(pipelines, stop), do: impl().record_stop(pipelines, stop)
  def record_body_index(pipelines, exchange), do: impl().record_body_index(pipelines, exchange)
  def by_handler(applied, handled), do: impl().by_handler(applied, handled)
  def costs(pipelines), do: impl().costs(pipelines)
  def step_timeouts(pipelines), do: impl().step_timeouts(pipelines)

  def response_fills(exchange), do: impl().response_fills(exchange)

  # Asked three times for every exchange, most of which decided nothing.
  def abandon_response_fills(%{decisions: decisions}) when decisions == %{}, do: :ok
  def abandon_response_fills(exchange), do: impl().abandon_response_fills(exchange)
  def store_local_fills(exchange, body), do: impl().store_local_fills(exchange, body)

  def open_fill([], _head), do: nil
  def open_fill(fills, head), do: impl().open_fill(fills, head)

  def feed_fill(nil, _bytes), do: nil
  def feed_fill(fill, bytes), do: impl().feed_fill(fill, bytes)

  def fill_trailers(nil, _trailers), do: nil
  def fill_trailers(fill, nil), do: fill
  def fill_trailers(fill, trailers), do: impl().fill_trailers(fill, trailers)

  def fill_keeping?(nil), do: false
  def fill_keeping?(fill), do: impl().fill_keeping?(fill)

  def finalize_fill(nil), do: :ok
  def finalize_fill(fill), do: impl().finalize_fill(fill)

  def discard_fill(nil, _reason), do: :ok
  def discard_fill(fill, reason), do: impl().discard_fill(fill, reason)

  def release_flights(owner), do: impl().release_flights(owner)

  def new_token, do: impl().new_token()
  def references?(text), do: impl().references?(text)

  @doc """
  Whose secrets a request's writes resolve: the tenant's, in the
  environment the door put on its `auth_info`
  (`Proxy.RequestEnvironment`), so the upstream gets the value the steps
  resolved in. Pass it as the tenant of `resolve_head/4` and the other
  `resolve_*` functions.
  """
  @spec secret_owner(String.t() | nil, map() | nil) :: secret_owner()
  def secret_owner(tenant_id, auth_info) do
    case RequestEnvironment.of(auth_info) do
      environment_id when is_binary(tenant_id) and is_binary(environment_id) ->
        {tenant_id, environment_id}

      _none ->
        tenant_id
    end
  end

  def resolve_head(request_line, headers_block, tenant_id, token),
    do: impl().resolve_head(request_line, headers_block, tenant_id, token)

  def resolve_headers(headers, tenant_id, token),
    do: impl().resolve_headers(headers, tenant_id, token)

  def resolve_url(url, tenant_id, token), do: impl().resolve_url(url, tenant_id, token)
  def resolve_body(body, tenant_id, token), do: impl().resolve_body(body, tenant_id, token)
  def unstamp(text), do: impl().unstamp(text)
  def unstamp_term(term), do: impl().unstamp_term(term)

  def unstamp_exchange(prepared_request, response),
    do: impl().unstamp_exchange(prepared_request, response)

  def execution_rows(applied_pipelines, opts), do: impl().execution_rows(applied_pipelines, opts)

  def save_pipeline_executions(pipelines, exchange_id, tenant_id, opts),
    do: impl().save_pipeline_executions(pipelines, exchange_id, tenant_id, opts)

  def build_execution_records(rows, exchange_id, tenant_id, redaction),
    do: impl().build_execution_records(rows, exchange_id, tenant_id, redaction)

  @doc """
  Execution records that were written without `save_execution_records/2`: they
  are counted, and shown live when `show?`.
  """
  @spec execution_records_written([map()], boolean()) :: :ok
  def execution_records_written([], _show?), do: :ok

  def execution_records_written(records, show?),
    do: impl().execution_records_written(records, show?)

  @doc """
  Gives an exchange's execution records ids that follow from the exchange, the
  record's place among them and `at_ms`, when the exchange was recorded.
  The records may be built twice, for the disk and for the database, and are
  then still stored once.
  """
  @spec put_ids([map()], String.t(), integer()) :: [map()]
  def put_ids(records, exchange_id, at_ms) do
    for {record, n} <- Enum.with_index(records),
        do: %{record | id: UUIDv7.derived(at_ms, [exchange_id, ":", Integer.to_string(n)])}
  end

  def save_execution_records(records, exchange_id),
    do: impl().save_execution_records(records, exchange_id)

  @doc """
  The exchange's own outcome that its execution rows carry
  (`pipeline_executions.response_time_us` and `status_code`), so Search can
  chart them per pipeline without a join. A terminated exchange's response
  time is time nobody waited for, as `Search.TimelineResponseTime` counts it,
  so it is left out. The rows carry the exchange's client too
  (`client_ref`, `client_name`, `usage_plan_id`, `Proxy.RecordedClient`)
  and the environment it ran in (`environment_id`,
  `Proxy.RequestEnvironment`), the ids dumped for the raw insert. Plain data, read by the proxy: no
  implementation needed.
  """
  @spec exchange_outcome(map()) :: %{
          response_time_us: integer() | nil,
          status_code: integer() | nil,
          client_ref: String.t() | nil,
          client_name: String.t() | nil,
          usage_plan_id: binary() | nil,
          environment_id: binary() | nil
        }
  def exchange_outcome(exchange) do
    %{
      response_time_us:
        if(Map.get(exchange, :termination), do: nil, else: Map.get(exchange, :response_time_us)),
      status_code: Map.get(exchange, :status_code),
      client_ref: Map.get(exchange, :client_ref),
      client_name: Map.get(exchange, :client_name),
      usage_plan_id: dump_id(Map.get(exchange, :usage_plan_id)),
      environment_id: dump_id(Map.get(exchange, :environment_id))
    }
  end

  # The exchange map carries the plan and environment ids as strings; a
  # raw-binary id is already in the insert's form.
  defp dump_id(nil), do: nil
  defp dump_id(<<_::128>> = raw), do: raw
  defp dump_id(id) when is_binary(id), do: Ecto.UUID.dump!(id)

  @doc "Puts `exchange_outcome/1` on each of an exchange's execution records."
  @spec put_exchange_outcome([map()], map()) :: [map()]
  def put_exchange_outcome(records, exchange) do
    outcome = exchange_outcome(exchange)
    Enum.map(records, &Map.merge(&1, outcome))
  end

  def applied_revisions(pipelines), do: impl().applied_revisions(pipelines)
  def record_exchanges?(tenant_id), do: impl().record_exchanges?(tenant_id)
  def pipeline_names(tenant_id, ids), do: impl().pipeline_names(tenant_id, ids)

  def runtime_children, do: impl().runtime_children()
  def service_children, do: impl().service_children()
  def recording_children, do: impl().recording_children()
  def recording_buffer, do: impl().recording_buffer()
end
