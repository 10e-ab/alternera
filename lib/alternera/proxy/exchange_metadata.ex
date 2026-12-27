defmodule Alternera.Proxy.ExchangeMetadata do
  @moduledoc """
  What is known about one HTTP exchange, from the moment its request head
  is read until its row is recorded: one struct both forward doors carry
  (`H1PoolForwarder` on `parsed.metadata`, `H2HolderCodec` on the pending
  and stream entries), the pipelines read and add to, and
  `Streaming.Recording` turns into the row.

  The code that makes a thing true states it; nothing downstream infers a
  fact by scanning text or probing for a blob. A fact that is not set is
  false, empty or nil, so a consumer that finds it unset can skip its work
  exactly: that is why every producer of a fact is named here.

  ## Facts

  Set-only, merged by the rule given (`Alternera.Metadata`). The
  **persisted** ones are what `facts/1` writes to `http_exchanges.metadata`
  when set; the others have a column of their own, or are never recorded.

  | Fact | Type | Merge | Persisted | Set by |
  |---|---|---|---|---|
  | `secrets` | set of `t:secret_part/0` | union | yes | `Pipelines.Runner` (`Pipelines.SecretParts`): each part a step that ran could write a tenant secret reference into, stamped with `secret_token`; a ForwardCall child starts with its call's |
  | `body` | set of `t:body_fact/0` | union | yes | `Streaming.BodyRewrite.record_on/3`, with each body phase's outcome; `:spooled` the door, when it records an exchange whose held body went to a file |
  | `test_kind` | `:mock` or `:spy` | last | yes | the door, when a mock answered or a spy was selected |
  | `auth_renewal` | `:renewed`, `:failed` or `:unrenewable` | last | yes | the door, when the upstream answered an Authorize step's token with a `401`: renewed it and sent the request again, could not renew it and passed the `401` on, or passed the `401` on without renewing because the request could not go again (`Proxy.AuthRenewal`) |
  | `draft` | `t:Proxy.DraftCall.recorded/0` | last | yes | `Streaming.Recording`, from the request's `auth_info`: the draft the call ran, or why its `Alternera-Draft` header was refused |
  | `simulation` | `%{row: id, sent: boolean, rule: id or nil}` | last | yes | `Streaming.Recording`, from the request's `auth_info` (`Proxy.Simulated`): the send row of the run it belongs to, whether it is the request that row sent or a call it led to, and the answer rule that decided it |
  | `pipeline_time` | `t:pipeline_time/0` | last | yes | `put_pipeline_time/1`, when the exchange is recorded and a pipeline applied |
  | `pipeline_phase_us` | `t:Pipelines.Runner.phase_us/0` | last | no (goes into `pipeline_time`) | `put_exchange/2`, from the runner's exchange; the H1 door from the bridge translator's summary |
  | `pipelines_applied` | boolean | last | its column | `from_engine/3` |
  | `compiled_pipelines_version`, `pipeline_evaluation_time_us`, `pipeline_evaluation_mode` | integer, integer, atom | last | their columns | `from_engine/3` |
  | `record_execution` | boolean | last | no (gates `pipeline_executions` rows) | `from_engine/3` |
  | `test_matching_time_us` | integer | sum | its column | the door, per test lookup |
  | `test_matching_mode` | atom | last | its column | the door, per test lookup |
  | `target_rewritten` | boolean | or | no (`forwarded_url` is set exactly then) | the door, from `Proxy.ForwardedTarget.moved?/2` |
  | `answered_by` | `"pipeline"`, `"cache"` (a response cache's hit) or `"mock"` (a mock in a pipeline's place) | once | its column | `Streaming.LocalAnswer.put_recording/2` |

  The engine's facts take the last value: the engine runs again on the
  body when a body condition decides (`Pipelines.BodyMatch`), and its
  second outcome replaces the first.

  What the door knows of the exchange's identity rather than of what
  happened to it stays the door's: the record id and the secret token it
  minted with the head, the arrival times, and the direction, site and
  parent it reads off its connection when it records.

  ## State

  What the doors and the runner need while the exchange is in flight,
  replaced phase by phase, never merged and never written to the
  `metadata` column: `pipelines` (the matched pipelines with their
  execution data, from which `applied_pipeline_ids` and the
  `pipeline_executions` rows are recorded), `directives` (the matched
  Configuration steps' settings), `exchange` (`Pipelines.Runner`'s
  exchange, while a pipeline applied), `result` (the request cascade's
  answer or failure), `original_request`, `original_response` and
  `rewritten_bodies` (recorded in columns of their own).
  """

  alias Alternera.Metadata
  alias Alternera.Proxy.Interceptors.PipelineHook

  @secret_parts [
    :url,
    :request_headers,
    :request_body,
    :response_headers,
    :response_body,
    :variables
  ]
  @body_facts [:request_held, :request_streamed, :response_held, :response_streamed, :spooled]

  @typedoc """
  Where a step can have written a tenant secret reference: the request's
  URL (path and query), its headers or body, the response's headers or
  body, or the exchange's variables, from which a later step may copy it
  anywhere.
  """
  @type secret_part ::
          :url
          | :request_headers
          | :request_body
          | :response_headers
          | :response_body
          | :variables

  @typedoc """
  Where the pipelines' time went, in µs: `match` is the engine's request
  window less the steps run in it (host check, lookup, matching and the
  cascade's bookkeeping), `request` the steps on the request head and the
  request body phase, `response` the response head phase and the response
  body phase. A phase the door ran around the steps counts whole
  (`pipeline_phase_us`): the response head phase with its header views,
  a held body's phase with decoding and encoding it. A streamed body, or
  a phase run without a span (On error), counts its steps' own time.
  Waiting for a held body is in none of them, nor is the execution's
  recording. `outbound` is the part of `request` and `response` the steps
  spent waiting on calls outside the proxy (a Request step's calls, a token
  fetch, `Pipelines.StepOutcomes.outbound_time/1`): the called services'
  time, not the proxy's. A row recorded before it existed reads it as nil.
  `reductions` is not a time: the reductions every applied pipeline's steps
  spent, every phase's (`Pipelines.StepOutcomes.total_reductions/1`), the
  work counter builds are compared on; nil on a row recorded before it.
  `outside_us` and `outside` are the work those steps ran outside the
  BEAM's schedulers, which `reductions` leaves out: its wall-clock µs and
  the names of what ran it (`Pipelines.StepOutcomes.costs/1`'s `outside`),
  both nil when no step ran any.
  """
  @type pipeline_time :: %{
          match: non_neg_integer(),
          request: non_neg_integer(),
          response: non_neg_integer(),
          outbound: non_neg_integer() | nil,
          reductions: non_neg_integer() | nil,
          outside_us: non_neg_integer() | nil,
          outside: [String.t()] | nil
        }

  @typedoc """
  How a body went through the pipelines: held whole for their steps, or
  streamed through them, per side; `:spooled` when a body held for them
  went to disk.
  """
  @type body_fact ::
          :request_held | :request_streamed | :response_held | :response_streamed | :spooled

  @facts %{
    secrets: %{type: {:set, @secret_parts}, merge: :union, persist: true},
    body: %{type: {:set, @body_facts}, merge: :union, persist: true},
    test_kind: %{type: {:enum, [:mock, :spy]}, merge: :last, persist: true},
    auth_renewal: %{type: {:enum, [:renewed, :failed, :unrenewable]}, merge: :last, persist: true},
    draft: %{
      type: {:map, [:ran, :request_id, :reference, :base, :token_id, :refused]},
      merge: :last,
      persist: true
    },
    simulation: %{type: {:map, [:row, :sent, :rule]}, merge: :last, persist: true},
    pipeline_time: %{
      type: {:map, [:match, :request, :response, :outbound, :reductions, :outside_us, :outside]},
      merge: :last,
      persist: true
    },
    pipeline_phase_us: %{
      type: {:map, [:request_body, :response, :response_body]},
      merge: :last,
      persist: false
    },
    pipelines_applied: %{type: :boolean, merge: :last, persist: false},
    compiled_pipelines_version: %{type: :integer, merge: :last, persist: false},
    pipeline_evaluation_time_us: %{type: :integer, merge: :last, persist: false},
    pipeline_evaluation_mode: %{type: :atom, merge: :last, persist: false},
    record_execution: %{type: :boolean, merge: :last, persist: false},
    test_matching_time_us: %{type: :integer, merge: :sum, persist: false},
    test_matching_mode: %{type: :atom, merge: :last, persist: false},
    target_rewritten: %{type: :boolean, merge: :or, persist: false},
    answered_by: %{type: {:enum, ["pipeline", "cache", "mock"]}, merge: :once, persist: false}
  }

  defstruct secrets: [],
            body: [],
            test_kind: nil,
            auth_renewal: nil,
            draft: nil,
            simulation: nil,
            pipeline_time: nil,
            pipeline_phase_us: nil,
            pipelines_applied: false,
            compiled_pipelines_version: nil,
            pipeline_evaluation_time_us: nil,
            pipeline_evaluation_mode: nil,
            record_execution: false,
            test_matching_time_us: nil,
            test_matching_mode: :skipped,
            target_rewritten: false,
            answered_by: nil,
            # state
            pipelines: [],
            directives: %{},
            exchange: nil,
            result: nil,
            original_request: nil,
            original_response: nil,
            rewritten_bodies: %{}

  @type t :: %__MODULE__{}

  @doc "The parts `secrets` names."
  @spec secret_parts() :: [secret_part()]
  def secret_parts, do: @secret_parts

  @doc "The members of `body`."
  @spec body_facts() :: [body_fact()]
  def body_facts, do: @body_facts

  @doc """
  The metadata of an exchange whose head was just read; `opts` sets facts
  it starts with (a Request step's call starts with its caller's
  `secrets`, `Proxy.ForwardCall`).
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    Enum.reduce(opts, %__MODULE__{}, fn {key, value}, meta -> put(meta, key, value) end)
  end

  @doc "Sets one fact by its merge rule; raises on a key or value outside the vocabulary."
  @spec put(t(), atom(), term()) :: t()
  def put(%__MODULE__{} = meta, key, value), do: Metadata.put(meta, @facts, key, value)

  @doc "Adds one member or a list of members to the set fact `key` (`secrets`, `body`)."
  @spec add(t(), :secrets | :body, atom() | [atom()]) :: t()
  def add(%__MODULE__{} = meta, key, members), do: Metadata.add(meta, @facts, key, members)

  @doc "The facts of `right` merged into `left`; the state is `right`'s."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = left, %__MODULE__{} = right) do
    left
    |> Metadata.merge(right, @facts)
    |> Map.merge(Map.take(right, state_keys()))
  end

  @doc "The persisted facts that are set, for `http_exchanges.metadata`: `%{}` when none is."
  @spec facts(t()) :: %{String.t() => term()}
  def facts(%__MODULE__{} = meta), do: Metadata.facts(meta, @facts)

  @doc """
  A fact of a struct, or of a recorded row's `metadata` map (string keys,
  as the database returns it); its default when not set.
  """
  @spec get(t() | map() | nil, atom()) :: term()
  def get(meta, key), do: Metadata.get(meta, __MODULE__, @facts, key)

  @doc """
  Fills in the outcome of the request phase's pipelines (`Pipelines.Engine`):
  `tracked` is the request the engine returned, `applied` the pipelines that
  applied. The runner's exchange is kept only when one did, and the parts
  its steps wrote secrets into are added to `secrets`.
  """
  @spec from_engine(t(), map() | nil, [map()]) :: t()
  def from_engine(%__MODULE__{} = meta, tracked, applied) do
    tracked = tracked || %{}
    exchange = if applied != [], do: PipelineHook.exchange(tracked)

    meta =
      meta
      |> put(:pipelines_applied, applied != [])
      |> put(:compiled_pipelines_version, Map.get(tracked, :compiled_pipelines_version))
      |> put(:pipeline_evaluation_time_us, Map.get(tracked, :pipeline_evaluation_time_us))
      |> put(:pipeline_evaluation_mode, Map.get(tracked, :pipeline_evaluation_mode))
      |> put(:record_execution, Map.get(tracked, :record_execution, false) == true)

    %{
      meta
      | pipelines: applied,
        directives: Map.get(tracked, :directives) || %{},
        result: Map.get(tracked, :pipeline_result)
    }
    |> put_exchange(exchange)
  end

  @doc """
  Replaces the runner's exchange (nil keeps none), and adds the parts its
  steps wrote secrets into to `secrets`.
  """
  @spec put_exchange(t(), PipelineHook.exchange() | nil) :: t()
  def put_exchange(%__MODULE__{} = meta, nil), do: %{meta | exchange: nil}

  def put_exchange(%__MODULE__{} = meta, exchange) when is_map(exchange) do
    %{meta | exchange: exchange}
    |> add(:secrets, Map.get(exchange, :secrets, []))
    |> put_phase_us(Map.get(exchange, :phase_us))
  end

  @doc """
  What the door spent on the phases it ran around the steps
  (`Pipelines.Runner.charge_phase/3`), as the runner's exchange carries
  it; nil leaves it as it was.
  """
  @spec put_phase_us(t(), PipelineHook.phase_us() | nil) :: t()
  def put_phase_us(%__MODULE__{} = meta, nil), do: meta
  def put_phase_us(%__MODULE__{} = meta, %{} = spent), do: put(meta, :pipeline_phase_us, spent)

  @doc """
  Replaces the runner's exchange only when one is held (a pipeline
  applied), adding the parts its steps wrote secrets into either way.
  """
  @spec update_exchange(t(), PipelineHook.exchange()) :: t()
  def update_exchange(%__MODULE__{exchange: %{}} = meta, exchange),
    do: put_exchange(meta, exchange)

  def update_exchange(%__MODULE__{} = meta, exchange) when is_map(exchange),
    do: add(meta, :secrets, Map.get(exchange, :secrets, []))

  def update_exchange(%__MODULE__{} = meta, _exchange), do: meta

  @doc "The runner's exchange, or an empty one when none is held."
  @spec exchange(t()) :: PipelineHook.exchange()
  def exchange(%__MODULE__{exchange: %{} = exchange}), do: exchange
  def exchange(%__MODULE__{}), do: PipelineHook.exchange(nil)

  @doc "Maps the matched pipelines (their execution data, outcomes and stops)."
  @spec update_pipelines(t(), ([map()] -> [map()])) :: t()
  def update_pipelines(%__MODULE__{} = meta, fun), do: %{meta | pipelines: fun.(meta.pipelines)}

  @doc """
  Sets `pipeline_time` from the engine's request window
  (`pipeline_evaluation_time_us`), what the door spent on the later phases
  (`pipeline_phase_us`) and, for a phase without a span, its steps' own
  time from the execution data, with the part of it spent waiting on
  outbound calls and the steps' reductions, all from one walk over the
  execution data (`Pipelines.StepOutcomes.costs/1`), once every phase has
  run. Nothing when no pipeline applied.
  """
  @spec put_pipeline_time(t()) :: t()
  def put_pipeline_time(%__MODULE__{pipelines_applied: true} = meta) do
    costs = PipelineHook.costs(meta.pipelines)
    steps = costs.time
    window = meta.pipeline_evaluation_time_us || 0

    spent = meta.pipeline_phase_us || %{}
    phase = fn name -> Map.get(spent, name) || Map.fetch!(steps, name) end

    put(meta, :pipeline_time, %{
      match: max(window - steps.request, 0),
      request: steps.request + phase.(:request_body),
      response: phase.(:response) + phase.(:response_body),
      outbound: costs.outbound,
      reductions: costs.reductions,
      outside_us: costs.outside && costs.outside.us,
      outside: costs.outside && costs.outside.kinds
    })
  end

  def put_pipeline_time(%__MODULE__{} = meta), do: meta

  @doc """
  Each applied pipeline's own share of the exchange, for the per-pipeline
  metrics: its steps' own time on the request side (head and body) and the
  response side, its steps' reductions (every phase's), whether they ran
  work outside the BEAM that the reductions leave out, whether its
  execution failed, and the steps its timeouts ended
  (`Pipelines.StepOutcomes.timeouts/1`). The phases' cost around
  the steps (`pipeline_phase_us`) is the exchange's, shared by every
  pipeline, so it is in `pipeline_time` and in none of these.
  """
  @spec pipeline_costs(t()) :: [
          %{
            id: String.t(),
            request_us: non_neg_integer(),
            response_us: non_neg_integer(),
            reductions: non_neg_integer(),
            outside?: boolean(),
            failed?: boolean(),
            timeouts: [map()]
          }
        ]
  def pipeline_costs(%__MODULE__{pipelines: pipelines}) do
    for %{id: id} = pipeline <- pipelines, is_binary(id) do
      costs = PipelineHook.costs([pipeline])
      steps = costs.time

      %{
        id: id,
        request_us: steps.request + steps.request_body,
        response_us: steps.response + steps.response_body,
        reductions: costs.reductions,
        # Whether its steps ran work outside the BEAM, which `reductions`
        # leaves out (`Pipelines.StepOutcomes.costs/1`).
        outside?: costs.outside != nil,
        failed?: match?(%{execution_data: %{success: false}}, pipeline),
        # An inline Async scope's run (`CallHarness.async_caller/3`),
        # which metrics count apart from the pipeline's matches.
        async?: match?(%{async_by: %{}}, pipeline),
        timeouts: PipelineHook.step_timeouts([pipeline])
      }
    end
  end

  @doc "A mock that answered the exchange (`:mock`) or a spy selected for it (`:spy`)."
  @spec put_test_kind(t(), :mock | :spy) :: t()
  def put_test_kind(%__MODULE__{} = meta, kind), do: put(meta, :test_kind, kind)

  defp state_keys,
    do: [
      :pipelines,
      :directives,
      :exchange,
      :result,
      :original_request,
      :original_response,
      :rewritten_bodies
    ]
end
