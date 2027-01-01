defmodule Alternera.Pipelines.Runner do
  @moduledoc """
  Runs a matched pipeline's steps. The only caller of plugin phases.

  ## The sections and the tree

  A pipeline has three sections, Before, Implementation and After, and On
  error (`Pipelines.Flow`), each a tree of nodes (`Pipelines.Node`):
  plugin steps and the containers `choice` and `try`. Before runs in the
  request phases (the request head, then the request body); the
  Implementation is a pivot step (Continue or Upstream) or the pipeline's
  own steps, which run in the request phases after Before and make the
  response (`building`); After runs in the response phases, on whatever
  made the response; On error when an error no `try` caught reaches the
  pipeline. A step's side is its section: its settings carry no
  `direction`, and `prepare/2` injects it for the plugins that take one
  (`directional: true` in `use Alternera.Plugin`): `request` in
  Before, `answer` among the Implementation's own steps (they may write
  the response they make), `response` in After.

  Matched pipelines nest. The request sides run outer to inner
  (`cascade_step/2`): a pipeline whose Implementation is a Continue lets
  the next one run, one with Upstream or its own steps ends the matched
  set. The response sides unwind inner to outer (`run_response/3`,
  `run_body/6`): a failure surfaces at the next outer pivot, where a Try
  around it may catch it, and an answer becomes the message the outer
  After sections run on. An Implementation of own steps answers with the
  response its steps made, or fails `no_response` (`finish_cascade/2`),
  and its own After runs on that answer.

  `prepare/2` turns the stored lists into prepared ones once — the
  interpreted cache and the compiler both use it — and every later call
  works on the prepared form. Preparing lives in `Runner.Prepare`, whose
  moduledoc describes a prepared step and container; the runner keeps
  `prepare/2` and the other names its callers use as delegates, and reads
  the prepared form from here on (`steps/1`, `prepared_flow/1`).

  ## The walk

  In each phase the runner walks the side's tree depth first. A step
  runs in a phase when its plugin asks for it (`needs`); in a head phase
  every step of the side gets an outcome (`:skipped` when it runs in
  another phase), in a body phase only the steps that run there. For each
  step the runner checks, in order: disabled, unavailable, licensed, the
  pipeline's budget, then calls the phase, catching everything.

  A step's result is one of the contract's (`Alternera.Plugin`): the
  message changed (`:applied`), `{:skip, reason}`, `{:respond, answer,
  extras}` (the step answers the exchange: the walk ends with `:respond`)
  or `{:error, type, message}` (a failure of that type). A raise, a throw
  or an exit is a failure of type `crashed`; a result outside the contract
  (the reserved `{:halt, …}` included) is `invalid_result`; a write the
  phase may not make is `write_refused`. Every failure is logged with the
  pipeline, the step and the exchange and emitted as `[:alternera,
  :pipelines, :step, :error]`.

  A failure under the step's error policy `continue` is recorded and the
  walk goes on with the message as it was before the step (the behaviour
  every step had before error policies; stored steps were migrated to
  it). Under `fail`, the default, it ends the walk with `:error`, unless
  an enclosing `try` catches it.

  `choice` runs the first branch whose conditions hold
  (`Matcher.node_matches?/2`), or `otherwise`. The branch is decided the
  first time the choice is reached and recorded in the exchange
  (`decisions`), so the body phase follows the branch the head phase
  took. A choice after a body step waits for the body (`waits?`): the
  head phase passes it and the body phase decides it, as a Respond or
  Fail after a body step runs there. `try` runs its steps; a failure in
  them runs the first catch whose error types and conditions match, in
  the phase the failure happened in.
  A catch that does not answer ends in `continue` (the steps after the try
  run) or `propagate` (the error goes on to the enclosing try, or out). A
  catch's own failure goes to the enclosing try, never to a sibling catch.

  ## Errors and On error

  An error no try caught goes to On error, the failing pipeline's first,
  then outward (`handle_error/5`): one that does not answer passes the
  error on, one that fails passes its own with the original as `cause`.
  On the response side a failure first surfaces at the next outer pivot,
  whose Try may catch it; an upstream failure has no failing pipeline and
  surfaces at the innermost pivot (`upstream_failure/5`). On error
  runs in the phase the error happened in, with the error readable
  (`error.*`: its type, message and status, the failed step as `step`, a
  Request step's call and response as `request` and `response`); a
  Respond, a Fail and a phase-neutral step (`Plugin.Signature.neutral?/1`: it reads
  no body and writes only variables) run in that phase whichever it is,
  and any other step that cannot run in it is `:skipped`
  (`not_in_phase`). An answer from it answers the exchange, and only the
  response sides of the pipelines outside its own run on it; when none
  answers, the codec fails closed.

  ## Time

  Every step has a timeout (`timeout_ms`, default 10 s) and a pipeline has
  a deadline (`deadline_ms`, default 10 s) that is a budget of step time:
  each step's duration is subtracted from it, the wait for the upstream
  between the phases is not. A step that starts with no budget left fails
  with `deadline`. A step gets `time_left_ms` (`min(timeout, budget)`) in
  its context; Script uses it as its sandbox limit. An exchange that is a
  Request step's call (`Proxy.ForwardCall`) also has the wall-clock time
  that call has left (`call_deadline`): it bounds `time_left_ms` too, and
  a step that starts past it fails with `deadline`, so a slow step of the
  called side fails there, recorded, before the calling step gives up. A
  step that runs in the codec process (every plugin but Script) is not
  interrupted: when it took longer than its time it fails with `timeout`
  (or `deadline`) and its result is discarded.

  ## Pipeline calls

  A `call` step runs another pipeline of the tenant on the current
  exchange: the callee's Before, own Implementation steps and After, in
  that order (a Continue or Upstream in its Implementation is skipped:
  a called pipeline is a function, not a layer), prepared in the
  direction of the caller's side, on the
  caller's budget, one level deeper (`call_depth`, capped at
  #{8}: `depth_exceeded`). A phase-neutral callee step runs in the first
  phase the Call step runs in on its side of the exchange, once
  (`call_entry/3`, kept in `decisions`), so a Call reached first in the
  body phase runs it there. A callee that returned has ended on its side:
  a later phase of the same call does not walk it again
  (`call_returned/2`). The callee's own match, On error and deadline
  do not apply; its failures are the calling step's, and the error keeps
  the callee's failed step as `step`. Its outcomes are
  nested under the calling step's (`calls`).

  ## Results

  `run_request/2`, `run_response/3` and `run_body/5` return a
  `Runner.Result`. Outcomes carry the step's `id`, its `path` and its
  `section`. A pipeline's directives merge in step order, and
  `merge_directives/1` merges pipelines the same way, outer to inner, so
  the last step to set a key wins: the innermost pipeline's, or the later
  step's in one pipeline. The redaction lists are the exception, the union
  of every step's, so an inner pipeline adds a redaction and never drops
  one an outer pipeline asked for. `authorization_renewal` wins last like
  every key: it describes the `Authorization` value on the wire, which
  the last Authorize step wrote (`Proxy.AuthRenewal`).
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Pipelines.Access
  alias Alternera.Pipelines.AsyncRun
  alias Alternera.Pipelines.AsyncRuns
  alias Alternera.Pipelines.BodyClaim
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Constructs
  alias Alternera.Pipelines.Constructs.Pivot
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Matcher
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.OutsideWork
  alias Alternera.Pipelines.OverLimitNotices
  alias Alternera.Pipelines.PathParams
  alias Alternera.Pipelines.PhasePlace
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Runner.Fill
  alias Alternera.Pipelines.Runner.Prepare
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.StepParcel
  alias Alternera.Pipelines.StepWatchdog
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.Delta
  alias Alternera.Pipelines.Store.Flight
  alias Alternera.Pipelines.Store.ResponseFill
  alias Alternera.Pipelines.Store.ResponseLookup
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugin.Provisional.Hold
  alias Alternera.Plugin.Provisional.Reductions
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugin.StepOutputs
  alias Alternera.Plugin.Targets
  alias Alternera.Plugin.Template
  alias Alternera.Plugin.UnresolvedVariableError
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.LocalAnswer
  alias Alternera.Proxy.TraceContext
  alias Alternera.Settings
  alias Alternera.SettingsCache
  alias Alternera.StepWait
  alias Alternera.UpstreamUrl

  require Body

  # A frame of an iteration: a For each's, or an Async step's run in place
  # (`for_each_item/5`, `async_in_place/3`), which walks its callee in one
  # phase only.
  defguardp iteration?(frame)
            when is_map_key(frame, :iteration?) and :erlang.map_get(:iteration?, frame) == true

  @default_timeout_ms 10_000
  @default_deadline_ms 10_000
  @max_timeout_ms 600_000
  @max_call_depth 8
  # The iterations of a For each step its record keeps, beside the failed ones.
  @for_each_recorded_items 20

  # The `call_seq` of an Async step's callee run in place in a dry run.
  @async_seq "#async"
  # How much of a spooled body a preview's step trace keeps (`traced/1`).
  @trace_body_bytes 262_144

  # The files made in the body phase running in this process: the ones the
  # runner wrote a body a step left out to (`settle_body/4`) and the ones
  # steps wrote a body of their own to (`Plugin.Host.open_body_spool/2`,
  # `note_made/3`), each as `{file, disk budget, scope}`, released when
  # `run_body/6` ends unless its result carries one.
  @made_key {__MODULE__, :made_files}

  # The prepared form, and the phases, are `Runner.Prepare`'s; the runner's
  # specs name them.
  @type phase :: Prepare.phase()
  @type prepared_step :: Prepare.prepared_step()
  @type prepared_node :: Prepare.prepared_node()
  @type prepared_pivot :: Prepare.prepared_pivot()
  @type prepared_flow :: Prepare.prepared_flow()
  @type prepared_sections :: Prepare.prepared_sections()

  @type outcome :: %{
          required(:plugin) => String.t() | nil,
          required(:outcome) =>
            :applied
            | :unavailable
            | :failed
            | :skipped
            | :disabled
            | :responded
            | :branched
            | :caught
            | :called
            | :started,
          required(:summary) => map(),
          required(:error) => String.t() | nil,
          optional(:id) => String.t(),
          optional(:path) => String.t(),
          optional(:section) => atom(),
          optional(:phase) => phase(),
          optional(:error_type) => String.t(),
          optional(:skipped_entries) => [String.t()],
          optional(:vars) => map(),
          optional(:branch) => non_neg_integer() | String.t() | nil,
          optional(:branch_name) => String.t() | nil,
          optional(:caught) => map(),
          optional(:calls) => [map()]
        }

  @type pipeline :: %{
          optional(:flow) => prepared_flow(),
          optional(:on_error) => %{request: [prepared_node()], response: [prepared_node()]},
          optional(:deadline_ms) => pos_integer(),
          optional(:body_max_bytes) => pos_integer() | nil,
          optional(:over_limit) => String.t(),
          optional(:id) => String.t(),
          optional(:name) => String.t(),
          optional(:tenant_id) => String.t()
        }

  @typedoc """
  What the later phases of one exchange share (`exchange/1`): its
  variables, the request as forwarded, the request body when a step keeps
  it for the response (`keep_request_body?/1`), the response head once the
  response phase has run, the branches `choice` nodes took
  (`decisions`), each pipeline's budget left in microseconds (`budgets`),
  the call depth and, for a Request step's call, when it must answer
  (`call_deadline`), the error a catch or On error handles, and `stop`, the
  outcome of a phase that ended the exchange's steps (an answer or an
  uncaught error, `Result.summary/2`), for the codec to act on.
  `path_params` holds the values each applied pipeline's path template
  matched, by pipeline id (`Pipelines.PathParams`).

  `answered_at` is the pipeline whose answer the exchange gives when a
  step, an Implementation of own steps or an On error answered on the
  request side: only the response sides of the pipelines outside it run
  on the answer, and its own After too when its Implementation made the
  answer (`answered_own`); a Respond in Before skips it. A Throttle or
  Circuit breaker step that refused with `on_refusal: skip_to_after` makes
  an own answer too, and its After runs from below its Close
  (`answered_below`, the Close's path); a Response cache step's hit lands
  below its Close the same way, and `answered_by` is `"cache"` then.
  `building` is the response an Implementation of own steps is making
  (`t:building/0`), carried from the request head to the request body
  phase. `steps` holds what each step left (`Plugin.StepOutputs`), by
  scope (`{pipeline_id, call_scope}`) and step id, for the later steps of
  the same pipeline.
  """
  @type exchange :: %{
          required(:vars) => map(),
          required(:request) => map() | nil,
          required(:request_body) => binary() | Body.t() | nil,
          required(:response) => map() | nil,
          optional(:json_docs) => %{optional(atom()) => JsonDoc.verdict()},
          optional(:decisions) => map(),
          optional(:budgets) => map(),
          optional(:call_depth) => non_neg_integer(),
          optional(:call_deadline) => integer() | nil,
          optional(:error) => Error.t() | nil,
          optional(:stop) => map() | nil,
          optional(:secrets) => [ExchangeMetadata.secret_part()],
          optional(:phase_us) => phase_us(),
          optional(:answered_at) => String.t() | nil,
          optional(:answered_own) => boolean(),
          optional(:answered_below) => String.t() | nil,
          optional(:answered_by) => String.t() | nil,
          optional(:building) => building() | nil,
          optional(:steps) => %{StepOutputs.scope_key() => StepOutputs.scope()},
          optional(:path_params) => %{String.t() => %{String.t() => String.t()}},
          # Context (spec 063): each name's value and the pipeline that wrote
          # it, and the matched pipelines in the order they were entered.
          optional(:context) => %{String.t() => %{value: term(), owner: String.t() | nil}},
          optional(:cascade) => [String.t()]
        }

  @typedoc """
  The response an Implementation of own steps makes: what its steps wrote to the
  response (status, headers, body), the pipeline, and the last step that
  wrote it. It becomes the answer when the request side ends
  (`finish_cascade/2`, or the request body phase when a step of it reads
  the body); nothing written, and the flow fails `no_response`, unless a
  step's dry run said it would write it (`would_write?`).
  """
  @type building :: %{
          pipeline_id: String.t() | nil,
          status: 100..599 | nil,
          headers: map(),
          body: binary() | nil,
          step_id: String.t() | nil,
          written?: boolean(),
          would_write?: boolean()
        }

  @typedoc """
  What the door spent on each phase it ran around the steps, in µs
  (`charge_phase/3`): the response head phase
  (`Streaming.ResponsePipelineTransforms`) and each held body phase
  (`Streaming.BodyRewrite.rewrite/7`, decoding and encoding included).
  nil for a phase the door did not run that way.
  """
  @type phase_us :: %{
          request_body: non_neg_integer() | nil,
          response: non_neg_integer() | nil,
          response_body: non_neg_integer() | nil
        }

  @typedoc """
  Whose steps these are; goes into every step's context. A preview adds
  `dry_run?` (steps that reach outside describe their effect instead),
  `run_step_id` (the one step that runs for real all the same) and
  `step_outputs` (the outputs the pipeline saved of its played steps,
  `Pipelines.SavedStepOutputs`, which their dry runs write).
  """
  @type identity :: %{
          optional(:tenant_id) => String.t() | nil,
          optional(:pipeline_id) => String.t() | nil,
          optional(:pipeline_name) => String.t() | nil,
          optional(:dry_run?) => boolean(),
          optional(:run_step_id) => String.t() | nil,
          optional(:step_outputs) => map() | nil,
          optional(:schemas) => :newest | :live | {:release, map()},
          optional(:schema_lookup) => (String.t() -> {:ok, map()} | :error)
        }

  @doc "The deepest a pipeline call may nest."
  @spec max_call_depth() :: pos_integer()
  def max_call_depth, do: @max_call_depth

  @doc "A step's timeout when it sets none, and a pipeline's deadline when it sets none."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc "A pipeline's deadline when it sets none."
  @spec default_deadline_ms() :: pos_integer()
  def default_deadline_ms, do: @default_deadline_ms

  @doc "The longest timeout or deadline a write accepts."
  @spec max_timeout_ms() :: pos_integer()
  def max_timeout_ms, do: @max_timeout_ms

  # ── prepare ──────────────────────────────────────────────────────────
  #
  # Preparing lives in `Runner.Prepare`; the runner keeps the names its
  # callers use.

  @doc "Prepares a pipeline's stored steps for running: `Prepare.prepare/2`."
  defdelegate prepare(lists, identity \\ %{}), to: Prepare

  @doc "A pipeline prepared once, in place: `Prepare.prepare_pipeline/2`."
  defdelegate prepare_pipeline(pipeline, identity), to: Prepare

  @doc "A pipeline with its parameters' schemas resolved: `Prepare.with_parameter_schemas/2`."
  defdelegate with_parameter_schemas(pipeline, identity), to: Prepare

  @doc "A declaration with its schemas resolved: `Prepare.prepare_parameters/2`."
  defdelegate prepare_parameters(parameters, identity), to: Prepare

  @doc "Whether a pipeline is in the prepared form: `Prepare.prepared?/1`."
  defdelegate prepared?(pipeline), to: Prepare

  @doc "The direction a side's directional steps get: `Prepare.side_direction/2`."
  defdelegate side_direction(side, own?), to: Prepare

  @doc "Whether an Implementation's own steps make a response: `Prepare.produces_response?/2`."
  defdelegate produces_response?(nodes), to: Prepare
  defdelegate produces_response?(nodes, callee_answers), to: Prepare

  @doc "The pipeline a Call step names: `Prepare.call_target_id/1`."
  defdelegate call_target_id(step), to: Prepare

  @doc "Why a step a choice strands on the head does not run: `Prepare.stranded_reason/0`."
  defdelegate stranded_reason(), to: Prepare

  @doc "A prepared node's error policy: `Prepare.policy/1`."
  defdelegate policy(node), to: Prepare

  @doc "A prepared node's timeout: `Prepare.timeout_ms/1`."
  defdelegate timeout_ms(node), to: Prepare

  @doc "One step prepared for a plugin module: `Prepare.prepare_with/6`."
  defdelegate prepare_with(module, settings, position, identity, step_id \\ nil, opts \\ []),
    to: Prepare

  @doc "The tenant-variable references a step's settings hold: `Prepare.var_refs/2`."
  defdelegate var_refs(module, settings), to: Prepare

  # ── step scopes and contexts ────────────────────────────────────────────

  # The scope a frame's steps keep their outputs in, and read them from:
  # its pipeline in the call it runs in (`frame.scope`).
  defp scope_key(frame), do: StepOutputs.scope_key(pipeline_id(frame.pipeline), frame.scope)

  # A pipeline's own scope outside any call: what a catch around its pivot
  # and its After read.
  defp top_scope_key(pipeline),
    do: StepOutputs.scope_key(pipeline_id(pipeline), pipeline_id(pipeline) || "")

  defp scope_outputs(frame),
    do: frame.ex |> Map.get(:steps, %{}) |> Map.get(scope_key(frame), %{})

  # What a step's view reads of its scope: the step outputs and the inputs
  # of the call the frame runs in (`Pipelines.CallInputs`).
  defp put_scope(view, frame) do
    view
    |> Map.put(:steps, scope_outputs(frame))
    |> Map.put(:input, call_input(frame))
    |> Map.put(:context, visible_context(frame))
    |> Map.put(:context_types, context_types(frame.pipeline))
  end

  # The context a frame sees (spec 063 FR-022): the names its own pipeline
  # wrote, and those of a pipeline entered before the matched pipeline it
  # runs for (`ex.cascade`), so the pipelines inside an owner and the ones
  # they call read it and the ones outside never do. A called pipeline also
  # sees what the pipelines that called it wrote (`:callers`). A name with
  # no owner (a preview's given context) is seen everywhere.
  defp visible_context(frame) do
    context = Map.get(frame.ex, :context) || %{}

    if context == %{} do
      %{}
    else
      cascade = Map.get(frame.ex, :cascade) || []
      own = pipeline_id(frame.pipeline)
      position = Map.get(frame, :position) || own
      limit = Enum.find_index(cascade, &(&1 == position)) || length(cascade)
      callers = Map.get(frame, :callers, [])

      for {name, %{value: value, owner: owner}} <- context,
          owner in [nil, own] or owner in callers or
            (Enum.find_index(cascade, &(&1 == owner)) || limit + 1) <= limit,
          into: %{},
          do: {name, value}
    end
  end

  # The names the frame's pipeline declares as context, with their types:
  # the only ones its steps may write (`Plugin.Location`).
  defp context_types(pipeline) do
    for entry <- Map.get(pipeline || %{}, :context) || [], into: %{} do
      {to_string(entry["name"] || entry[:name]),
       to_string(entry["type"] || entry[:type] || "text")}
    end
  end

  # A step's context writes (the names its view holds that the exchange does
  # not yet) taken into the exchange, owned by the frame's pipeline.
  defp put_context(ex, frame, view) do
    owner = pipeline_id(frame.pipeline)

    case new_context(ex, view) do
      added when added == %{} ->
        ex

      added ->
        owned = Map.new(added, fn {name, value} -> {name, %{value: value, owner: owner}} end)
        Map.put(ex, :context, Map.merge(Map.get(ex, :context) || %{}, owned))
    end
  end

  # The names a step's view holds that the exchange does not yet: what the
  # step wrote. A name is written once (spec 063 C10): `Location.write/3`
  # refuses a second write of a set name, so a name the exchange already
  # holds is never an overwrite to take.
  defp new_context(ex, view) do
    known = Map.get(ex, :context) || %{}

    for {name, value} <- Map.get(view, :context) || %{},
        not Map.has_key?(known, name),
        into: %{},
        do: {name, value}
  end

  # A frame's inputs: those of the call it runs in, else, in a matched
  # wrapper, its inner parameters as the pipelines inside it wrote them
  # (spec 059 Q10). On the response side they are worked out once when
  # the frame is made (`new_frame/4`); the request side keeps its
  # variables on the message, so there they are worked out on the read.
  # Either way they stay on the frame, never on the exchange, so no other
  # pipeline reads them.
  defp call_input(frame) do
    case {Map.get(frame.ex, :input), frame.phase} do
      {nil, :request} -> inner_input(frame.pipeline, frame_vars(frame))
      {nil, _phase} -> Map.get(frame, :inner_input)
      {inputs, _phase} -> inputs
    end
  end

  defp inner_input(pipeline, vars) do
    case inner_parameters(pipeline) do
      [] ->
        nil

      parameters ->
        Declarations.inner_input(parameters, Location.outer_values(%{vars: vars || %{}}))
    end
  end

  defp put_scope_outputs(ex, key, step_id, values) do
    steps = Map.get(ex, :steps) || %{}
    scope = steps |> Map.get(key, %{}) |> Map.put(step_id, values)
    Map.put(ex, :steps, Map.put(steps, key, scope))
  end

  # What a step returned of its outputs (`extras.values`), kept under its id
  # when it applied: its `body` and `outputs` only when a later step reads
  # them (`reads_of`), each value at most the variable cap. A value over it
  # fails the step with `step_output_too_large`; the outcome records what
  # was kept (`outputs`).
  defp keep_values({:applied, frame, out}, step, %{values: %{} = values})
       when map_size(values) > 0 do
    frame = note_last_value(frame, step, values)

    # Sized before anything is read: a body handle (`Plugin.Body`) by its
    # length, so a spooled body over the cap is refused without being read.
    kept = StepOutputs.kept(values, Map.get(step, :reads_of))

    case Map.get(step, :id) do
      id when is_binary(id) and id != "" and map_size(kept) > 0 ->
        case StepOutputs.check_size(kept, id, var_bytes(tenant_of(frame))) do
          :ok ->
            kept = plain_values(kept)
            frame = %{frame | ex: put_scope_outputs(frame.ex, scope_key(frame), id, kept)}
            {:applied, frame, Map.put(out, :outputs, kept)}

          {:error, message} ->
            # The call was made: its time stays outbound time.
            error = step_error(step, frame, "step_output_too_large", message)
            error = %{error | outbound_us: get_in(out, [:summary, :outbound_us])}
            {:failed, error, frame}
        end

      _no_id_or_nothing ->
        {:applied, frame, out}
    end
  end

  defp keep_values(result, _step, _extras), do: result

  # The result of a called pipeline is the default output (`body`) of the
  # last step that produced one (`run_callee/4`): kept on the frame of a
  # step of a callee's flow (`result?`, `with_call_results/1`). A body
  # handle stays a handle, unread: `call_result/5` reads it only where a
  # value is needed, and only within the cap.
  defp note_last_value(frame, %{result?: true}, %{"body" => {:inline, body}}),
    do: Map.put(frame, :last_value, body)

  defp note_last_value(frame, %{result?: true}, %{"body" => body}),
    do: Map.put(frame, :last_value, body)

  defp note_last_value(frame, _step, _values), do: frame

  # A body step's `body` output is the body it left, unless it gave its
  # own (a Script or a Transform writing elsewhere): taken only when a later
  # step reads it. A body edited over its file (`JsonDoc`'s pieces) lives
  # only until the step's end, so the output is its text, read then.
  defp body_output(extras, step, new_body) do
    values = Map.get(extras, :values) || %{}

    if not Map.has_key?(values, "body") and
         (StepOutputs.reads?(Map.get(step, :reads_of), "body") or Map.get(step, :result?) == true) and
         step.plugin != "request",
       do: Map.put(extras, :values, Map.put(values, "body", output_body(new_body))),
       else: extras
  end

  # A document's text is read with its size claimed while it is read
  # (`BodyClaim`), as the runner claims a body a step loads; with no room,
  # the output is left out, said in the log, and a later read of it finds
  # nothing.
  defp output_body(%JsonDoc{} = doc) do
    case BodyClaim.claim(JsonDoc.size(doc), BodyClaim.wait_left()) do
      {:ok, claim} ->
        try do
          JsonDoc.to_binary(doc)
        after
          if claim, do: BodyClaim.release(claim)
        end

      {:error, refusal} ->
        Logger.warning(
          "A step's body output was left out: " <> BodyClaim.message(refusal, "its text")
        )

        nil
    end
  end

  defp output_body(body), do: body

  # A body a step returned as a handle is read: an output is a value.
  defp plain_values(values) do
    Map.new(values, fn
      {name, value} when is_tuple(value) ->
        {name, if(Body.is_body(value), do: Body.read(value), else: value)}

      pair ->
        pair
    end)
  end

  # In a preview, a step that reaches outside and has no saved output
  # takes the output of the call it made on the recorded exchange, when the
  # preview found one (`Pipelines.ApiActions.recorded_outputs/4`): read from
  # the recording, nothing is sent. A called pipeline's steps find theirs
  # under its own id.
  #
  # A step that called more than once on the recorded exchange (inside a
  # For each, or a pipeline a Script's `pipeline.call` ran several times)
  # holds a list, one output per call in the order they were made: each
  # run of the step takes the next (`call_ordinals`, kept with the
  # runner's state across phases), and a run past the end takes the last.
  #
  # A pipeline test run (spec 067) holds a list per step too, one stub
  # per call; there a run with none left, or a step with no list at all,
  # is `{:missing, ordinal}`: the step fails `no_stub` rather than calling.
  # A stub is one attempt's answer: one the step does not take, which its
  # retry covers (`"failure"`, `TestRun`'s `outputs_of/4`), is followed by
  # the step's next stub, up to the retry's attempts and with no pause, and
  # the entry the step ends on carries the ones before it (`"attempted"`).
  # An attempt with no stub left is `no_stub` too: no stub answers twice.
  #
  # A run whose calls are answered by what they are (`call_answers`) has no
  # list per step: the answer is chosen once the step has built its call
  # (`outside/3`).
  defp recorded_output(_step, _context, %{ex: %{call_answers: answers}} = frame)
       when is_function(answers),
       do: {:none, frame}

  defp recorded_output(%{side_effect?: true} = step, context, frame)
       when not is_map_key(step, :saved) do
    pipeline_id = Map.get(context, :pipeline_id)

    by_step =
      case Map.get(frame.ex, :recorded_outputs) do
        %{} = outputs -> Map.get(outputs, pipeline_id) || %{}
        _none -> %{}
      end

    test_run? = Map.get(frame.ex, :test_run?) == true

    case Map.get(by_step, step.id) do
      %{} = entry ->
        {{:entry, entry}, frame}

      entries when test_run? ->
        next_attempt(entries, pipeline_id, step, frame, {[], 1, false})

      entries when is_list(entries) ->
        next_output(entries, pipeline_id, step, frame, false)

      _none ->
        {:none, frame}
    end
  end

  defp recorded_output(_step, _context, frame), do: {:none, frame}

  defp call_answers(frame), do: Map.get(frame.ex, :call_answers)

  # The step's next output from its list, and the frame counting it.
  defp next_output(entries, pipeline_id, step, frame, test_run?) do
    key = "#{pipeline_id}/#{step.id}"
    ordinals = Map.get(frame.ex, :call_ordinals) || %{}
    ordinal = Map.get(ordinals, key, 0)
    frame = %{frame | ex: Map.put(frame.ex, :call_ordinals, Map.put(ordinals, key, ordinal + 1))}

    case {Enum.at(List.wrap(entries), ordinal), test_run?} do
      {%{} = entry, _test_run?} -> {{:entry, entry}, frame}
      {nil, true} -> {{:missing, ordinal}, frame}
      {nil, false} -> last_output(entries, frame)
    end
  end

  # A test run's next stub for the step, and the stubs after it while the
  # step's retry asks for another attempt. A 401 a round ends on, to a step
  # that authorizes (`renews?`), is followed once by the next stub, the
  # call a live step makes with a renewed token, which starts a fresh round
  # of the retry (`Plugins.Request`'s `renewed/8`). `round` counts the
  # attempts of the round, `failed` every stub passed.
  defp next_attempt(entries, pipeline_id, step, frame, {failed, round, renewed?}) do
    case next_output(entries, pipeline_id, step, frame, true) do
      {{:entry, %{"failure" => %{retry?: true, max_attempts: most}} = entry}, frame}
      when round < most ->
        next_attempt(entries, pipeline_id, step, frame, {[entry | failed], round + 1, renewed?})

      {{:entry, %{"failure" => %{renews?: true}} = entry}, frame} when not renewed? ->
        next_attempt(entries, pipeline_id, step, frame, {[entry | failed], 1, true})

      {{:entry, entry}, frame} ->
        {{:entry, Map.put(entry, "attempted", Enum.reverse(failed))}, frame}

      missing ->
        missing
    end
  end

  defp last_output(entries, frame) do
    case List.last(entries) do
      %{} = entry -> {{:entry, entry}, frame}
      _none -> {:none, frame}
    end
  end

  defp with_recorded(step, {:entry, entry}), do: Map.put(step, :saved, entry)
  defp with_recorded(step, :none), do: step

  # In a preview, a Throttle or Circuit breaker step that refused the
  # recorded exchange refuses it again (`Plugins.Throttle`,
  # `Plugins.CircuitBreaker`): whether a turn was free is the recording's,
  # as the upstream's answer is, and the dry run takes none to find out.
  # `ApiActions.recorded_outputs/4` reads it off the execution as
  # `%{"refused" => …}`.
  defp with_recorded_refusal(context, step, frame, true) do
    case frame.ex
         |> Map.get(:recorded_outputs)
         |> recorded_for(Map.get(context, :pipeline_id), step.id) do
      %{"refused" => %{} = refusal} -> Map.put(context, :recorded_refusal, refusal)
      _none -> context
    end
  end

  defp with_recorded_refusal(context, _step, _frame, _dry_run?), do: context

  defp recorded_for(%{} = outputs, pipeline_id, step_id) do
    case Map.get(outputs, pipeline_id) do
      %{} = by_step -> Map.get(by_step, step_id)
      _none -> nil
    end
  end

  defp recorded_for(_outputs, _pipeline_id, _step_id), do: nil

  defp no_stub_error(step, frame, ordinal),
    do:
      step_error(
        step,
        frame,
        "no_stub",
        "the test has no answer for call #{ordinal + 1} of step #{Map.get(step, :id)}"
      )

  # ── reading prepared pipelines ─────────────────────────────────────────

  @doc """
  Every prepared plugin step of a pipeline's flow (both sides and the
  catches of the Try around its pivot) and On error (both preparations),
  depth first. Containers are left out.
  """
  @spec steps(map()) :: [prepared_step()]
  def steps(pipeline) do
    flow = prepared_flow(pipeline)

    Node.steps_in(
      flow.request ++ flow.response ++ catch_nodes(pipeline) ++ on_error_nodes(pipeline)
    )
  end

  @doc "The prepared nodes of a pipeline's On error, both preparations."
  @spec on_error_nodes(map()) :: [map()]
  def on_error_nodes(pipeline) do
    case Map.get(pipeline, :on_error) do
      %{request: request, response: response} -> List.wrap(request) ++ List.wrap(response)
      list when is_list(list) -> list
      _none -> []
    end
  end

  @doc "The prepared nodes of the catches of the Try around a pipeline's pivot."
  @spec catch_nodes(map()) :: [map()]
  def catch_nodes(pipeline),
    do: pipeline |> pivot_catches() |> Enum.flat_map(&List.wrap(&1.steps))

  # A prepared pipeline's flow. A pipeline prepared in the shape before the
  # flow (prepared `on_receive` and `on_send` lists, built by hand or
  # embedded by a module compiled under `Matching.semantics_version/0` 1)
  # reads as one: its lists are the two sides, around a Continue when it is
  # marked `continue`, an Upstream otherwise, as the migration converts a
  # stored one.
  defp prepared_flow(pipeline) do
    case Map.get(pipeline, :flow) do
      %{request: _, response: _} = flow ->
        flow

      _none ->
        kind = if Map.get(pipeline, :continue) == true, do: :continue, else: :upstream

        %{
          request: List.wrap(Map.get(pipeline, :on_receive)),
          pivot: %{kind: kind, id: nil, path: "implementation/pivot", try_id: nil, catches: nil},
          response: List.wrap(Map.get(pipeline, :on_send))
        }
    end
  end

  @doc "A prepared pipeline's pivot (`prepare/2`), or nil when its flow has none."
  @spec pivot(map()) :: prepared_pivot() | nil
  def pivot(pipeline), do: Map.get(prepared_flow(pipeline), :pivot)

  defp pivot_catches(pipeline) do
    case pivot(pipeline) do
      %{catches: [_ | _] = catches} -> catches
      _none -> []
    end
  end

  @doc """
  Per side, whether a prepared pipeline's body steps stream, judged from
  its settings alone (the editor, `Pipelines.Validation`): `nil` when no step
  works on that body, `true` when every one streams, `%{holds: reason}`
  naming the first that does not and why. Live traffic decides on the walk
  it takes (`plan_body/4`), so a step in a branch it skips does not count
  there.
  """
  @spec body_streaming(pipeline()) :: %{request: term(), response: term()}
  def body_streaming(pipeline) do
    %{
      request: side_streaming(pipeline, :request_body),
      response: side_streaming(pipeline, :response_body)
    }
  end

  defp side_streaming(pipeline, phase) do
    needs = needs_context(pipeline)

    case Enum.filter(section_steps(pipeline, phase), &asks_for?(&1, phase, needs)) do
      [] ->
        nil

      steps ->
        # A Call that follows a body step asks for the phase but holds the
        # body only when its callee does (`runs_in?/3`).
        holding_needs = Map.put(needs, :holding?, true)

        holding =
          if phase == :request_body and keep_request_body?([pipeline]),
            do: "a response step reads the request body",
            else:
              steps
              |> Enum.filter(&asks_for?(&1, phase, holding_needs))
              |> Enum.find_value(&holding_reason/1)

        if holding, do: %{holds: holding}, else: true
    end
  end

  defp holding_reason(step) do
    case Map.get(step, :streams?) || StepKinds.streams(step.module, step.opts) do
      true ->
        nil

      {:holds, reason} ->
        "step #{Map.get(step, :id) || Map.get(step, :path)} (#{step.plugin}): #{reason}"
    end
  end

  @doc """
  The prepared steps of the flow's side that runs in the normal walk of
  `phase` (the request side for the request phases, the response side for
  the response phases), depth first.
  """
  @spec section_steps(map(), phase()) :: [prepared_step()]
  def section_steps(pipeline, phase), do: pipeline |> section_nodes(phase) |> Node.steps_in()

  @doc "`section_steps/2` with the containers, as prepared."
  @spec section_nodes(map(), phase()) :: [map()]
  def section_nodes(pipeline, phase) when phase in [:request, :request_body],
    do: prepared_flow(pipeline).request

  def section_nodes(pipeline, phase) when phase in [:response, :response_body],
    do: prepared_flow(pipeline).response

  defp phase_side(phase) when phase in [:request, :request_body], do: :request
  defp phase_side(_phase), do: :response

  # An Implementation of own steps makes the response: its request side may write
  # the response it builds (`building`).
  defp pivotless?(pipeline), do: is_nil(pivot(pipeline))

  @doc """
  The exchange the later phases share, from the request as the request
  phase left it: the variables its steps set (the request's
  `:pipeline_vars`), the runner's state (`:pipeline_state`: decisions and
  budgets) and the request without them (and without the cascade's
  `:pipeline_result`, which the codec acts on itself). `nil` gives an
  empty exchange. `stop` is set by the phase that ends the exchange's
  steps, and cleared by the next phase run.
  """
  @spec exchange(map() | nil) :: exchange()
  def exchange(nil) do
    %{
      vars: %{},
      request: nil,
      request_body: nil,
      response: nil,
      decisions: %{},
      budgets: %{},
      call_depth: 0,
      call_deadline: nil,
      error: nil,
      stop: nil,
      secrets: [],
      answered_at: nil,
      answered_own: false,
      answered_below: nil,
      answered_by: nil,
      building: nil,
      steps: %{},
      path_params: %{},
      context: %{},
      cascade: [],
      var_scopes: %{},
      var_owner: nil,
      test_run?: false,
      no_bypass?: false,
      call_ordinals: %{},
      directives: %{},
      carried: %{},
      json_docs: %{}
    }
  end

  def exchange(request) when is_map(request) do
    state = Map.get(request, :pipeline_state) || %{}

    %{
      vars: Map.get(request, :pipeline_vars) || %{},
      request:
        Map.drop(request, [
          :pipeline_vars,
          :pipeline_state,
          :pipeline_result,
          :pipeline_owner,
          :pipeline_dry_run,
          :pipeline_ignore_cache,
          :pipeline_recorded_outputs,
          :pipeline_call_answers,
          :pipeline_called_drafts,
          :pipeline_store_scope,
          :pipeline_test_run,
          :pipeline_call_targets,
          :pipeline_trace_steps,
          :pipeline_no_bypass
        ]),
      # A dry run (the match tester's request): every step that reaches
      # outside says what it would do instead (`run_step_within/5`), in the
      # pipelines it calls too.
      dry_run?: Map.get(request, :pipeline_dry_run) == true,
      # A preview that asked to ignore cached entries: every response
      # cache lookup misses, and nothing shared is read (`Store.ResponseLookup`).
      ignore_cache?: Map.get(request, :pipeline_ignore_cache) == true,
      # A preview that shows what each step changed (the flow view's,
      # `Pipelines.Preview`'s `:trace_steps`): each step's outcome keeps
      # the message as the step got it and left it (`trace_step/2`).
      # Never set on traffic.
      trace_steps?: Map.get(request, :pipeline_trace_steps) == true,
      # A preview's outputs read off the recorded exchange, pipeline id =>
      # step id => entry (`Pipelines.Preview`): a dry-run step with no saved
      # output takes its own, in the pipelines it calls too
      # (`with_recorded_output/3`).
      recorded_outputs: Map.get(request, :pipeline_recorded_outputs) || %{},
      # A function that answers the calls of a test run by what they are,
      # whichever step makes them (`Testing.RecordedAnswers`), in place of
      # outputs per step: `fn step, built_call, context -> {:ok, entry} |
      # {:error, type, message} end` (`outside/3`).
      call_answers: Map.get(request, :pipeline_call_answers),
      # The drafts a preview runs in place of the saved pipelines they are
      # of, pipeline id => prepared pipeline (`Pipelines.Preview`'s
      # `:called_drafts`): a call finds its callee among them first
      # (`callee/3`), in the pipelines it calls too.
      called_drafts: Map.get(request, :pipeline_called_drafts) || %{},
      # A pipeline test run's private store (spec 067, `Store.Scope`): the
      # scoped tenant every store read and write of the run goes to, in
      # the pipelines it calls too. Under it a dry run writes, into the
      # scope (`store_dry_run?/2`).
      store_scope: Map.get(request, :pipeline_store_scope),
      # The environment whose stores, response caches and gates the
      # exchange uses (`Store.Scope.environment/2`), in the pipelines it
      # calls too; nil for the default one. A test run's scope wins.
      store_environment: TenantVars.environment(request),
      # A pipeline test run (spec 067): every step that reaches outside is
      # answered from the test's stubs, one per call in order
      # (`recorded_output/3`, `call_ordinals`), or fails `no_stub`; its
      # step failures log at debug (`failure_level/2`).
      test_run?: Map.get(request, :pipeline_test_run) == true,
      # A source trigger's message run (`Triggers.MessageRun`): no pipeline in
      # the exchange bypasses, a called one and an On error handler's
      # included, and a refusal over a body is never gone on past
      # (`refusing?/2`, `unheld_refusal/3`, `body_refusal?/2`), so a step
      # left out can never end in a 2xx that deletes the message
      # unprocessed.
      no_bypass?: Map.get(request, :pipeline_no_bypass) == true,
      call_ordinals: Map.get(state, :call_ordinals, %{}),
      call_targets: Map.get(request, :pipeline_call_targets),
      request_body: nil,
      response: nil,
      decisions: Map.get(state, :decisions, %{}),
      budgets: Map.get(state, :budgets, %{}),
      # A Request step's call arrives one level deeper than the exchange
      # that made it: the door reads the depth off the request
      # (`Proxy.ForwardCall.depth_header/0`).
      call_depth: Map.get(request, :call_depth, 0),
      # A Request step's call has until then (monotonic milliseconds) to
      # answer, the door says (`Proxy.ForwardCall`): no step's time left
      # reaches past it (`run_step/3`).
      call_deadline: Map.get(request, :call_deadline),
      error: nil,
      stop: nil,
      # The parts the steps left a stamped secret reference in so far: the
      # request phase's ride its state; a Request step's call arrives with
      # its caller's (`ExchangeMetadata`, the door puts them on the request).
      # Both, since `[]` is truthy: neither may hide the other.
      secrets: Enum.uniq(Map.get(state, :secrets, []) ++ (Map.get(request, :secrets) || [])),
      answered_at: answered_at(Map.get(request, :pipeline_result)),
      answered_own: answered_own?(Map.get(request, :pipeline_result)),
      answered_below: answered_below(Map.get(request, :pipeline_result)),
      answered_by: answered_by(Map.get(request, :pipeline_result)),
      building: Map.get(state, :building),
      steps: Map.get(state, :steps, %{}),
      path_params: Map.get(state, :path_params, %{}),
      context: Map.get(state, :context, %{}),
      cascade: Map.get(state, :cascade, []),
      # The lower-case names of the request's headers its steps spelled
      # otherwise (`with_state/2`), for the phases after it (`fresh_phase/1`).
      request_header_names: Map.get(state, :header_names),
      # Each pipeline's own variables (spec 063 S3): `vars` holds the
      # pipeline whose steps run (`var_owner`), `var_scopes` the others'
      # (`enter_vars/1`).
      var_scopes: Map.get(state, :var_scopes, %{}),
      var_owner: Map.get(state, :var_owner),
      # The directives set so far, across the pipelines: the forwarder reads
      # the merged ones when the pipelines are done, a step that acts while
      # they run reads these (`context.directives`). They start from the
      # settings of the environment the request runs in
      # (`EnvironmentSettings.under/2`, the same each time it is merged in).
      directives: EnvironmentSettings.under(Map.get(state, :directives, %{}), request),
      # What the head runs of `checks_head: true` steps handed their body
      # runs (`put_carry/3`).
      carried: Map.get(state, :carried, %{}),
      # The JSON documents of the exchange's bodies, by body, built by the
      # first step that read a path out of one (`keep_built_docs/3`).
      json_docs: %{}
    }
  end

  # The pipeline whose answer a request-side stop gives: the On error that
  # answered, else the pipeline whose step or flow answered.
  defp answered_at(%{status: :respond} = summary),
    do: Map.get(summary, :handled_by) || Map.get(summary, :pipeline_id)

  defp answered_at(_summary), do: nil

  # Whether the answer is the one the pipeline's Implementation made (its
  # own steps, or a Respond among them), so its After runs on it too.
  defp answered_own?(%{status: :respond, handled_by: nil} = summary),
    do: Map.get(summary, :own, false) == true

  defp answered_own?(_summary), do: false

  # The Close an own answer lands below (`skipped_to/1`), or nil.
  defp answered_below(%{status: :respond, handled_by: nil} = summary),
    do: Map.get(summary, :below)

  defp answered_below(_summary), do: nil

  # Who gave an own answer that landed below a Close: `"cache"` for a
  # Response cache step's hit (`put_answered_by/2`), else nil.
  defp answered_by(%{status: :respond, handled_by: nil} = summary),
    do: Map.get(summary, :answered_by)

  defp answered_by(_summary), do: nil

  @doc """
  The path of the Close a step's outcome skipped to: a Throttle or Circuit
  breaker step that refused with `on_refusal: skip_to_after` answered, and
  its pipeline's After runs from below that Close. Nil for any other.
  """
  @spec skipped_to(map() | nil) :: String.t() | nil
  def skipped_to(%{summary: %{skipped_to: path}}) when is_binary(path), do: path
  def skipped_to(_outcome), do: nil

  @doc """
  The outcome that ended the exchange's steps, or nil: `%{status:
  :respond | :error, answer, error, pipeline_id, step_id, handled_by}` as
  the last phase left it in the exchange.
  """
  @spec stop(map() | nil) :: map() | nil
  defdelegate stop(exchange), to: PipelineHook

  @doc """
  Whether a step of the applied pipelines reads the request body in a
  response phase (`Plugin.Signature.keeps_request_body?/1`), so the
  request body phase keeps it in the exchange.
  """
  @spec keep_request_body?([pipeline()]) :: boolean()
  def keep_request_body?(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(steps(pipeline), &(Map.get(&1, :keeps_request_body?) == true and runs?(&1)))
    end)
  end

  @doc """
  Whether a step of the applied pipelines uses the exchange view
  (`Plugin.Signature.exchange?/1` or the `exchange: true` trait).
  """
  @spec uses_exchange?([pipeline()]) :: boolean()
  def uses_exchange?(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(steps(pipeline), &(Map.get(&1, :exchange?) == true and runs?(&1)))
    end)
  end

  defp runs?(%{disabled: true}), do: false
  defp runs?(%{error: [_ | _]}), do: false
  defp runs?(%{module: nil}), do: false
  defp runs?(_step), do: true

  @doc """
  Whether any step of the applied pipelines' normal walk asks for this
  phase (`StepKinds.requirements/3`). A call step asks for every phase of its
  section's side (its callee is looked up when it runs). An innermost
  pipeline whose answer waits for an outer pipeline's request body steps
  (`finish_cascade/2`) asks for the request body phase, where it answers.
  """
  @spec needs_phase?([pipeline()], :response | :request_body | :response_body) :: boolean()
  def needs_phase?(pipelines, phase) do
    Enum.any?(pipelines, fn pipeline ->
      needs = needs_context(pipeline)

      Enum.any?(section_steps(pipeline, phase), &asks_for?(&1, phase, needs)) or
        (phase == :response and response_cache?(pipeline)) or
        (phase == :request_body and Map.get(pipeline, :answers_after_request_body?) == true)
    end)
  end

  # A response cache decides on the response head whether to keep it
  # (`record_pivot/3`), so that phase runs for it.
  defp response_cache?(pipeline), do: match?(%{cache: %{disabled: false}}, pivot(pipeline))

  # The directives that add to a tenant list rather than replace a value:
  # one pipeline must not cancel another's redaction.
  @union_directive_keys [
    :redact_headers,
    :redact_query_params,
    :redact_request_body,
    :redact_response_body
  ]

  @doc """
  Merges directives in order: the last to set a key wins, except the
  redaction lists, which are unioned, earlier entries first, without
  duplicates, and `plugin_settings`, merged per plugin and per key, the
  last to set a plugin's key winning (`Runner.Fill`).
  """
  @spec merge_directives([map()]) :: map()
  def merge_directives(list) when is_list(list),
    do: Enum.reduce(list, %{}, &merge_two_directives(&2, &1))

  # `later` wins every key but the union keys.
  defp merge_two_directives(earlier, later) do
    Map.merge(earlier, later, fn
      key, earlier_list, later_list when key in @union_directive_keys ->
        Enum.uniq(earlier_list ++ later_list)

      :plugin_settings, earlier_plugins, later_plugins ->
        Map.merge(earlier_plugins, later_plugins, fn _id, earlier_values, later_values ->
          Map.merge(earlier_values, later_values)
        end)

      _key, _earlier_value, later_value ->
        later_value
    end)
  end

  # ── the request phase ──────────────────────────────────────────────────

  @doc """
  Runs the request phase of one pipeline: its On receive section on the
  request head. Returns a `Runner.Result`: `message` is the request after
  the steps, `directives` the pipeline's merged directives, `outcomes` one
  per node visited.

  Variables the steps set travel on the request as `:pipeline_vars`
  (absent while there are none), so the next pipeline's steps see them,
  and the runner's state (decisions, budgets) as `:pipeline_state`;
  `exchange/1` takes both off.
  """
  # The request's keys the runner takes into the exchange (`exchange/1`)
  # and never reads off the message: the prepared callees and the
  # preview's and test run's recorded outputs and drafts.
  @runner_only_request_keys [
    :pipeline_call_targets,
    :pipeline_recorded_outputs,
    :pipeline_call_answers,
    :pipeline_called_drafts
  ]

  @spec run_request(pipeline(), map()) :: Result.t()
  def run_request(pipeline, request) do
    exchange = exchange(request)
    # What only the runner reads, and reads off the exchange (`exchange/1`),
    # stays off the message the steps get: a step in a task of its own
    # copies its message, its view and the exchange's request, each of
    # which would hold every prepared pipeline it may call. It goes back on
    # the message for the next pipeline of the cascade.
    {runner_only, request} = Map.split(request, @runner_only_request_keys)
    # The pipeline before this one in the cascade left the lower-case names
    # it knew in the state (`with_state/2`): indexed with them, no name a
    # step wrote is lower-cased again.
    known =
      case request do
        %{pipeline_state: %{header_names: names}} -> names
        _none -> nil
      end

    request =
      request
      |> Map.delete(:pipeline_state)
      |> Location.with_header_names(known)

    frame =
      new_frame(pipeline, :request, :flow, exchange)
      |> Map.put(:msg, request)
      |> enter_vars()
      |> put_building(pipeline)

    {status, value, frame} = walk_request(pipeline, frame)
    if status != :cont, do: close_open_fills(frame.ex)
    request = with_state(frame.msg, frame)

    result = %Result{
      status: status,
      header_names: header_names_of(frame.msg),
      message: request |> Map.merge(runner_only) |> unindexed(),
      directives: frame.directives,
      outcomes: Enum.reverse(frame.outcomes),
      exchange:
        %{
          frame.ex
          | request: Map.drop(request, [:pipeline_vars, :pipeline_state, :header_names]),
            vars: frame_vars(frame)
        }
        |> keep_header_names(:request, frame.msg)
    }

    finish(result, status, value)
  end

  # A call that arrived at the depth cap runs no step (FR-056): its
  # pipelines fail it at once, and On error may answer.
  defp walk_request(pipeline, %{ex: %{call_depth: depth}} = frame)
       when depth >= @max_call_depth do
    error =
      Error.new("depth_exceeded", "pipeline calls nest deeper than #{@max_call_depth}",
        pipeline_id: pipeline_id(pipeline)
      )

    {:error, error, frame}
  end

  defp walk_request(pipeline, frame), do: walk(section_nodes(pipeline, :request), frame)

  # An Implementation of own steps starts the response it makes, or goes on with
  # the one its request head phase started (`building`).
  defp put_building(frame, pipeline) do
    if pivotless?(pipeline) do
      id = pipeline_id(pipeline)

      building =
        case frame.ex.building do
          %{pipeline_id: ^id} = building -> building
          _other -> new_building(id)
        end

      %{frame | ex: %{frame.ex | building: building}}
    else
      frame
    end
  end

  defp new_building(pipeline_id),
    do: %{
      pipeline_id: pipeline_id,
      status: nil,
      headers: %{},
      body: nil,
      step_id: nil,
      written?: false,
      would_write?: false
    }

  defp finish(result, :cont, _value), do: result
  defp finish(result, :respond, answer), do: %{result | answer: answer}
  defp finish(result, :error, error), do: %{result | error: error}

  # The runner's state rides on the request between the pipelines of the
  # request phase and into the exchange (`exchange/1`).
  defp with_state(request, frame) do
    state = %{
      decisions: frame.ex.decisions,
      budgets: frame.ex.budgets,
      secrets: Map.get(frame.ex, :secrets, []),
      building: Map.get(frame.ex, :building)
    }

    # Each only once it holds something, as the request carried them
    # before: the step outputs a step kept, the path values the pipelines
    # matched, context and the order the matched pipelines were entered in
    # (spec 063), and the other pipelines' variables (S3).
    state =
      Enum.reduce(
        [
          :steps,
          :path_params,
          :context,
          :cascade,
          :var_scopes,
          :call_ordinals,
          :directives,
          :carried
        ],
        state,
        fn key, acc ->
          put_nonempty(acc, key, Map.get(frame.ex, key))
        end
      )

    state =
      if keep_var_owner?(frame.ex, request, state),
        do: Map.put(state, :var_owner, frame.ex.var_owner),
        else: state

    # The lower-case names of the headers the steps spelled otherwise, for
    # the next pipeline of the cascade (`run_request/2`) and the door.
    state = put_nonempty(state, :header_names, Location.header_names(request))

    Map.put(request, :pipeline_state, state)
  end

  defp put_nonempty(state, _key, value) when value in [nil, [], %{}], do: state
  defp put_nonempty(state, key, value), do: Map.put(state, key, value)

  # Whose variables the request carries matters only while there are
  # some to put away, on the request or in the other pipelines' scopes:
  # with none the next pipeline starts empty anyway.
  defp keep_var_owner?(ex, request, state) do
    owned? = Map.get(ex, :var_owner) != nil
    vars? = Map.get(request, :pipeline_vars) not in [nil, %{}]
    owned? and (vars? or Map.has_key?(state, :var_scopes))
  end

  @doc """
  The applied form of a pipeline after its request phase: its directives,
  its outcomes (`step_outcomes`) and the result's summary (`result`,
  `Result.summary/2`).
  """
  @spec applied(map(), Result.t()) :: map()
  def applied(pipeline, %Result{} = result) do
    Map.merge(pipeline, %{
      directives: result.directives,
      step_outcomes: result.outcomes,
      result: Result.summary(result, pipeline_id(pipeline))
    })
  end

  @doc """
  One pass of the request-phase cascade, for the evaluator and the
  compiled modules: runs `pipeline`'s request side and returns the request
  for the next pipeline, the applied pipeline and whether the cascade goes
  on: the pipeline's flow has a Continue pivot and its request side did
  not answer or fail. A pivot of kind Upstream, or none, ends the matched
  set.

  A caller the pipeline's access block does not allow (`Pipelines.Access`)
  runs none of its steps: the cascade ends on a `forbidden` error stop,
  marked `refused`, which `finish_cascade/2` hands to no On error.

  A pipeline of a call with a draft token may have changed the request it hands
  on, to the next pipeline or the upstream: where Live refuses the client that
  request (`pipeline_state.live_access`, `Access.live_refusal/2` and
  `sent_elsewhere_refusal/3`), the cascade ends the same way.
  """
  @spec cascade_step(map(), map()) :: {map(), map(), boolean()}
  def cascade_step(pipeline, request) do
    request = request |> put_path_params(pipeline) |> put_cascade(pipeline)

    if Access.allows?(pipeline, request) do
      result = run_request(pipeline, request)
      continue? = match?(%{kind: :continue}, pivot(pipeline)) and result.status == :cont

      case hand_on(result, continue?, pipeline, request) do
        %Error{} = error -> refuse_client(pipeline, result, error)
        message -> {message, applied(pipeline, result), continue?}
      end
    else
      error = Access.forbidden(pipeline_id(pipeline))
      refuse_client(pipeline, %Result{status: :cont, message: request}, error)
    end
  end

  # The message as the pipeline leaves it, for the next one or the upstream,
  # or the refusal Live gives the client it (a call with a draft token). The
  # runner's state is made anew by `run_request/2`, so what Live lets in is put
  # on it again for the next pipeline.
  defp hand_on(%{message: message, status: :cont}, continue?, pipeline, %{
         pipeline_state: %{live_access: live}
       }) do
    refusal =
      if continue?,
        do: Access.live_refusal(live, message),
        else: Access.sent_elsewhere_refusal(live, pipeline, message)

    refusal ||
      Map.update(message, :pipeline_state, %{live_access: live}, &Map.put(&1, :live_access, live))
  end

  defp hand_on(result, _continue?, _pipeline, _request), do: result.message

  defp refuse_client(pipeline, result, error) do
    applied = applied(pipeline, %{result | status: :error, error: error})
    {result.message, Map.update!(applied, :result, &Map.put(&1, :refused, true)), false}
  end

  # The matched pipelines in the order they were entered, for context's
  # visibility (spec 063 FR-022): a frame sees a name its own pipeline or
  # one entered before it wrote (`visible_context/1`).
  defp put_cascade(request, pipeline) do
    state = Map.get(request, :pipeline_state) || %{}
    cascade = Map.get(state, :cascade, []) ++ [pipeline_id(pipeline)]
    Map.put(request, :pipeline_state, Map.put(state, :cascade, cascade))
  end

  @doc """
  The values `pipeline`'s path template matched in the request path as
  it stands (after an earlier pipeline's Rewrite), kept in the runner's
  state by pipeline (`ex.path_params`) and put on the request as
  `:path_params` for its own steps: the previous pipeline's do not reach
  this one (`Pipelines.PathParams`). `cascade_step/2` puts them before a
  pipeline's request side; the editor's preview, which runs one pipeline
  with `run_request/2`, does the same.
  """
  @spec put_path_params(map(), map()) :: map()
  def put_path_params(request, pipeline) do
    case PathParams.extract(pipeline, Map.get(request, :path)) do
      params when params == %{} ->
        Map.delete(request, :path_params)

      params ->
        state = Map.get(request, :pipeline_state) || %{}
        all = state |> Map.get(:path_params, %{}) |> Map.put(pipeline_id(pipeline), params)

        request
        |> Map.put(:path_params, params)
        |> Map.put(:pipeline_state, Map.put(state, :path_params, all))
    end
  end

  # A message with `params` as its own path values; none is no key, so a
  # request without a template looks as it did before path templates.
  defp with_path_params(message, params) when params == %{},
    do: Map.delete(message, :path_params)

  defp with_path_params(message, params), do: Map.put(message, :path_params, params)

  @doc """
  Finishes the request-phase cascade on the last applied pipeline (the
  innermost):

    * its access block refused the caller (`cascade_step/2`): the error
      stop stands, with no On error;
    * its steps failed: On error runs in the request phase
      (`handle_error/5`), innermost first and outward, and each handler's
      outcomes go to its pipeline;
    * its flow has no pivot: the response its steps made becomes the
      answer (`building_answer/2`), or the flow fails `no_response`, which
      On error handles; unless a step of a request side reads the
      request body, when the request body phase decides
      (`run_body/6`);
    * its request side answered (a Respond in Before): that is the answer,
      unless a step of an outer pipeline's request side reads the request
      body (a Validate API in Before), when the request body phase runs
      those first and answers with it after (`request_body_tail/2`);
    * its pivot is Upstream and the request carries `no_upstream?` (the
      site has no upstream any more): the step fails `no_upstream`, logged.

  Returns the request (carrying `:pipeline_result` when the cascade
  answered or failed) and the applied pipelines.
  """
  @spec finish_cascade(map(), [map()]) :: {map(), [map()]}
  def finish_cascade(request, []), do: {request, []}

  def finish_cascade(request, applied) do
    applied = skip_configured(applied)
    last = List.last(applied)

    case Map.get(last, :result) do
      %{status: :error, refused: true} = summary ->
        summary = with_fail_closed_type(summary, request, request, nil)
        {Map.put(request, :pipeline_result, summary), applied}

      %{status: :error, error: error} ->
        fail_cascade(request, applied, error)

      %{status: :respond} = summary ->
        # Only the outer pipelines count: the innermost one answered, so
        # its own request-body steps never run (`run_phase` skips it).
        if Enum.any?(Enum.drop(applied, -1), &request_body_side?/1),
          do: {request, answer_after_request_body(applied)},
          else: {Map.put(request, :pipeline_result, summary), applied}

      _cont ->
        finish_unanswered(request, applied, last)
    end
  end

  @doc """
  The request as a private pipeline (`prepared`) changes it just before it
  goes out, after the cascade that ends at an Upstream, or after none: a
  simulation's Real system rule with a "Prepared by"
  (`Proxy.Simulated`). It joins the applied pipelines last, so its body
  steps run after theirs, and its failure ends the exchange like any other,
  handled by no On error of theirs. A request the cascade answered, or
  that its own steps answer, is no call: it stays as it is. A pipeline's
  response cache is not filled by the answer to a changed request.
  """
  @spec prepare_call(map(), [map()], map()) :: {map(), [map()]}
  def prepare_call(%{pipeline_result: _stop} = request, applied, _prepared),
    do: {request, applied}

  def prepare_call(request, applied, prepared) do
    if applied != [] and pivotless?(List.last(applied)) do
      {request, applied}
    else
      {request, ran, _continue?} = cascade_step(prepared, request)
      {request, ran} = finish_cascade(request, [ran])
      {request, applied ++ ran}
    end
  end

  @doc """
  The applied pipelines, each carrying the plugin settings their
  Configuration steps set (`:fill_directives`), when they set any.
  Configuration steps run only in the request head phase, so once the
  cascade is done these are the values every response step runs with. The
  phase checks (`needs_phase?/2`, `holds_body?/4`) read them: a step they
  skip (a value its field lists in `skips`, `Runner.Fill.skipping/2`) asks
  for its side's head phase only, where the walk records it skipped, and
  for no body, so the proxy holds none for it. A Call or For each
  whose callee has such a step is checked the same way, the values passed
  down.
  """
  @spec skip_configured([map()]) :: [map()]
  def skip_configured(applied) when is_list(applied) do
    settings =
      applied
      |> Enum.map(&Map.get(&1, :directives, %{}))
      |> merge_directives()
      |> Map.get(:plugin_settings, %{})

    if settings == %{},
      do: applied,
      else: Enum.map(applied, &Map.put(&1, :fill_directives, %{plugin_settings: settings}))
  end

  # The innermost pipeline's request side went on: its own Implementation
  # answers now unless a step of it, or of an outer pipeline, reads the
  # body; an Upstream on a site that lost its upstream fails.
  defp finish_unanswered(request, applied, last) do
    cond do
      pivotless?(last) and not Enum.any?(applied, &request_body_side?/1) ->
        answer_now(request, applied, last)

      pivotless?(last) and not request_body_side?(last) ->
        {request, answer_after_request_body(applied)}

      true ->
        finish_upstream(request, applied, last)
    end
  end

  defp finish_upstream(request, applied, last) do
    cond do
      match?(%{kind: :upstream}, pivot(last)) and Map.get(request, :no_upstream?) == true ->
        fail_cascade(request, applied, no_upstream_error(last))

      match?(%{kind: :upstream, cache: %{disabled: false}}, pivot(last)) ->
        look_up_response(request, applied, last)

      true ->
        {request, applied}
    end
  end

  # The innermost pipeline's own Implementation answers on the request
  # head, no step reading the body.
  defp answer_now(request, applied, last) do
    case building_answer(exchange(request).building, last) do
      {:ok, summary} -> {Map.put(request, :pipeline_result, summary), applied}
      {:error, error} -> fail_cascade(request, applied, error)
      :would_write -> {request, applied}
    end
  end

  # The innermost pipeline answers once the request body phase has run an
  # outer pipeline's body steps (`request_body_tail/2`): it asks for that
  # phase (`needs_phase?/2`), so a door runs the phase over it too.
  defp answer_after_request_body(applied),
    do: List.update_at(applied, -1, &Map.put(&1, :answers_after_request_body?, true))

  defp fail_cascade(request, applied, error) do
    candidates = Enum.reverse(applied)
    exchange = exchange(request)
    handled = handle_error(candidates, error, :request, request, exchange)
    applied = record_handler(applied, handled)
    summary = with_fail_closed_type(handled.summary, request, request, nil)
    request = release_unwound_holds(request, applied, summary)
    {Map.put(request, :pipeline_result, summary), applied}
  end

  defp no_upstream_error(pipeline) do
    pivot = pivot(pipeline)

    error =
      Error.new(
        "no_upstream",
        "the Upstream step calls the site's upstream, and the site has none",
        step_id: pivot.id,
        pipeline_id: pipeline_id(pipeline)
      )

    Logger.error(
      "Pipeline #{inspect(Map.get(pipeline, :name))} (#{pipeline_id(pipeline)}) step " <>
        "#{inspect(pivot.id)}: #{error.message} (no_upstream)"
    )

    error
  end

  @doc """
  Whether a prepared pipeline's flow has no pivot and makes its response
  on the request head: none of its steps runs in the request body phase.
  """
  @spec answers_on_head?(map()) :: boolean()
  def answers_on_head?(pipeline), do: pivotless?(pipeline) and not request_body_side?(pipeline)

  # Whether a step of the pipeline's request side runs in the request body
  # phase: an Implementation of own steps whose steps read the body makes its
  # response there.
  defp request_body_side?(pipeline) do
    needs = needs_context(pipeline)
    Enum.any?(section_steps(pipeline, :request_body), &asks_for?(&1, :request_body, needs))
  end

  @doc """
  The answer an Implementation of own steps made (`t:building/0`): `{:ok, stop}`
  with the status its steps wrote (200 when none), their headers and
  body; `{:error, error}` with `no_response` when they wrote nothing, or
  `invalid_result` when what they wrote is no answer (`check_answer/1`);
  `:would_write` on a dry run, when nothing was written but a step would
  have (`would_write?`): what it would write is not known, so no answer
  and no failure can be told, and a preview goes on with the recording.
  """
  @spec building_answer(building() | nil, map()) ::
          {:ok, map()} | {:error, Error.t()} | :would_write
  def building_answer(%{written?: true} = building, pipeline) do
    answer = %{
      status: building.status || 200,
      headers: building.headers,
      body: building_body(building.body),
      content_type: header_value(building.headers, "content-type")
    }

    case check_answer(answer) do
      {:ok, answer} ->
        answer = %{
          answer
          | headers: WireSecrets.unstamp_term(answer.headers),
            body: WireSecrets.unstamp(answer.body)
        }

        {:ok,
         %{
           status: :respond,
           answer: answer,
           error: nil,
           pipeline_id: pipeline_id(pipeline),
           step_id: building.step_id,
           handled_by: nil,
           own: true
         }}

      {:error, reason} ->
        Logger.error(
          "Pipeline #{inspect(Map.get(pipeline, :name))} (#{pipeline_id(pipeline)}) made a " <>
            "response that is no answer: #{reason}"
        )

        {:error,
         Error.new(
           "invalid_result",
           "the response the implementation made is no answer: #{reason}",
           step_id: building.step_id,
           pipeline_id: pipeline_id(pipeline)
         )}
    end
  end

  def building_answer(%{would_write?: true}, _pipeline), do: :would_write

  def building_answer(_none, pipeline) do
    no_response(pipeline)
  end

  defp header_value(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if HeaderUtils.lower?(to_string(key), name), do: header_text(value)
    end)
  end

  defp header_text([value | _]), do: to_string(value)
  defp header_text(value), do: to_string(value)

  defp building_body(nil), do: <<>>
  defp building_body(body) when is_binary(body), do: body
  defp building_body(body), do: Body.read(body)

  defp no_response(pipeline) do
    Logger.warning(
      "Pipeline #{inspect(Map.get(pipeline, :name))} (#{pipeline_id(pipeline)}): its implementation " <>
        "steps made no response (no_response)"
    )

    {:error,
     Error.new(
       "no_response",
       "the implementation has no Continue or Upstream and its steps made no response",
       pipeline_id: pipeline_id(pipeline)
     )}
  end

  # On error's outcomes go to the pipelines that ran it, each its own.
  defp record_handler(applied, %{outcomes_by_handler: []}), do: applied

  defp record_handler(applied, %{outcomes_by_handler: by_handler}) do
    Enum.map(applied, fn pipeline ->
      case List.keyfind(by_handler, pipeline_id(pipeline), 0) do
        {_id, outcomes} -> Map.update(pipeline, :step_outcomes, outcomes, &(&1 ++ outcomes))
        nil -> pipeline
      end
    end)
  end

  # ── the response phase ─────────────────────────────────────────────────

  @doc """
  Runs the response phase of the applied pipelines, in order, on the
  response head: each one's On send section. An answer ends the phase
  (`:respond`, the answer replaces the response); an uncaught failure goes
  to On error (`handle_error/5`) and ends it as an answer or an error.

  Returns a `Runner.Result`: `message` is the response, `exchange` the
  exchange with the variables, the response head and, when the phase
  ended the exchange's steps, `stop`; `outcomes` are per pipeline, in the
  pipelines' order (`[[outcome]]`).
  """
  @spec run_response([pipeline()], map(), exchange()) :: Result.t()
  def run_response(pipelines, response, exchange \\ nil) do
    exchange = fresh_phase(exchange)

    pipelines
    |> run_phase(:response, exchange, fn frame ->
      Map.put(frame, :msg, index_header_names(response))
    end)
    |> closing_fills()
  end

  # A phase whose walk stopped leaves no later phase for a fill to end in.
  defp closing_fills(%Result{status: :cont} = result), do: result

  defp closing_fills(%Result{} = result) do
    close_open_fills(result.exchange)
    abandon_response_fills(result.exchange)
    result
  end

  @doc """
  Runs one body phase over the applied pipelines' sections for that side,
  on the decoded body. `content_type` is the `Content-Type` of the message
  the body belongs to; each step's context carries it as `:content_type`
  and a step may set a new one (`check_content_type/1`): the last one set
  wins. Returns a `Runner.Result` with `body`, `content_type` and the
  exchange (after the request body phase it holds the request body when
  `keep_request_body?/1`); `outcomes` per pipeline as in `run_response/3`.

  `unheld: reason` runs the phase for a body the codec could not hold
  (`reason` says why: body transformations off, over the cap, a coding it
  cannot decode). A step that does not need the body to be checked is
  recorded as skipped with the reason, as before; a step whose plugin says
  the body is required (`body_required: true`, Validate) runs with an empty
  body and `:unheld` in its context, and fails, so the error handling
  (its policy, a try, On error) decides what the client gets. A step that
  answers or fails wherever the walk reaches it (`any_phase: true`: Respond,
  Fail) runs too: placed in the body phase because a body step comes before
  it, it would otherwise never run when there is no body to hold.

  `absent: true` with `unheld:` says the message has no body at all (a
  request without one; `bodiless: true` implies it), not one the codec
  could not hold: a step that requires the body gets `body_absent?: true`
  beside `:unheld` in its context, so it can tell a missing body from one
  it was not given.

  `bodiless: true` with `unheld:` runs the phase for a message that has no
  body by the protocol (a 204, a 304, the response to a HEAD): only the
  any-phase steps, and a required-body step with `runs_bodiless: true`,
  run, since there is no body for a step that requires one
  to check.

  `refused: %{type:, message:, status:, retry_after_ms:, pipelines: ids}`
  with `unheld:` runs
  the phase for a body the codec could not hold, in pipelines that refuse
  that (`over_limit` not `"bypass"`, `Streaming.BodyRewrite.unheld/5`): in
  each pipeline whose id is in `ids`, every step that holds the body
  (`holds_body?/2`) fails with that error (`body_too_large`, 413 or 502,
  for a size; `body_unavailable`, 502, for any other reason, or 503 with
  `Retry-After` for a request refused because a budget is full), so its
  policy, a try or On error decides what the client gets; the other steps,
  and every other pipeline, run as for `unheld:`.

  `number: %{bytes:, reason:, type:, message:, status:}` is the exchange's
  number when the codec held the body past it (a hold raised for a
  pipeline whose body steps all take handles, `handles_only?/2`): in every
  other pipeline a body over `bytes` is one the codec did not hold, so
  under `"refuse"` the first step that holds it fails with the refusal
  (`type`, `message`, `status`) and under `"bypass"` its body steps are
  skipped for `reason`, as for `unheld:` and `refused:`.

  `cap: bytes` bounds the body each step leaves, as the hold bounds the
  body read: in a pipeline that refuses (`refuses_unheld?/1`) a step that
  leaves a larger body fails `body_too_large`.

  `spool: opts` (`Proxy.BodySpool.open/1` options, the hold's
  `hold.spool`, `Streaming.BodyRewrite.run_opts/2`) writes a body a step
  leaves in memory over the spool threshold out to a file of the runner's
  own (`settle_body/3`), so it is not held for the steps after. A file
  the runner made and the result does not carry is released when the
  phase ends; the result's is the caller's, as a decoded spool is.

  `body` is a binary or a `Plugin.Body` handle, and the result's `body`
  (and the request body kept for the response) comes back in the form
  given. A file-backed body is read in the step's own process, never in
  the caller's (`invoke/4`), and comes back as the same handle when no
  step changed it. A step whose plugin says `body_handles: true` gets its
  body and its view's bodies as `Plugin.Body` handles, never read; one
  whose plugin says `own_body_handle: true` gets its own body so, and the
  rest of its view read.

  `spool: opts` (`Proxy.BodySpool.open/1` options, the hold's
  `hold.spool`, `Streaming.BodyRewrite.run_opts/2`) reaches the steps as
  their context's `body_spool`, for a step that writes the body it leaves
  to a file of its own (`Plugin.Host.open_body_spool/2`, the Script step
  run per record). Such a file that the result does not carry, as its
  body or as the request body kept for the response, is released when the
  phase ends; the result's is the caller's, as a decoded spool is.
  """
  @spec run_body(
          [pipeline()],
          :request_body | :response_body,
          binary() | Body.t(),
          String.t() | nil,
          exchange() | nil,
          keyword()
        ) ::
          Result.t()
  def run_body(pipelines, phase, body, content_type \\ nil, exchange \\ nil, opts \\ [])
      when phase in [:request_body, :response_body] do
    previous = Process.put(@made_key, [])

    try do
      result = run_body_phase(pipelines, phase, body, content_type, exchange, opts)
      release_made([result.body, Map.get(result.exchange, :request_body)])
      result
    after
      # Raised: every file the phase made goes, since nothing carries one.
      release_made([])
      if previous, do: Process.put(@made_key, previous), else: Process.delete(@made_key)
    end
  end

  defp run_body_phase(pipelines, phase, body, content_type, exchange, opts) do
    exchange =
      exchange
      |> fresh_phase()
      |> Map.update(:json_index, %{phase => json_index(pipelines, phase)}, fn index ->
        Map.put(index, phase, json_index(pipelines, phase))
      end)

    unheld = Keyword.get(opts, :unheld)
    bodiless? = Keyword.get(opts, :bodiless, false) == true
    # A message without a body by the protocol has none at all.
    absent? = bodiless? or Keyword.get(opts, :absent, false) == true
    refused = Keyword.get(opts, :refused)
    cap = Keyword.get(opts, :cap)
    number = Keyword.get(opts, :number)
    spool = Keyword.get(opts, :spool)

    result =
      run_phase(pipelines, phase, exchange, fn frame ->
        Map.merge(frame, %{
          body: Body.wrap(body),
          content_type: content_type,
          # The type the phase began with, which the message's head says
          # (`with_phase_type/2`).
          arrived_type: content_type,
          unheld: unheld,
          bodiless?: bodiless?,
          absent?: absent?,
          refused: refused,
          cap: cap,
          number: number,
          spool: spool
        })
      end)

    result = closing_fills(%{result | body: result.body |> client_body(phase) |> in_form(body)})

    # A request body over the exchange's number is not kept: the response
    # steps that read it are in a pipeline it is over for, as an unheld
    # body is not kept. A body's JSON document goes with it: the response
    # body is never kept past its phase, and a request body not kept leaves
    # no reader for one.
    exchange =
      cond do
        phase == :response_body ->
          result.exchange |> note_body_index() |> drop_json_doc(:response_body)

        keep_request_body?(pipelines) and not over_number?(number, result.body) ->
          %{note_body_index(result.exchange) | request_body: result.body}

        true ->
          result.exchange |> note_body_index() |> drop_json_doc(:request_body)
      end

    %{result | exchange: exchange}
  end

  # A response body goes to the client: a secret reference a step stamped
  # into it goes as the setting writes it, without the exchange's token
  # (`Pipelines.WireSecrets`); the codec sends this body and records it. A
  # body in a file holds no stamp: it is one no step changed, or one
  # `settle_body/3` wrote out, which it does only for bytes without a mark.
  # A request body keeps its stamps, which the upstream write resolves.
  defp client_body({:inline, body}, :response_body), do: {:inline, WireSecrets.unstamp(body)}
  defp client_body(body, :response_body) when is_binary(body), do: WireSecrets.unstamp(body)
  defp client_body(body, _phase), do: body

  # A body phase's result in the form its caller gave the body: a handle
  # for a handle, a binary for a binary (an inline handle then, since only
  # a file handle given comes back as one).
  defp in_form(body, given) when is_binary(given) and is_tuple(body), do: Body.read(body)
  defp in_form(body, _given), do: body

  defp normalize_exchange(nil), do: exchange(nil)
  defp normalize_exchange(exchange), do: Map.merge(exchange(nil), exchange)

  # A phase starts with no stop: the one in the exchange is the last
  # phase's, which the codec has acted on.
  defp fresh_phase(exchange) do
    exchange = normalize_exchange(exchange)

    %{
      exchange
      | stop: nil,
        request:
          Location.with_header_names(
            exchange.request,
            Map.get(exchange, :request_header_names)
          ),
        response:
          Location.with_header_names(
            exchange.response,
            Map.get(exchange, :response_header_names)
          )
    }
  end

  # The exchange's heads leave a phase without their index (`unindexed/1`);
  # the lower-case names it held are kept beside them, so the next phase
  # indexes the heads without lower-casing a name a step wrote again
  # (`fresh_phase/1`).
  defp keep_header_names(exchange, side, head) do
    key = if side == :request, do: :request_header_names, else: :response_header_names

    case Location.header_names(head) do
      names when names in [nil, %{}] -> exchange
      names -> Map.put(exchange, key, names)
    end
  end

  @doc """
  Adds `us` to what the exchange's `phase` cost the door (`t:phase_us/0`).
  A phase run twice (a spy's buffered body after the rewrite) is summed.
  """
  @spec charge_phase(exchange(), :request_body | :response | :response_body, integer()) ::
          exchange()
  def charge_phase(exchange, phase, us)
      when is_map(exchange) and phase in [:request_body, :response, :response_body] and
             is_integer(us) do
    spent =
      Map.get(exchange, :phase_us) || %{request_body: nil, response: nil, response_body: nil}

    Map.put(exchange, :phase_us, Map.update!(spent, phase, &((&1 || 0) + max(us, 0))))
  end

  @typedoc """
  One step's part of a streamed body (`plan_body/4`); `step` names the step
  and its pipeline, for the error a failure records (`t:stream_failure/0`).
  """
  @type stream_filter :: %{
          key: term(),
          module: module(),
          first: iodata(),
          state: term(),
          bytes_in: non_neg_integer(),
          bytes_out: non_neg_integer(),
          time_us: non_neg_integer(),
          reductions: non_neg_integer(),
          client?: boolean(),
          step: map()
        }

  # The key a filter's `{:skip, last, reason}` leaves in its summary.
  @stream_skip :__stream_skip__

  @typedoc """
  A streamed step that could not go on (`stream_start/1`, `stream_chunk/2`,
  `stream_finish/1`): its filter's key and the step's error.
  `stream_failed/2` records it on the plan's outcomes.
  """
  @type stream_failure :: %{key: term(), error: Error.t()}

  @doc """
  Whether the body phase `phase` of `pipelines` can stream, decided on the
  walk the exchange takes (its head, variables and choices, exactly as
  `run_body/6` would walk it): every step that runs in the phase must
  stream (`Alternera.Plugin.streams/2`), and on the request side no
  response step may keep the request body (`keep_request_body?/1`).

  `{:stream, plan}` gives in `plan.filters` the steps' filters in walk
  order (`stream_start/1`, `stream_chunk/2`, `stream_finish/1`), in
  `plan.outcomes` their outcomes (`:streamed`, or `:skipped` for a step
  whose `CallAdapter.stream_init/3` skipped; `stream_outcomes/2` adds what each filter
  reported), in `plan.exchange` the exchange as the walk left it, and in
  `plan.content_type` the `Content-Type` a step set for the message (nil
  when none changed it). `{:hold, reason}` names the first step
  that holds and why: the codec then holds the body and runs `run_body/6`.
  """
  @spec plan_body(
          [pipeline()],
          :request_body | :response_body,
          exchange() | nil,
          String.t() | nil
        ) ::
          {:stream,
           %{
             filters: [stream_filter()],
             outcomes: [[outcome()]],
             exchange: exchange(),
             content_type: String.t() | nil
           }}
          | {:hold, String.t()}
  def plan_body(pipelines, phase, exchange, content_type \\ nil)
      when phase in [:request_body, :response_body] do
    cond do
      phase == :request_body and keep_request_body?(pipelines) ->
        {:hold, "a response step reads the request body"}

      phase == :request_body and pipelines != [] and pivotless?(List.last(pipelines)) ->
        {:hold, "the innermost pipeline's implementation makes the response"}

      Enum.any?(pipelines, &waiting_choice?(&1, phase)) ->
        {:hold, "a choice waits for the body"}

      Enum.any?(pipelines, &caching_body?(&1, phase)) ->
        {:hold, "a cache container's steps work on the body"}

      true ->
        plan_stream(pipelines, phase, exchange, content_type)
    end
  end

  # Two passes: the first asks each step the walk reaches whether it
  # streams, calling no plugin, and stops at the first that holds; only a
  # walk that streams throughout is walked again to start the filters
  # (`CallAdapter.stream_init/3`, which calls the plugin's `call/3`), so a step's start never
  # runs for a body that is then held and run again (`run_body/6`).
  defp plan_stream(pipelines, phase, exchange, content_type) do
    case walk_plan(pipelines, phase, exchange, content_type, true) do
      {:hold, reason} -> {:hold, reason}
      {:stream, _probe} -> walk_plan(pipelines, phase, exchange, content_type, false)
    end
  end

  defp walk_plan(pipelines, phase, exchange, content_type, probe?) do
    exchange =
      exchange |> fresh_phase() |> Map.merge(%{stream_plan: [], stream_probe?: probe?})

    result =
      run_phase(pipelines, phase, exchange, fn frame ->
        Map.merge(frame, %{body: nil, content_type: content_type})
      end)

    {plan, exchange} = Map.pop(result.exchange, :stream_plan)
    exchange = Map.delete(exchange, :stream_probe?)

    case {result.status, plan} do
      {_status, {:hold, reason}} ->
        {:hold, reason}

      {:cont, filters} ->
        {:stream,
         %{
           filters: Enum.reverse(filters),
           outcomes: result.outcomes,
           exchange: exchange,
           content_type: if(result.content_type != content_type, do: result.content_type)
         }}

      {status, _filters} ->
        {:hold, "the body phase ended #{status} while planning"}
    end
  end

  @doc """
  Starts the filters: what goes out before the body (each filter's first
  piece, passed through the filters after it), and the filters to feed.
  `{:error, failure}` when a filter cannot go on (`stream_chunk/2`).
  """
  @spec stream_start([stream_filter()]) ::
          {binary(), [stream_filter()]} | {:error, stream_failure()}
  def stream_start(filters) do
    chain(filters, <<>>, [], fn filter, input ->
      # `feed/2`'s `{:error, failure}` is a pair too: matched on the binary.
      with {mid, filter} when is_binary(mid) <- feed(filter, input) do
        out = IO.iodata_to_binary([filter.first, mid])

        filter = %{
          filter
          | first: [],
            bytes_out: filter.bytes_out + byte_size(out) - byte_size(mid)
        }

        {out, filter}
      end
    end)
  end

  # The filters in order, each one's output the next one's input. A filter
  # that cannot go on ends the stream: every filter of the chain is aborted
  # (`stream_abort/2`), the failed one too, since none will finish.
  defp chain([], out, done, _step), do: {out, Enum.reverse(done)}

  defp chain([filter | rest] = left, input, done, step) do
    case step.(filter, input) do
      {:error, _failure} = error ->
        stream_abort(Enum.reverse(done, left), "failed")
        error

      {out, filter} ->
        chain(rest, out, [filter | done], step)
    end
  end

  @doc """
  One piece of the body through every filter in order: what goes out, and
  the filters; `{:error, failure}` when a filter cannot go on
  (`t:stream_failure/0`: its step fails with the error the filter gave,
  logged as a held step's failure is). The codec then ends the body where
  it is, since what went out cannot be taken back, and records the
  failure (`stream_failed/2`).
  """
  @spec stream_chunk([stream_filter()], binary()) ::
          {binary(), [stream_filter()]} | {:error, stream_failure()}
  def stream_chunk(filters, chunk), do: chain(filters, chunk, [], &feed/2)

  @doc """
  Finishes the filters: what goes out after the body (each filter's last
  piece, passed through the filters after it), and each filter's summary
  with the bytes it took and gave and `time_us`, the time spent in its
  plugin (`CallAdapter.stream_init/3`, every `stream_chunk/2` and `stream_finish/1`;
  waiting for the body is not counted), and `reductions`, the same calls'
  reductions (`Plugin.Provisional.Reductions`), by its key (`stream_outcomes/2`).
  `{:error, failure}` when a filter cannot finish (a body that ended early).
  """
  @spec stream_finish([stream_filter()]) ::
          {binary(), %{term() => map()}} | {:error, stream_failure()}
  def stream_finish(filters), do: finish_chain(filters, <<>>, [])

  # The filters finished in order. One that cannot finish ends the stream:
  # it and the filters after it, which never got to their finish, are
  # aborted (`stream_abort/2`); the ones before it finished.
  defp finish_chain([], out, summaries), do: {out, Map.new(summaries)}

  defp finish_chain([filter | rest] = left, input, summaries) do
    with {mid, filter} when is_binary(mid) <- feed(filter, input),
         {:ok, last, summary, finish} <- finish_filter(filter) do
      last = filter |> client_piece(last) |> IO.iodata_to_binary()

      summary =
        Map.merge(summary, %{
          bytes_in: filter.bytes_in,
          bytes_out: filter.bytes_out + byte_size(last),
          time_us: filter.time_us + finish.us,
          reductions: filter.reductions + finish.reductions
        })

      finish_chain(rest, mid <> last, [{filter.key, summary} | summaries])
    else
      {:error, _failure} = error ->
        stream_abort(left, "failed")
        error
    end
  end

  @doc """
  Ends `filters` that will not finish, for `reason` (a filter that failed,
  a client gone, an upstream that broke off): each streaming step's
  `stream_abort/2` (`Plugin.CallAdapter`, the filter's optional `abort/2`),
  so a filter frees what it holds. The doors call it for a stream they drop before
  `stream_finish/1`; `stream_start/1`, `stream_chunk/2` and
  `stream_finish/1` call it themselves for a filter that fails. Nothing
  depends on it: an abort that raises is logged and the next one runs.
  """
  @spec stream_abort([stream_filter()], String.t()) :: :ok
  def stream_abort(filters, reason) when is_list(filters) do
    Enum.each(filters, fn %{module: module, state: state} = filter ->
      try do
        CallAdapter.stream_abort(reason, state)
      catch
        kind, error ->
          Logger.error(
            "Pipeline step #{inspect(filter.step.step_id)} (#{inspect(module)}) raised in " <>
              "stream_abort/2: #{Exception.format_banner(kind, error, __STACKTRACE__)}"
          )
      end
    end)
  end

  @doc "The outcomes of `plan_body/4` with each streamed step's summary from `stream_finish/1`."
  @spec stream_outcomes(term(), %{term() => map()}) :: term()
  def stream_outcomes(outcomes, summaries) when is_list(outcomes),
    do: Enum.map(outcomes, &stream_outcomes(&1, summaries))

  # A streamed step's time and reductions are its filter's (`CallAdapter.stream_init/3`,
  # every chunk and `stream_finish/1`), which replace what it took to plan.
  # The reductions go on the outcome, not into the plugin's summary.
  def stream_outcomes(%{stream_key: key} = outcome, summaries) do
    summary = Map.get(summaries, key, %{})

    outcome
    |> Map.delete(:stream_key)
    |> streamed_outcome(summary)
    |> put_time(Map.get(summary, :time_us))
    |> put_reductions(Map.get(summary, :reductions))
  end

  def stream_outcomes(%{steps: steps} = outcome, summaries) when is_list(steps),
    do: %{outcome | steps: stream_outcomes(steps, summaries)}

  def stream_outcomes(outcome, _summaries), do: outcome

  # A skip at the finish keeps what the start wrote, its content type,
  # as the held walk does.
  defp streamed_outcome(outcome, %{@stream_skip => reason}) do
    kept = Map.take(outcome.summary, [:content_type])
    %{outcome | outcome: :skipped, summary: Map.put(kept, :reason, reason)}
  end

  defp streamed_outcome(outcome, summary),
    do: Map.update!(outcome, :summary, &Map.merge(&1, Map.delete(summary, :reductions)))

  @doc """
  The outcomes of `plan_body/4` for a body whose filter failed
  (`t:stream_failure/0`), and the stop to record: the failed step's outcome
  is `:failed` with its error and `error_type`, as a held step's is; the
  steps that streamed alongside it stay `:streamed`, without a summary,
  since none finished. The stop (`stop/1`'s shape) puts the error on the
  executions (`Proxy.Streaming.LocalAnswer.put_recording/2`). Nothing runs
  after it, neither On error nor a step's `continue` policy: the body went
  out in part and cannot be taken back.
  """
  @spec stream_failed(term(), stream_failure()) :: {term(), map()}
  def stream_failed(outcomes, %{key: key, error: %Error{} = error}) do
    stop = %{
      status: :error,
      answer: nil,
      error: error,
      pipeline_id: error.pipeline_id,
      step_id: error.step_id,
      handled_by: nil
    }

    {failed_outcomes(outcomes, key, error), stop}
  end

  defp failed_outcomes(outcomes, key, error) when is_list(outcomes),
    do: Enum.map(outcomes, &failed_outcomes(&1, key, error))

  defp failed_outcomes(%{stream_key: key} = outcome, key, error) do
    outcome
    |> Map.delete(:stream_key)
    |> Map.merge(%{outcome: :failed, error: error.message, error_type: error.type})
  end

  defp failed_outcomes(%{stream_key: _other} = outcome, _key, _error),
    do: Map.delete(outcome, :stream_key)

  defp failed_outcomes(%{steps: steps} = outcome, key, error) when is_list(steps),
    do: %{outcome | steps: failed_outcomes(steps, key, error)}

  defp failed_outcomes(outcome, _key, _error), do: outcome

  @doc """
  Whether a stream failure is the body's rather than the step's: the
  filter met bytes it cannot read (`malformed_body`), which the side that
  sent them is to blame for. Any other failure is the pipeline's.
  """
  @spec stream_body_failure?(stream_failure()) :: boolean()
  def stream_body_failure?(%{error: %Error{type: "malformed_body"}}), do: true
  def stream_body_failure?(_failure), do: false

  defp feed(filter, <<>>), do: {<<>>, filter}

  defp feed(filter, input) do
    {us, {reductions, result}} =
      :timer.tc(fn ->
        Reductions.measure(fn ->
          guarded(fn -> CallAdapter.stream_chunk(input, filter.state) end)
        end)
      end)

    case result do
      {:ok, out, state} when is_binary(out) or is_list(out) ->
        out = IO.iodata_to_binary(out)

        {out,
         %{
           filter
           | state: state,
             bytes_in: filter.bytes_in + byte_size(input),
             bytes_out: filter.bytes_out + byte_size(out),
             time_us: filter.time_us + us,
             reductions: filter.reductions + reductions
         }}

      other ->
        {:error, off_contract(filter, "chunk/2", other)}
    end
  end

  defp finish_filter(filter) do
    {us, {reductions, result}} =
      :timer.tc(fn ->
        Reductions.measure(fn -> guarded(fn -> CallAdapter.stream_finish(filter.state) end) end)
      end)

    case result do
      {:ok, last, summary} when (is_binary(last) or is_list(last)) and is_map(summary) ->
        {:ok, last, summary, %{us: us, reductions: reductions}}

      # The filter took no part: the body went on as it came, and the step
      # is recorded as skipped (`stream_outcomes/2`), as it would be held.
      {:skip, last, reason} when is_binary(last) or is_list(last) ->
        {:ok, last, %{@stream_skip => reason}, %{us: us, reductions: reductions}}

      other ->
        {:error, off_contract(filter, "finish/1", other)}
    end
  end

  # A filter's call runs in the connection's process (the codec feeds it
  # inline), so what it raises, throws or exits with is caught here and
  # fails its step, as a held step's crash does; it never takes the
  # connection down.
  defp guarded(fun) do
    fun.()
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  # What a filter gave that is not a chunk or a finish: an error of the
  # contract's shape fails the step with it; a crash fails it `crashed`
  # (logged with its stack trace); anything else is an `invalid_result`.
  defp off_contract(filter, _callback, {:error, type, message})
       when (is_binary(type) or is_atom(type)) and is_binary(message),
       do: stream_failure(filter, type, message)

  defp off_contract(filter, callback, {:raised, kind, reason, stacktrace}) do
    step = filter.step

    Logger.error(
      "Pipeline #{inspect(step.pipeline_name)} (#{step.pipeline_id}) step " <>
        "#{Prepare.label(step.path, step.step_id, step.plugin)} crashed in its body " <>
        "filter's #{callback} for exchange #{step.exchange_id || "unknown"}:\n" <>
        Exception.format(kind, reason, stacktrace),
      exch_id: step.exchange_id,
      trace_id: Map.get(step, :trace_id)
    )

    stream_failure(filter, "crashed", caught_message(kind, reason, stacktrace))
  end

  # The message names what came back by its shape only: a filter's answer
  # may hold body bytes, which an error must not carry.
  defp off_contract(filter, callback, other) do
    stream_failure(
      filter,
      "invalid_result",
      "a body filter's #{callback} answers {:ok, …}, {:skip, …} or {:error, type, message}, " <>
        "not #{shape(other)}"
    )
  end

  defp shape(term) when is_tuple(term) and tuple_size(term) > 0 do
    case elem(term, 0) do
      tag when is_atom(tag) -> "a #{tuple_size(term)}-tuple tagged #{inspect(tag)}"
      _other -> "a #{tuple_size(term)}-tuple"
    end
  end

  defp shape(term) when is_atom(term), do: inspect(term)
  defp shape(term) when is_list(term), do: "a list"
  defp shape(term) when is_map(term), do: "a map"
  defp shape(term) when is_binary(term), do: "a string"
  defp shape(_term), do: "a value of another kind"

  # A filter that cannot go on fails its step: the error is logged and
  # emitted as a held step's is (`log_failure/2`), and carries the step's
  # filter key for `stream_failed/2`.
  defp stream_failure(filter, type, message) do
    step = filter.step
    type = to_string(type)

    # A type that is no slug is `failed`; the message keeps the one given.
    {type, message} =
      if Error.valid_type?(type),
        do: {type, to_string(message)},
        else: {"failed", "#{inspect(type)}: #{message}"}

    error =
      Error.new(type, message,
        step_id: step.step_id,
        pipeline_id: step.pipeline_id
      )

    log_failure(step, error)
    %{key: filter.key, error: error}
  end

  # The request body phase runs over the applied pipelines in cascade
  # order, sharing the exchange; the response phases unwind them
  # (`run_response_phase/4`).
  defp run_phase(pipelines, phase, exchange, init) when phase in [:response, :response_body],
    do: run_response_phase(pipelines, phase, exchange, init)

  defp run_phase(pipelines, :request_body = phase, exchange, init) do
    start = %{
      msg: nil,
      body: nil,
      content_type: nil,
      ex: exchange,
      outcomes: [],
      status: :cont,
      value: nil,
      failing: nil
    }

    start = init.(start)

    {acc, _done} =
      pipelines
      |> Enum.with_index()
      |> Enum.reduce({Map.put(start, :per, []), false}, fn
        {_pipeline, _index}, {acc, true} ->
          {%{acc | per: [[] | acc.per]}, true}

        # It answered on the head; `request_body_tail/2` answers with it.
        {%{result: %{status: :respond}}, _index}, {acc, false} ->
          {%{acc | per: [[] | acc.per]}, true}

        {pipeline, index}, {acc, false} ->
          frame =
            pipeline
            |> new_frame(phase, :flow, acc.ex)
            |> Map.merge(%{msg: acc.msg, body: acc.body, content_type: acc.content_type})
            |> Map.merge(
              Map.take(acc, [
                :unheld,
                :bodiless?,
                :absent?,
                :refused,
                :cap,
                :number,
                :spool,
                :arrived_type
              ])
            )
            |> enter_vars()

          {status, value, frame} = walk(section_nodes(pipeline, phase), frame)

          acc = %{
            acc
            | msg: frame.msg,
              body: frame.body,
              content_type: frame.content_type,
              ex: frame.ex,
              per: [Enum.reverse(frame.outcomes) | acc.per],
              status: status,
              value: value,
              failing: if(status != :cont, do: index)
          }

          {acc, status != :cont}
      end)

    per = Enum.reverse(acc.per)
    per = per ++ List.duplicate([], length(pipelines) - length(per))
    acc = %{acc | per: per} |> request_body_tail(pipelines)

    result = %Result{
      status: acc.status,
      header_names: header_names_of(acc.msg),
      message: unindexed(acc.msg),
      body: acc.body,
      content_type: acc.content_type,
      outcomes: acc.per,
      exchange:
        %{
          acc.ex
          | request: unindexed(acc.ex.request),
            response: unindexed(acc.ex.response)
        }
        |> keep_header_names(:request, acc.ex.request)
        |> keep_header_names(:response, acc.ex.response)
    }

    case acc.status do
      :cont ->
        result

      :respond ->
        summary =
          Map.get(acc, :summary) ||
            phase_summary(:respond, acc.value, nil, Enum.at(pipelines, acc.failing), result)

        result = %{result | answer: acc.value}

        exchange = %{
          result.exchange
          | answered_at: summary.pipeline_id,
            answered_own: answered_own?(summary),
            answered_below: answered_below(summary),
            answered_by: answered_by(summary)
        }

        stop(%{result | exchange: exchange}, summary)

      :error ->
        candidates = pipelines |> Enum.take(acc.failing + 1) |> Enum.reverse()

        body_opts =
          acc
          |> Map.take([:unheld, :bodiless?, :absent?, :refused, :cap, :number, :spool])
          |> Map.put(:failing_type, acc.content_type)

        handled = handle_error(candidates, acc.value, phase, acc.body, acc.ex, body_opts)

        result = %{
          result
          | outcomes: add_handler_outcomes(acc.per, pipelines, handled),
            exchange: note_on_error_vars(result.exchange, handled)
        }

        case handled.summary do
          %{status: :respond, answer: answer} = summary ->
            result = %{result | status: :respond, answer: answer, error: acc.value}

            exchange = %{
              result.exchange
              | answered_at: summary.handled_by,
                answered_own: false,
                answered_below: nil,
                answered_by: nil
            }

            stop(%{result | exchange: exchange}, summary)

          summary ->
            {request, failing} = phase_heads(phase, acc.msg, acc.ex)
            summary = with_fail_closed_type(summary, request, failing, acc.content_type)
            stop(%{result | error: acc.value}, summary)
        end
    end
  end

  # The end of the request side when its innermost pipeline has no pivot
  # and a step of a request side read the body: the response its steps
  # made answers, or the flow fails `no_response` (`finish_cascade/2`
  # decides it on the head otherwise). One whose request side answered on
  # the head, held for an outer pipeline's body steps, answers now.
  defp request_body_tail(%{status: :cont} = acc, pipelines) do
    last = List.last(pipelines)

    case last do
      %{result: %{status: :respond, answer: answer} = summary} ->
        %{acc | status: :respond, value: answer, failing: length(pipelines) - 1}
        |> Map.put(:summary, summary)

      _other ->
        built_answer(acc, last, pipelines)
    end
  end

  defp request_body_tail(acc, _pipelines), do: acc

  defp built_answer(acc, last, pipelines) do
    if last && pivotless?(last) do
      index = length(pipelines) - 1

      case building_answer(acc.ex.building, last) do
        {:ok, summary} ->
          %{acc | status: :respond, value: summary.answer, failing: index}
          |> Map.put(:summary, summary)

        {:error, error} ->
          %{acc | status: :error, value: error, failing: index}

        :would_write ->
          acc
      end
    else
      acc
    end
  end

  # ── the response sides ─────────────────────────────────────────────────

  # The response phases unwind the applied pipelines: each one's response
  # side (the steps below its pivot) runs inner to outer, so a pipeline's
  # response steps run after those of every pipeline inside it.
  #
  #   * After an inner answer the outer response sides run on the answer
  #     (in the head phase on its status and headers, then their body steps
  #     on its body, `body_on_answer/2`).
  #   * After an inner failure the error surfaces at the next outer pivot:
  #     the first pipeline outward whose pivot stands alone in a Try with a
  #     catch that matches runs that catch as the start of its response
  #     side, with the error readable; an answer from it, or the response as
  #     it stands when the catch goes on, feeds the steps below the Try and
  #     the pipelines further out. A catch's own failure goes on outward,
  #     the error it handled as its `cause`.
  #   * What no catch takes goes to On error from the failing pipeline
  #     outward (`handle_error/5`); an answer gets the response sides of the
  #     pipelines outside its handler; none, and the exchange fails closed.
  #
  # Only the pipelines outside `answered_at` run, when the request side
  # answered. `Result.outcomes` stays one list per pipeline in cascade order.
  defp run_response_phase(pipelines, phase, exchange, init) do
    start = init.(%{msg: nil, body: nil, content_type: nil, ex: exchange})
    indexed = Enum.with_index(pipelines)

    st = %{
      phase: phase,
      msg: start.msg,
      body: start.body,
      content_type: start.content_type,
      ex: start.ex,
      opts:
        Map.take(start, [
          :unheld,
          :bodiless?,
          :absent?,
          :refused,
          :cap,
          :number,
          :spool,
          :arrived_type
        ]),
      per: %{},
      status: :cont,
      answer: nil,
      summary: nil,
      error: nil,
      boundary: nil,
      endpoint: endpoint(indexed, exchange)
    }

    st =
      indexed
      |> Enum.take(answered_cut(indexed, exchange))
      |> Enum.reverse()
      |> unwind(st)
      |> finalize()
      |> body_on_answer(indexed)

    per = Enum.map(indexed, fn {_pipeline, index} -> Enum.reverse(Map.get(st.per, index, [])) end)
    exchange = if phase == :response, do: %{st.ex | response: st.msg}, else: st.ex

    exchange =
      %{
        exchange
        | request: unindexed(exchange.request),
          response: unindexed(exchange.response)
      }
      |> keep_header_names(:request, exchange.request)
      |> keep_header_names(:response, exchange.response)

    result = %Result{
      status: st.status,
      header_names: header_names_of(st.msg),
      message: unindexed(st.msg),
      body: st.body,
      content_type: st.content_type,
      outcomes: per,
      exchange: exchange
    }

    case st.status do
      :cont ->
        result

      :respond ->
        stop(%{result | answer: st.answer, error: st.error}, st.summary)

      :error ->
        {request, failing} = phase_heads(phase, st.msg, exchange)
        summary = with_fail_closed_type(st.summary, request, failing, st.content_type)
        stop(%{result | error: st.error}, summary)
    end
  end

  # How many pipelines, from the outermost, run their response side: those
  # outside the one whose answer the request side gave.
  defp answered_cut(indexed, %{answered_at: id} = exchange) when is_binary(id) do
    case Enum.find(indexed, fn {pipeline, _index} -> pipeline_id(pipeline) == id end) do
      {_pipeline, index} ->
        if Map.get(exchange, :answered_own) == true, do: index + 1, else: index

      nil ->
        length(indexed)
    end
  end

  defp answered_cut(indexed, _exchange), do: length(indexed)

  # `items` are `{pipeline, index}`, inner to outer.
  defp unwind(_items, %{status: :error} = st), do: st
  defp unwind([], st), do: st

  defp unwind([{pipeline, index} | rest] = items, st) do
    st = record_pivot(st, pipeline, index)

    case check_inner(st, pipeline, index) do
      {:ok, st} ->
        {status, value, frame} = walk_side(pipeline, st)
        st = absorb(st, index, frame)
        go_on(rest, st, status, value, {pipeline, index}, frame, nil)

      # The wrapper's Continue failed: a catch around it, else On error from
      # the wrapper outward, before its response side runs.
      {:error, error} ->
        surface(items, st, error, [])
    end
  end

  # The endpoint that made the response (spec 059 FR-025): the pipeline
  # whose own Implementation answered on the request side, or the
  # innermost one when its Upstream answered. Nil for an answer from a
  # step before a pivot or from On error, and for the site's upstream or
  # the proxy's own answer behind a Continue.
  defp endpoint(indexed, %{answered_at: id} = exchange) when is_binary(id) do
    if Map.get(exchange, :answered_own) == true,
      do: Enum.find(indexed, fn {pipeline, _index} -> pipeline_id(pipeline) == id end)
  end

  defp endpoint(indexed, _exchange) do
    case List.last(indexed) do
      {pipeline, _index} = last -> if match?(%{kind: :upstream}, pivot(pipeline)), do: last
      nil -> nil
    end
  end

  # When the response comes back through a wrapper's Continue from an
  # endpoint inside it that fills any of the wrapper's inner parameters,
  # each is held to its declaration (`Declarations.check_inner/4`) in
  # the response head phase, before the wrapper's response side runs: a
  # required one missing or a value that does not convert fails the
  # Continue with `input_error`. An endpoint that fills none of them (a
  # catch-all) is not checked (Q9). The wrapper reads them as `input`
  # (`call_input/1`).
  defp check_inner(%{phase: :response, endpoint: {endpoint, at}} = st, pipeline, index)
       when at > index do
    wrapper = inner_parameters(pipeline)

    if wrapper != [] and match?(%{kind: :continue}, pivot(pipeline)) and
         fills_any?(endpoint, wrapper) do
      written = Location.outer_values(%{vars: st.ex.vars}) || %{}
      name = name_of(pipeline)

      case Declarations.check_inner(wrapper, written, name, name_of(endpoint)) do
        :ok ->
          {:ok, st}

        {:error, message} ->
          Logger.warning("Pipeline #{name}: #{message}")
          {:error, continue_error(pipeline, message)}
      end
    else
      {:ok, st}
    end
  end

  defp check_inner(st, _pipeline, _index), do: {:ok, st}

  defp name_of(pipeline), do: Map.get(pipeline, :name) || pipeline_id(pipeline)

  defp fills_any?(endpoint, wrapper) do
    fills = Map.get(endpoint, :outer_fills) || []
    Enum.any?(Declarations.names(wrapper), &(&1 in fills))
  end

  defp inner_parameters(pipeline), do: Nesting.inner_parameters(pipeline)

  defp continue_error(pipeline, message) do
    pivot = pivot(pipeline) || %{}

    Error.new("input_error", message,
      step_id: Map.get(pivot, :id),
      pipeline_id: pipeline_id(pipeline),
      step: %{
        "id" => Map.get(pivot, :id),
        "plugin" => "continue",
        "description" => nil,
        "pipeline_id" => pipeline_id(pipeline),
        "pipeline_name" => Map.get(pipeline, :name)
      }
    )
  end

  defp go_on(rest, st, :cont, _value, _item, _frame, _error), do: unwind(rest, st)

  defp go_on(rest, st, :respond, answer, {pipeline, index}, frame, error),
    do: unwind(rest, carry(st, answer, step_summary(pipeline, frame, answer, error), index))

  defp go_on(rest, st, :error, error, item, _frame, _error), do: surface(rest, st, error, [item])

  # A failure looks outward for a pivot in a Try whose catch takes it.
  # `failed` are the `{pipeline, index}` it came from, innermost first: On
  # error starts there when no catch takes it.
  defp surface(rest, st, error, failed) do
    subject = %{
      request: st.ex.request,
      response: st.msg,
      vars: st.ex.vars,
      error: error,
      all_steps: Map.get(st.ex, :steps, %{}),
      ex: st.ex
    }

    case Enum.split_while(rest, fn {pipeline, _index} ->
           matching_catch(pipeline, error, subject) == nil
         end) do
      {_skipped, []} ->
        on_error_outward(rest, st, error, failed)

      {_skipped, [{pipeline, index} = item | after_catch]} ->
        handler = matching_catch(pipeline, error, subject)
        {status, value, frame} = walk_catch(pipeline, handler, error, st)
        st = absorb(st, index, frame)

        case status do
          :error ->
            surface(after_catch, st, with_cause(value, error), [item])

          catch_status ->
            # The catch's answer becomes the message; its pipeline's steps
            # below the Try run on it, or on the response as it stands.
            st =
              if catch_status == :respond,
                do: carry(st, value, step_summary(pipeline, frame, value, error), index + 1),
                else: st

            {status, value, frame} = walk_side(pipeline, st)
            st = absorb(st, index, frame)
            go_on(after_catch, st, status, value, item, frame, error)
        end
    end
  end

  # No catch took it: On error from the failing pipeline outward. An answer
  # gets the response sides of the pipelines outside its handler.
  defp on_error_outward(rest, st, error, failed) do
    items = failed ++ rest
    candidates = Enum.map(items, &elem(&1, 0))
    current = if st.phase == :response, do: st.msg, else: st.body
    body_opts = Map.put(st.opts, :failing_type, st.content_type)
    handled = handle_error(candidates, error, st.phase, current, st.ex, body_opts)
    st = %{st | ex: note_on_error_vars(st.ex, handled)}

    st =
      Enum.reduce(handled.outcomes_by_handler, st, fn {handler_id, outcomes}, acc ->
        case Enum.find(items, fn {pipeline, _index} -> pipeline_id(pipeline) == handler_id end) do
          {_pipeline, index} -> add_outcomes(acc, index, outcomes)
          nil -> acc
        end
      end)

    case handled.summary do
      %{status: :respond, answer: answer, handled_by: handler_id} = summary ->
        {_pipeline, handler_index} =
          Enum.find(items, fn {pipeline, _index} -> pipeline_id(pipeline) == handler_id end)

        outside = Enum.filter(rest, fn {_pipeline, index} -> index < handler_index end)
        unwind(outside, carry(st, answer, summary, handler_index))

      summary ->
        %{st | status: :error, summary: summary, error: error}
    end
  end

  # What the On error handlers left (`handle_error/6`'s `vars`), noted on
  # the exchange as `:on_error_vars` for a caller that shows the variables
  # an exchange ends with (the preview's Values). Nothing the run does reads
  # it: on traffic a handler's variables go no further than the next
  # handler, on either side.
  defp note_on_error_vars(exchange, %{vars: nil}), do: exchange
  defp note_on_error_vars(exchange, %{vars: vars}), do: Map.put(exchange, :on_error_vars, vars)

  # An answer is carried outward: it becomes the message the response
  # sides of the pipelines with an index below `boundary` run on.
  defp carry(st, answer, summary, boundary) do
    %{
      st
      | answer: answer,
        summary: summary,
        error: Map.get(summary, :error) || st.error,
        boundary: boundary,
        msg: answer_head(st.phase, answer, st.msg),
        body: answer_body(st.phase, answer, st.body),
        content_type: answer_type(st.phase, answer, st.content_type)
    }
  end

  defp step_summary(pipeline, frame, answer, error),
    do: %{
      status: :respond,
      answer: answer,
      error: error,
      pipeline_id: pipeline_id(pipeline),
      step_id: answering_step(Enum.reverse(frame.outcomes)),
      handled_by: nil
    }

  # The carried answer, with the head or body the outer steps left it, is
  # the phase's stop.
  defp finalize(%{status: :cont, answer: %{} = answer} = st) do
    answer =
      case st.phase do
        :response ->
          %{
            answer
            | status: Map.get(st.msg, :status) || answer.status,
              headers: header_list(Map.get(st.msg, :headers))
          }

        :response_body ->
          %{
            answer
            | body: st.body |> Body.wrap() |> Body.read(),
              content_type: st.content_type || answer.content_type
          }
      end

    %{st | status: :respond, answer: answer, summary: %{st.summary | answer: answer}}
  end

  defp finalize(st), do: st

  # An answer made in the response head phase: the body steps of the
  # pipelines outside it run on its body too, since the codec sends the
  # answer as it is and runs no body phase after it.
  defp body_on_answer(%{status: :respond, phase: :response, boundary: boundary} = st, indexed)
       when is_integer(boundary) do
    outside =
      indexed
      |> Enum.take(boundary)
      |> Enum.filter(fn {pipeline, _index} -> section_steps(pipeline, :response_body) != [] end)

    if outside == [] do
      st
    else
      answer = st.answer

      body_st =
        %{
          st
          | phase: :response_body,
            body: Body.wrap(answer.body || <<>>),
            content_type: answer.content_type,
            status: :cont,
            boundary: nil,
            ex: %{st.ex | response: %{status: answer.status, headers: Map.new(answer.headers)}}
        }
        |> Map.put(:answer, %{answer | headers: answer.headers})

      body_st = outside |> Enum.reverse() |> unwind(body_st) |> finalize()

      case body_st.status do
        :respond ->
          final = %{body_st.answer | status: answer.status, headers: answer.headers}

          %{st | per: body_st.per, ex: %{body_st.ex | response: st.ex.response}, answer: final}
          |> Map.put(:summary, %{st.summary | answer: final})

        :error ->
          %{st | per: body_st.per, status: :error, summary: body_st.summary, error: body_st.error}

        :cont ->
          st
      end
    end
  end

  defp body_on_answer(st, _indexed), do: st

  defp answer_head(:response, answer, _msg),
    do:
      Location.with_header_names(%{
        status: answer.status,
        headers: Map.new(answer.headers),
        body: <<>>
      })

  defp answer_head(_phase, _answer, msg), do: msg

  defp answer_body(:response_body, answer, _body), do: Body.wrap(answer.body || <<>>)
  defp answer_body(_phase, _answer, body), do: body

  defp answer_type(:response_body, answer, _type), do: Map.get(answer, :content_type)
  defp answer_type(_phase, _answer, type), do: type

  defp header_list(headers) when is_map(headers),
    do: Enum.map(headers, fn {name, value} -> {to_string(name), to_string(value)} end)

  defp header_list(headers) when is_list(headers), do: headers
  defp header_list(_none), do: []

  # A pipeline's response side walked on the unwinding's message.
  # `arrived` is the response head as it reached the pipeline's After, before
  # any of its steps: what a Close reports (`released/3`).
  defp walk_side(pipeline, st) do
    pipeline
    |> new_frame(st.phase, :flow, st.ex)
    |> Map.merge(%{msg: st.msg, body: st.body, content_type: st.content_type, arrived: st.msg})
    |> Map.merge(st.opts)
    |> enter_vars()
    |> then(&walk(side_nodes(pipeline, st), &1))
  end

  # The After of the pipeline whose step skipped to it (`answered_below`):
  # the steps below that Close only.
  defp side_nodes(pipeline, st) do
    nodes = section_nodes(pipeline, st.phase)

    case st.ex do
      %{answered_at: id, answered_below: "after/" <> close} when is_binary(id) ->
        if id == pipeline_id(pipeline),
          do: Enum.filter(nodes, &(after_index(&1) > String.to_integer(close))),
          else: nodes

      _other ->
        nodes
    end
  end

  defp after_index(%{path: "after/" <> rest}) do
    {index, _rest} = Integer.parse(rest)
    index
  end

  defp after_index(_node), do: -1

  # A catch of the Try around the pivot, with the error readable; recorded
  # as the Try's `caught` outcome, as a catch in a walk is.
  defp walk_catch(pipeline, handler, error, st) do
    pivot = pivot(pipeline)
    {request, failing} = handler_heads(st.phase, st.msg, st.ex)
    readable = with_answer(error, request, failing, st.content_type)

    frame =
      pipeline
      |> new_frame(st.phase, :flow, %{st.ex | error: readable})
      |> Map.merge(%{msg: st.msg, body: st.body, content_type: st.content_type, handler?: true})
      |> Map.merge(st.opts)
      |> enter_vars()
      |> record(%{
        id: pivot.try_id,
        path: Map.get(pivot, :try_path),
        section: :flow,
        side: :response,
        phase: st.phase,
        plugin: nil,
        type: :try,
        outcome: :caught,
        summary: %{},
        error: nil,
        caught: %{catch: handler.index, type: error.type}
      })

    {status, value, frame} = walk(handler.steps, frame)
    frame = %{frame | ex: %{frame.ex | error: st.ex.error}, handler?: false}

    case {status, handler.then} do
      {:cont, :propagate} -> {:error, error, frame}
      _other -> {status, value, frame}
    end
  end

  defp matching_catch(pipeline, error, subject) do
    # A catch around the pivot reads its own pipeline's step outputs and
    # the context that pipeline sees.
    steps = subject |> Map.get(:all_steps, %{}) |> Map.get(top_scope_key(pipeline), %{})

    context =
      visible_context(%{ex: subject.ex, pipeline: pipeline, position: pipeline_id(pipeline)})

    subject = subject |> Map.put(:steps, steps) |> Map.put(:context, context)

    pipeline
    |> pivot_catches()
    |> Enum.with_index()
    |> Enum.find_value(fn {handler, index} ->
      if (is_nil(handler.errors) or error.type in handler.errors) and
           Matcher.node_matches?(handler.when, subject),
         do: Map.put(handler, :index, index)
    end)
  end

  # The pivot's outcome, at the start of its pipeline's response head
  # phase: the status of the response that came back up.
  defp record_pivot(%{phase: :response} = st, pipeline, index) do
    st = check_response_fill(st, pipeline, index)

    case pivot(pipeline) do
      # A pivot no stored step stands for (`prepare/2` of the shape before
      # the flow) has no outcome of its own.
      %{id: nil} ->
        st

      %{} = pivot ->
        response = st.msg || %{}

        outputs = %{
          "status" => Map.get(response, :status),
          "headers" => Location.headers(response)
        }

        st = %{st | ex: put_scope_outputs(st.ex, top_scope_key(pipeline), pivot.id, outputs)}

        {outcome, summary} =
          case answered_on_request(st.ex, pipeline) do
            nil -> {:applied, %{status: Map.get(response, :status)}}
            reason -> {:skipped, %{reason: reason}}
          end

        add_outcomes(st, index, [
          %{
            id: pivot.id,
            path: pivot.path,
            section: :flow,
            side: :response,
            phase: :response,
            plugin: Atom.to_string(pivot.kind),
            outcome: outcome,
            summary: summary,
            error: nil,
            outputs: outputs
          }
        ])

      nil ->
        st
    end
  end

  defp record_pivot(st, _pipeline, _index), do: st

  # Why the pivot never ran, or nil: the pipeline's own request side
  # answered (`answered_own`) and its After runs on that answer. A step of
  # Before that skipped to After (`answered_below`): a Response cache hit
  # (`answered_by: "cache"`) says the cache answered, a Throttle or Circuit
  # breaker that Before did; the cache around Upstream that hit
  # (`look_up_response/3`) says the cache answered too. An Implementation
  # of own steps has no pivot.
  # Its outputs still hold the answer, so After reads the same either way.
  defp answered_on_request(%{answered_at: id, answered_own: true} = ex, pipeline)
       when is_binary(id) do
    cond do
      id != pipeline_id(pipeline) -> nil
      Map.get(ex, :answered_by) == "cache" -> "the cache answered"
      is_binary(Map.get(ex, :answered_below)) -> "Before answered"
      true -> "the cache answered"
    end
  end

  defp answered_on_request(_exchange, _pipeline), do: nil

  defp hold_key(pipeline_id, step_id), do: {:hold, pipeline_id, step_id}

  @doc """
  Gives back what every step of the exchange still holds
  (`Plugin.Provisional.Hold`) because its Close did not run, with
  `outcome`: `{:error, type}` for an upstream that failed, `:not_sent` for
  an exchange that ended before its response came back. The entry goes as
  its plugin's `leave/3` is called, so a second call finds nothing; a
  guard pass counts its first report only besides (`Pipelines.Guards`).
  """
  @spec release_holds(map() | nil, Hold.outcome()) :: map() | nil
  def release_holds(%{decisions: decisions} = exchange, outcome) when is_map(decisions) do
    {held, kept} =
      Map.split_with(decisions, &match?({{:hold, _pipeline, _step}, {:hold, _hold}}, &1))

    Enum.each(held, fn {_key, {:hold, hold}} -> release_hold(hold, outcome) end)
    %{exchange | decisions: kept}
  end

  def release_holds(exchange, _outcome), do: exchange

  # Gives `hold` (`held/4`) back to the plugin that took it, once, where
  # the exchange ends: the Close (`released/3`), an upstream failure or
  # the door's last cleanup (`release_holds/2`, `release_unwound_holds/3`).
  # The plugin's summary, for the Close's outcome; a release that raised
  # is logged and adds nothing, since nothing the client gets depends on
  # it.
  @spec release_hold(map(), Hold.outcome()) :: map()
  # At a Close, a hold's plugin may ask to see the response body as it
  # leaves (`{:observe_body, observer, summary}`,
  # `Plugin.CallAdapter`); anywhere else there is no body to see.
  defp closing_hold(hold, outcome, view) do
    case release_hold(hold, outcome, true, view) do
      {:observe_body, observer, writes, summary} -> {summary, observer, writes}
      {:writes, writes, summary} -> {summary, nil, writes}
      summary -> {summary, nil, []}
    end
  end

  # The observer goes to the door with the fills (`response_fills/1`), or,
  # for an answer made on the request side, is fed that answer's body whole
  # (`store_local_fills/2`).
  # An answer made on the request side has no door to open its body: the
  # observer sees that answer's head, as it reached the Close, in place of
  # the door's (`ResponseFill.observe_whole/2`). `once` makes its end
  # happen once, whichever process gets there (`ResponseFill.abandon/2`).
  defp observe_body(frame, _of, nil), do: frame

  defp observe_body(frame, of, {module, state}) do
    local? = is_binary(frame.ex.answered_at)
    observer = %{observer: {module, state}, local?: local?, once: :atomics.new(1, [])}
    observer = if local?, do: Map.put(observer, :head, answer_head(frame.msg)), else: observer
    put_in(frame.ex.decisions[{:observer, frame.position, of}], {:body_observer, observer})
  end

  defp answer_head(%{status: status} = response) do
    headers =
      for {name, value} <- Map.get(response, :headers) || [],
          value <- List.wrap(value),
          do: {to_string(name), to_string(value)}

    %{status: status, headers: headers}
  end

  defp answer_head(_none), do: nil

  # `view`, the exchange at a Close, goes to the plugin's `leave/3` as
  # its inputs (`Plugin.CallAdapter.release/4`); anywhere else it has none.
  defp release_hold(hold, outcome, observe? \\ false, view \\ nil)

  defp release_hold(%{plugin: module, held: held, context: context}, outcome, observe?, view) do
    context = if view, do: Map.put(context, :view, view), else: context

    case CallAdapter.release(module, held, outcome, context) do
      :ok ->
        %{}

      {:ok, %{} = summary} ->
        summary

      {:ok, [], %{} = summary} ->
        summary

      {:ok, [_ | _] = writes, %{} = summary} ->
        if observe?, do: {:writes, writes, summary}, else: unwritten(module, context, summary)

      {:observe_body, observing, %{} = summary} ->
        release_hold_observer(module, context, outcome, observe?, observing, [], summary)

      {:observe_body, observing, writes, %{} = summary} when is_list(writes) ->
        release_hold_observer(module, context, outcome, observe?, observing, writes, summary)

      other ->
        raise ArgumentError, "leave/3 returned #{inspect(other, limit: 5)}"
    end
  catch
    kind, reason ->
      Logger.error(
        "Pipeline #{inspect(held_field(context, :pipeline_name))} " <>
          "(#{held_field(context, :pipeline_id)}) " <>
          "step #{held_field(context, :step)} (#{inspect(module)}) failed to release its hold " <>
          "on #{inspect(outcome, limit: 5)}:\n" <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      %{}
  end

  # A hold's context is the step's map; one that is not (a hold the
  # runner cannot give back) still gets its failure logged.
  defp held_field(%{} = context, key), do: Map.get(context, key)
  defp held_field(_context, _key), do: nil

  defp release_hold_observer(module, context, outcome, observe?, observing, writes, summary) do
    case observing do
      {observer, _state} when is_atom(observer) and observe? ->
        {:observe_body, observing, writes, summary}

      {observer, _state} when is_atom(observer) ->
        Logger.warning(
          "Pipeline step #{Map.get(context, :step)} (#{inspect(module)}) asked to observe " <>
            "a body on #{inspect(outcome, limit: 5)}, which has none"
        )

        if writes == [], do: summary, else: unwritten(module, context, summary)

      other ->
        raise ArgumentError, "leave/3 returned an observer #{inspect(other, limit: 5)}"
    end
  end

  # Writes from a hold given back anywhere but its Close: there is no
  # response to write to.
  defp unwritten(module, context, summary) do
    Logger.warning(
      "Pipeline step #{Map.get(context, :step)} (#{inspect(module)}) returned writes " <>
        "where its hold was given back without a Close; they are dropped"
    )

    summary
  end

  # The holds of the pipelines whose After will not run on the answer a
  # failed request side gave: the On error that answered and those inside
  # it, or every one when none answered (`fail_cascade/3`).
  defp release_unwound_holds(request, applied, summary) do
    ids = Enum.map(applied, &pipeline_id/1)

    cut =
      case Map.get(summary, :handled_by) do
        nil -> 0
        id -> Enum.find_index(ids, &(&1 == id)) || 0
      end

    case Map.get(request, :pipeline_state) do
      %{decisions: decisions} = state ->
        dropped = Enum.drop(ids, cut)

        {held, kept} =
          Map.split_with(decisions, fn
            {{:hold, pipeline, _step}, {:hold, _hold}} -> pipeline in dropped
            _decision -> false
          end)

        Enum.each(held, fn {_key, {:hold, hold}} -> release_hold(hold, :not_sent) end)
        Map.put(request, :pipeline_state, %{state | decisions: kept})

      _none ->
        request
    end
  end

  defp absorb(st, index, frame) do
    %{
      st
      | msg: frame.msg,
        body: frame.body,
        content_type: frame.content_type,
        ex: put_frame_vars(frame.ex, frame)
    }
    |> add_outcomes(index, Enum.reverse(frame.outcomes))
  end

  # `per` holds each pipeline's outcomes newest first.
  defp add_outcomes(st, _index, []), do: st

  defp add_outcomes(st, index, outcomes),
    do: %{
      st
      | per: Map.update(st.per, index, Enum.reverse(outcomes), &(Enum.reverse(outcomes) ++ &1))
    }

  # The error as a handler (On error, a catch) reads it: with the answer the
  # proxy would give for it unanswered, built as the stop's would be
  # (`with_fail_closed_type/4`), so the handler can send it or change it.
  # An upstream failure (`upstream_failure/5`, no step) gets none: its
  # client answer is each codec's own.
  defp with_answer(%Error{step: nil, step_id: nil} = error, _request, _failing, _type),
    do: error

  defp with_answer(%Error{} = error, request, failing, content_type) do
    type = fail_closed_type(request, failing, content_type)
    answer = fail_closed_answer(error, request, type)

    %{
      error
      | answer: %{
          "status" => answer.status,
          "content_type" => answer.content_type,
          "body" => answer.body
        }
    }
  end

  # The request and the head of the message that failed, for a handler of
  # `phase`: `current` is the message in a head phase (`put_current/3`).
  defp handler_heads(:request, current, _exchange), do: {current, current}
  defp handler_heads(:response, current, exchange), do: {exchange.request, current}
  defp handler_heads(phase, _current, exchange), do: phase_heads(phase, nil, exchange)

  # A handler's own failure carries the error it was handling.
  defp with_cause(%Error{} = own, %Error{} = cause), do: %{own | cause: cause}

  # The request and the head of the message that failed, in a phase
  # `run_phase/4` runs (the request head's failures get theirs in
  # `finish_cascade/2`): the response head's own message, a body phase's
  # head from the exchange.
  defp phase_heads(:request_body, _msg, exchange), do: {exchange.request, exchange.request}
  defp phase_heads(:response, msg, exchange), do: {exchange.request, msg}
  defp phase_heads(:response_body, _msg, exchange), do: {exchange.request, exchange.response}

  # An error stop names the content type its fail-closed answer takes, and
  # carries that answer, built once for every door (`LocalAnswer.for_stop/1`).
  defp with_fail_closed_type(%{status: :error} = summary, request, failing, content_type) do
    type = fail_closed_type(request, failing, content_type)

    summary
    |> Map.put(:fail_closed_type, type)
    |> Map.put(:fail_closed_answer, fail_closed_answer(summary.error, request, type))
  end

  defp with_fail_closed_type(summary, _request, _failing, _content_type), do: summary

  @doc """
  The stop an exchange gets when the watchdog killed the process running
  its steps (`Pipelines.StepWatchdog.verdict/1`): a `timeout` error
  naming the step, failing closed (504, as every `timeout` answers,
  `Pipelines.ErrorAnswer.status/1`). The steps before it
  are lost with the process, so the stop carries no outcomes, no handler
  ran for it and the step's policy did not apply: the decision was
  stopped, not the step.
  """
  @spec killed_step_stop(StepWatchdog.verdict(), map() | nil) :: map()
  def killed_step_stop(verdict, request) do
    fail_closed_stop(killed_step_error(verdict), request)
  end

  @doc "The error `killed_step_stop/2` fails with."
  @spec killed_step_error(StepWatchdog.verdict()) :: Error.t()
  def killed_step_error(verdict) do
    Error.new(
      "timeout",
      "step #{verdict.step_id || "?"} (#{verdict.plugin}) ran past its " <>
        "#{verdict.time_left_ms} ms and was stopped",
      step_id: verdict.step_id,
      pipeline_id: verdict.pipeline_id,
      step: %{
        "id" => verdict.step_id,
        "plugin" => verdict.plugin,
        "description" => nil,
        "pipeline_id" => verdict.pipeline_id,
        "pipeline_name" => verdict.pipeline_name
      }
    )
  end

  @doc false
  # An error stop the engine makes for `request` outside any cascade (the
  # pipelines could not be read, a compiled module crashed after a step
  # ran): the shape `fail_cascade/3` leaves in `:pipeline_result`, with
  # the answer every error stop carries (`LocalAnswer.for_stop/1`).
  @spec fail_closed_stop(Error.t(), map()) :: map()
  def fail_closed_stop(%Error{} = error, request) do
    type = fail_closed_type(request, request, nil)

    %{
      status: :error,
      error: error,
      handled_by: nil,
      fail_closed_type: type,
      fail_closed_answer: fail_closed_answer(error, request, type)
    }
  end

  @doc """
  The answer an exchange that fails closed on `error` sends
  (`Pipelines.ErrorAnswer`): at the level a Configuration step set for
  the exchange before the step failed (`error.error_detail`, stamped by
  `with_error_detail/2`; for a cause chain, the outermost error's), else
  the one the environment the request runs in sets
  (`EnvironmentSettings`; an error no step raised, such as a decision
  that could not be made, is not stamped), else the
  `pipeline_error_detail` of the request's tenant, naming the
  request's id (the exchange's record id), in `content_type`
  (`fail_closed_type/3`). Every error stop carries it as
  `fail_closed_answer`.
  """
  @spec fail_closed_answer(Error.t(), map() | nil, String.t()) :: LocalAnswer.answer()
  def fail_closed_answer(%Error{} = error, request, content_type) do
    request = request || %{}

    level =
      error.error_detail || Map.get(EnvironmentSettings.for_request(request), :error_detail) ||
        Settings.get_pipeline_error_detail(Map.get(request, :tenant_id))

    ErrorAnswer.build(error, level, Map.get(request, :id) || "", content_type)
  end

  @doc """
  The content type an exchange that fails closed answers with
  (`LocalAnswer.fail_closed_type/2`): from the `Accept` of `request`, else
  the type of the message that failed, `content_type` (a body phase's own)
  before the `Content-Type` of its head `failing`. Every error stop the
  runner makes carries it as `fail_closed_type`.
  """
  @spec fail_closed_type(map() | nil, map() | nil, String.t() | nil) :: String.t()
  def fail_closed_type(request, failing, content_type) do
    accept = request |> Location.headers() |> Map.get("accept")
    type = content_type || failing |> Location.headers() |> Map.get("content-type")
    LocalAnswer.fail_closed_type(accept, type)
  end

  defp stop(%Result{} = result, summary),
    do: %{result | exchange: Map.put(result.exchange, :stop, summary)}

  defp phase_summary(status, answer, error, pipeline, result) do
    answering = answering_outcome(List.flatten(result.outcomes))

    %{
      status: status,
      answer: answer,
      error: error,
      pipeline_id: pipeline && pipeline_id(pipeline),
      step_id: answering && Map.get(answering, :id),
      handled_by: nil,
      own: own_answer?(answering),
      below: skipped_to(answering)
    }
    |> put_answered_by(answering)
  end

  # A Response cache step's hit (its summary's `cache`) says so, as a
  # container's does.
  defp put_answered_by(summary, %{summary: %{cache: %{status: "hit"}}}),
    do: Map.put(summary, :answered_by, "cache")

  defp put_answered_by(summary, _answering), do: summary

  # The step that answered: the last Respond among `outcomes`, in order.
  defp answering_step(outcomes) do
    case answering_outcome(outcomes) do
      %{} = outcome -> Map.get(outcome, :id)
      nil -> nil
    end
  end

  defp answering_outcome(outcomes) do
    outcomes
    |> Enum.reverse()
    |> Enum.find(&match?(%{outcome: :responded}, &1))
  end

  # A Respond among the Implementation's own steps makes the pipeline's
  # response, like the steps around it; one in Before answers early.
  defp own_answer?(%{path: "implementation/" <> _rest}), do: true
  defp own_answer?(%{summary: %{skipped_to: path}}) when is_binary(path), do: true
  defp own_answer?(_outcome), do: false

  # Each handler's outcomes go to its own pipeline's list.
  defp add_handler_outcomes(per, pipelines, %{outcomes_by_handler: by_handler}) do
    pipelines
    |> Enum.zip(per)
    |> Enum.map(fn {pipeline, outs} ->
      case List.keyfind(by_handler, pipeline_id(pipeline), 0) do
        {_id, outcomes} -> outs ++ outcomes
        nil -> outs
      end
    end)
  end

  # ── On error ───────────────────────────────────────────────────────────

  @doc """
  Handles an error no try caught: runs the On error of each of
  `candidates` that has one for the phase's direction, in order (the
  failing pipeline, then the earlier applied ones outward), in `phase`, on
  `current` (the request or response head, or the body in a body phase),
  with the error readable, until one answers:

    * an On error that answers ends the search: its answer is the stop;
    * one that finishes without answering passes the same error on to the
      next, logged;
    * one that fails passes its own error on, with the error it was
      handling as `cause`.

  Each handler reads its own pipeline's variables (spec 063 S3): the last
  handler's are put away, not handed on. An inner pipeline's On error
  hands an outer one what it worked out (an API's own status and codes
  for a shared error answer) through an inner parameter of the outer one
  (`{"in": "outer"}`), which travels with the variables.

  In a body phase run for a body not held, `body_opts` are the phase's
  (`run_body/6`'s `unheld:`, `bodiless:`, `absent:`, `refused:` and `cap:`,
  as `:unheld`, `:bodiless?`, `:absent?`, `:refused` and `:cap`): a
  handler's body steps are skipped, run or refused as the flow's are, and
  whether a handler refuses is its own pipeline's `over_limit`
  (`refuses_unheld?/1`). A refused step fails the handler, so its error goes
  on outward.

  When none answers the last error fails the exchange closed. Returns
  `%{summary, outcomes_by_handler, handlers, handled_by, vars}`: `summary` is the
  stop the codec acts on (`status: :respond` with the answer, or `:error`
  with the error), with `handlers` and `handled_by`; `outcomes_by_handler`
  each handler's outcomes, `[{pipeline_id, outcomes}]` in the order they
  ran; `handlers` every pipeline whose On error ran; `handled_by` the one
  that answered, nil when none did; `vars` the variables the last handler
  that ran ended with, `{vars, owner, scopes}` as `left_vars/1` takes them
  (nil when none ran), for a caller that shows what On error wrote (the
  preview's Values).
  """
  @spec handle_error([map()], Error.t(), phase(), term(), exchange(), map()) :: map()
  def handle_error(candidates, %Error{} = error, phase, current, exchange, body_opts \\ %{}) do
    direction = if phase in [:request, :request_body], do: :request, else: :response

    start = %{
      error: error,
      by_handler: [],
      handlers: [],
      current: current,
      exchange: exchange,
      vars: nil
    }

    candidates
    |> Enum.filter(&(on_error_nodes(&1, direction) != []))
    |> Enum.reduce_while(start, fn handler, acc ->
      case run_on_error(
             handler,
             acc.error,
             phase,
             {direction, body_opts},
             acc.current,
             acc.exchange
           ) do
        {:respond, summary, outcomes, vars} ->
          {:halt,
           %{
             acc
             | by_handler: [{pipeline_id(handler), outcomes} | acc.by_handler],
               handlers: [pipeline_id(handler) | acc.handlers],
               vars: vars
           }
           |> Map.put(:answered, summary)}

        {:error, next_error, outcomes, vars} ->
          {current, exchange} = carry_vars(phase, acc.current, acc.exchange, vars)

          {:cont,
           %{
             acc
             | error: next_error,
               by_handler: [{pipeline_id(handler), outcomes} | acc.by_handler],
               handlers: [pipeline_id(handler) | acc.handlers],
               current: current,
               exchange: exchange,
               vars: vars
           }}
      end
    end)
    |> handled()
  end

  # The variables a handler that did not answer ended with, where the next
  # handler's frame reads them: on the request in the request head phase,
  # in the exchange after it (`frame_vars/1`).
  # Whose they are goes with them (spec 063 S3): the next handler puts
  # them away as the last one's and takes out its own (`enter_vars/1`).
  defp carry_vars(:request, %{} = request, exchange, {vars, owner, scopes}),
    do: {put_vars(request, vars), with_var_owner(normalize_exchange(exchange), owner, scopes)}

  defp carry_vars(_phase, current, exchange, {vars, owner, scopes}),
    do: {current, with_var_owner(%{normalize_exchange(exchange) | vars: vars}, owner, scopes)}

  defp with_var_owner(exchange, owner, scopes),
    do: exchange |> Map.put(:var_owner, owner) |> Map.put(:var_scopes, scopes)

  # The variables a handler left, with whose they are and the others'.
  defp left_vars(frame),
    do: {frame_vars(frame), Map.get(frame.ex, :var_owner), Map.get(frame.ex, :var_scopes) || %{}}

  defp handled(acc) do
    handlers = Enum.reverse(acc.handlers)
    by_handler = Enum.reverse(acc.by_handler)

    summary =
      case Map.get(acc, :answered) do
        %{} = answered -> Map.put(answered, :handlers, handlers)
        nil -> acc.error |> error_summary(nil) |> Map.put(:handlers, handlers)
      end

    %{
      summary: summary,
      outcomes_by_handler: by_handler,
      handlers: handlers,
      handled_by: summary.handled_by,
      vars: acc.vars
    }
  end

  defp on_error_nodes(pipeline, direction) do
    case Map.get(pipeline, :on_error) do
      %{^direction => nodes} -> List.wrap(nodes)
      _none -> []
    end
  end

  # A pipeline's On error handling a failure of one of its own steps that
  # reached it through a Call step (`CallHarness`: a trigger's run calls
  # the pipeline, and the harness's On error is the pipeline's) names that
  # step in `step_id`, as it does on traffic, not the Call step that passed
  # the failure on: `error.step` says the step and its pipeline.
  defp own_step(%Error{step: %{"id" => id, "pipeline_id" => owner}} = error, handler)
       when is_binary(id) and owner != nil and id != error.step_id do
    if owner == pipeline_id(handler),
      do: %{error | step_id: id, pipeline_id: owner},
      else: error
  end

  defp own_step(error, _handler), do: error

  # `{:respond, summary, outcomes, vars}` when the handler answered, else
  # `{:error, error, outcomes, vars}`: the error the next handler gets (its
  # own, with `cause`, when it failed). `vars` are the variables as the
  # handler left them.
  defp run_on_error(handler, error, phase, {direction, body_opts}, current, exchange) do
    exchange = normalize_exchange(exchange)
    budget_key = {pipeline_id(handler), :on_error}

    # The answer is built from what the stop's would be: the request, the
    # failing head and, in a body phase, the body's own content type
    # (`:failing_type`, which is not a frame option).
    {request, failing} = handler_heads(phase, current, exchange)
    {failing_type, body_opts} = Map.pop(body_opts, :failing_type)

    frame =
      handler
      |> new_frame(phase, :on_error, %{
        exchange
        | error: error |> own_step(handler) |> with_answer(request, failing, failing_type)
      })
      |> Map.merge(%{handler?: true, budget_key: budget_key})
      |> Map.merge(handler_body_opts(handler, body_opts))
      |> put_current(phase, current)
      |> enter_vars()

    {status, value, frame} = walk(on_error_nodes(handler, direction), frame)
    outcomes = Enum.reverse(frame.outcomes)
    handler_id = pipeline_id(handler)

    case passing_refusal(status, value, error, frame) do
      # An answer of 2xx or 3xx to a body refusal in a run that never
      # bypasses (`body_refusal?/2`, a message run's): On error's steps
      # ran, but the refusal goes on outward, as from a catch
      # (`caught/3`), or the run would pass for a message nothing
      # processed.
      :refused ->
        Logger.warning(
          "Pipeline #{inspect(Map.get(handler, :name))} (#{handler_id}): On error answered " <>
            "#{value.status} to #{error.type} from step #{inspect(error.step_id)} in a run " <>
            "that never bypasses a body; the error goes on outward"
        )

        {:error, error, outcomes, left_vars(frame)}

      status ->
        on_error_result(status, value, error, outcomes, frame, handler)
    end
  end

  defp passing_refusal(:respond, %{status: answered}, error, frame),
    do: if(body_refusal?(error, frame) and answered in 200..399, do: :refused, else: :respond)

  defp passing_refusal(status, _value, _error, _frame), do: status

  defp on_error_result(status, value, error, outcomes, frame, handler) do
    handler_id = pipeline_id(handler)

    case status do
      # `step_id` is On error's step that answered, not the step that
      # failed: that one is the error's own (`error.step_id`).
      :respond ->
        {:respond,
         %{
           status: :respond,
           answer: value,
           error: error,
           pipeline_id: error.pipeline_id,
           step_id: answering_step(outcomes),
           handled_by: handler_id
         }, outcomes, left_vars(frame)}

      :error ->
        handler
        |> failure_level(value.type)
        |> log_at(fn ->
          "Pipeline #{inspect(Map.get(handler, :name))} (#{handler_id}) On error failed " <>
            "while handling #{error.type} from step #{inspect(error.step_id)}: " <>
            "#{value.type}: #{value.message}; the error goes on outward"
        end)

        {:error, with_cause(value, error), outcomes, left_vars(frame)}

      :cont ->
        handler
        |> failure_level(error.type)
        |> log_at(fn ->
          "Pipeline #{inspect(Map.get(handler, :name))} (#{handler_id}): On error of " <>
            "#{inspect(Map.get(handler, :name))} did not answer #{error.type} from step " <>
            "#{inspect(error.step_id)}; the error goes on outward"
        end)

        {:error, error, outcomes, left_vars(frame)}
    end
  end

  # The body phase's options for a handler's frame. The refusal's
  # `pipelines` name the flows that refuse; a handler refuses when its own
  # pipeline does, whether or not its flow holds the body.
  defp handler_body_opts(handler, %{refused: %{} = refused} = body_opts) do
    ids = if refuses_unheld?(handler), do: [pipeline_id(handler)], else: []
    %{body_opts | refused: %{refused | pipelines: ids}}
  end

  defp handler_body_opts(_handler, body_opts), do: body_opts

  defp error_summary(error, handled_by) do
    %{
      status: :error,
      answer: nil,
      error: error,
      pipeline_id: error.pipeline_id,
      step_id: error.step_id,
      handled_by: handled_by
    }
  end

  defp put_current(frame, :request, request), do: %{frame | msg: request}
  defp put_current(frame, :response, response), do: %{frame | msg: response}

  defp put_current(frame, _body_phase, body) when Body.is_body(body),
    do: %{frame | body: Body.wrap(body)}

  defp put_current(frame, _body_phase, _other), do: frame

  @doc """
  An upstream failure (FR-097): `type` is `connection`, `tls`, `timeout`
  or `unavailable`, `status` the status the proxy would answer with. It
  surfaces at the innermost pivot (`run_response_phase/4`): the first
  applied pipeline, inner to outer, whose pivot stands alone in a Try
  with a catch for it runs that catch on an empty response, and its steps
  below the Try and the outer response sides run on what the catch gave;
  else On error runs in the response phase from the innermost pipeline
  outward. Returns `{:respond, answer, handled}` when a catch or an On
  error answered, else `{:none, handled}`; `handled` as `handle_error/5`
  returns it, every pipeline that ran steps in `outcomes_by_handler`.
  """
  @spec upstream_failure(
          [map()],
          String.t() | atom(),
          String.t(),
          100..599 | nil,
          exchange() | nil
        ) ::
          {:respond, map(), map()} | {:none, map()}
  def upstream_failure(pipelines, type, message, status, exchange) do
    error = Error.new(type, message, status: status)
    response = %{status: status, headers: %{}, body: <<>>}

    exchange =
      exchange
      |> normalize_exchange()
      |> release_holds({:error, to_string(type)})
      |> Map.put(:response, response)

    indexed = Enum.with_index(pipelines)

    st =
      %{
        phase: :response,
        msg: response,
        body: nil,
        content_type: nil,
        ex: exchange,
        opts: %{},
        per: %{},
        status: :cont,
        answer: nil,
        summary: nil,
        error: nil,
        boundary: nil
      }
      |> then(&surface(Enum.reverse(indexed), &1, error, []))
      |> finalize()
      |> body_on_answer(indexed)

    by_pipeline =
      for {pipeline, index} <- indexed,
          outcomes = Enum.reverse(Map.get(st.per, index, [])),
          outcomes != [],
          do: {pipeline_id(pipeline), outcomes}

    summary = st.summary || error_summary(error, nil)

    handled = %{
      summary: Map.put_new(summary, :handlers, []),
      outcomes_by_handler: by_pipeline,
      handlers: Map.get(summary, :handlers, []),
      handled_by: Map.get(summary, :handled_by)
    }

    case st.status do
      :respond -> {:respond, st.answer, handled}
      _none -> {:none, handled}
    end
  end

  # ── the walk ───────────────────────────────────────────────────────────

  defp new_frame(pipeline, phase, section, exchange) do
    exchange = normalize_exchange(exchange)

    %{
      pipeline: pipeline,
      phase: phase,
      section: section,
      msg: nil,
      body: nil,
      content_type: nil,
      ex: own_path_params(exchange, pipeline),
      inner_input: if(phase != :request, do: inner_input(pipeline, exchange.vars)),
      directives: %{},
      outcomes: [],
      scope: pipeline_id(pipeline) || "",
      budget_key: pipeline_id(pipeline),
      # The matched pipeline the frame runs for (a call keeps its caller's):
      # which context it sees (`visible_context/1`).
      position: pipeline_id(pipeline),
      deadline_ms: Map.get(pipeline, :deadline_ms) || @default_deadline_ms,
      handler?: false,
      last_value: nil
    }
  end

  # The exchange's request as `pipeline`'s steps read it: carrying its own
  # path values (`ex.path_params`), not the last applied pipeline's. The
  # request phase's message is put the same way by `cascade_step/2`.
  defp own_path_params(%{request: %{} = request} = ex, pipeline) do
    params = Map.get(ex.path_params || %{}, pipeline_id(pipeline), %{})
    %{ex | request: with_path_params(request, params)}
  end

  defp own_path_params(ex, _pipeline), do: ex

  # A frame's own path values, and the frame with others in their place:
  # on the request the request phase carries, and on the exchange's.
  defp frame_path_params(%{phase: :request, msg: %{} = request}),
    do: Map.get(request, :path_params, %{})

  defp frame_path_params(%{ex: %{request: %{} = request}}),
    do: Map.get(request, :path_params, %{})

  defp frame_path_params(_frame), do: %{}

  defp put_frame_path_params(frame, params) do
    frame =
      case frame do
        %{phase: :request, msg: %{} = request} ->
          %{frame | msg: with_path_params(request, params)}

        frame ->
          frame
      end

    case frame.ex do
      %{request: %{} = request} ->
        %{frame | ex: %{frame.ex | request: with_path_params(request, params)}}

      _ex ->
        frame
    end
  end

  # A section's walk: `{status, value, frame}`, `:cont` (value nil),
  # `:respond` (the answer) or `:error` (the `Error`). A Return step ends
  # the walk as its end does (`walk_nodes/2`'s `:return`): only a call
  # takes its value (`run_callee/4`).
  defp walk(nodes, frame) do
    case walk_nodes(nodes, frame) do
      {:return, _value, frame} -> {:cont, nil, frame}
      other -> other
    end
  end

  # `walk/2`'s statuses, and `{:return, value, frame}` from a Return step,
  # which stops every walk around it up to the section's.
  defp walk_nodes([], frame), do: {:cont, nil, frame}

  defp walk_nodes([node | rest], frame) do
    case visit(node, frame) do
      {:cont, frame} -> walk_nodes(rest, frame)
      {:respond, answer, frame} -> {:respond, answer, frame}
      {:return, value, frame} -> {:return, value, frame}
      {:error, error, frame} -> {:error, error, frame}
    end
  end

  defp walk_result({:cont, _value, frame}), do: {:cont, frame}
  defp walk_result({:respond, answer, frame}), do: {:respond, answer, frame}
  defp walk_result({:return, value, frame}), do: {:return, value, frame}
  defp walk_result({:error, error, frame}), do: {:error, error, frame}

  defp visit(%{type: :choice} = node, frame), do: visit_choice(node, frame)
  defp visit(%{type: :try} = node, frame), do: visit_try(node, frame)
  defp visit(%{type: :cache} = node, frame), do: visit_cache(node, frame)

  defp visit(%{type: type} = node, frame) when type in [:throttle, :circuit_breaker],
    do: visit_guard(node, frame)

  defp visit(step, %{ex: %{trace_steps?: true}} = frame), do: trace_step(step, frame)
  defp visit(step, frame), do: visit_step(step, frame)

  # A preview's step with what it was given and what it left
  # (`trace_steps?`): its outcome, the newest the visit recorded, carries
  # `trace`, `%{phase, before, after}`, each `%{msg, body}` (the head, and
  # in a body phase the body, `traced/1`), with `answer`
  # after a step that answered. `Pipelines.Preview` turns it into the
  # outcome's masked `changes`.
  defp trace_step(step, frame) do
    before = traced(frame)
    templates = traced_templates(step, frame)
    recorded = length(frame.outcomes)
    result = visit_step(step, frame)
    after_frame = result_frame(result)

    after_view =
      case result do
        {:respond, answer, frame} -> Map.put(traced(frame), :answer, answer)
        _other -> traced(after_frame)
      end

    case after_frame.outcomes do
      [latest | rest] when length(after_frame.outcomes) > recorded ->
        trace = %{phase: frame.phase, before: before, after: after_view, templates: templates}

        put_result_frame(result, %{
          after_frame
          | outcomes: [Map.put(latest, :trace, trace) | rest]
        })

      _none ->
        result
    end
  end

  # What each template the step's settings hold (`templates`,
  # `Runner.Prepare.templates/1`) gives against the view the step starts
  # with, for the flow's editor to show on hover: `%{template => %{pieces:
  # [...]}}`, the template cut at each `${…}` and every piece resolved on
  # its own. A reference to a variable, context name, input, step output,
  # failed step's selected value or failed call (`reference_root/1`) is
  # kept as `%{namespace, name, segments, value}` (`name` a step's
  # `<id>.<output>`, `segments` the path inside it) for `Pipelines.Preview`
  # to mask as what it read, at that path; any other piece is its text.
  # `%{error: message}` for a template that does not resolve. Text only,
  # never the view. A tenant variable resolves in the step's environment,
  # a secret as its reference, as written.
  defp traced_templates(step, frame) do
    case Map.get(step, :templates) do
      [_ | _] = templates ->
        view = template_view(frame)
        Map.new(templates, &{&1, traced_template(&1, view)})

      _none ->
        %{}
    end
  end

  @template_reference ~r/\$\{[^}]*\}/
  @named_reference ~r/\A\$\{(var|context|input)\.([^}.]+)(?:\.([^}]*))?\}\z/
  # Anchored as the other references are: a piece is one reference whole,
  # never a reference inside other text.
  @step_output_reference Regex.compile!("\\A" <> Regex.source(StepOutputs.template()) <> "\\z")
  @error_output_reference ~r/\A\$\{error\.outputs\.([A-Za-z0-9_][A-Za-z0-9_.-]{0,319})\}\z/
  @error_message_reference ~r/\A\$\{error\.(request|response|answer)(?:\.([^}]*))?\}\z/

  defp traced_template(template, view) do
    pieces =
      Regex.split(@template_reference, template, include_captures: true, trim: true)
      |> Enum.map(&traced_piece(&1, view))

    %{pieces: pieces}
  rescue
    error in UnresolvedVariableError ->
      %{error: Exception.message(error)}

    error ->
      Logger.warning(
        "Preview could not resolve template #{inspect(template)}: " <> Exception.message(error)
      )

      %{error: Exception.message(error)}
  end

  defp traced_piece("${" <> _rest = reference, view) do
    value = Template.resolve(reference, view)

    case reference_root(reference) do
      {namespace, name, path} ->
        %{namespace: namespace, name: name, segments: JsonPath.segments(path), value: value}

      nil ->
        value
    end
  end

  defp traced_piece(text, view), do: Template.resolve(text, view)

  # The value a reference reads and the path it takes inside it:
  # `{namespace, name, path}`, nil for a reference that reads nothing a
  # viewer may see masked. `error_output` is a value a failed step's To row
  # selected, named like the variable it would have written; `error` is
  # the failed step's call (`request`, `response`) or the answer it gave.
  defp reference_root(reference) do
    with nil <-
           root_of(
             Regex.run(@named_reference, reference, capture: :all_but_first),
             fn [namespace, name | path] -> {namespace, name, path} end
           ),
         nil <-
           root_of(
             Regex.run(@step_output_reference, reference, capture: :all_but_first),
             fn [id, output | path] -> {"steps", "#{id}.#{output}", path} end
           ),
         nil <-
           root_of(
             Regex.run(@error_output_reference, reference, capture: :all_but_first),
             fn [name] -> {"error_output", name, []} end
           ) do
      root_of(
        Regex.run(@error_message_reference, reference, capture: :all_but_first),
        fn [message | path] -> {"error", message, path} end
      )
    end
  end

  defp root_of(nil, _root), do: nil

  defp root_of(captures, root) do
    {namespace, name, path} = root.(captures)
    {namespace, name, List.first(path, "")}
  end

  defp template_view(frame) do
    view =
      if head_phase?(frame), do: head_view(frame, frame.msg), else: body_view(frame, nil)

    case tenant_of(frame) do
      nil ->
        view

      tenant_id ->
        Map.put(
          view,
          :tenant_vars,
          tenant_id
          |> TenantVars.scope(TenantVars.environment(exchange_request(frame)))
          |> TenantVars.for_step()
        )
    end
  end

  # The frame a visit left, in each shape it returns (`walk_nodes/2`'s):
  # a new shape fails here rather than being traced wrongly.
  defp result_frame({:cont, frame}), do: frame
  defp result_frame({tag, _value, frame}) when tag in [:respond, :return, :error], do: frame

  defp put_result_frame({:cont, _frame}, frame), do: {:cont, frame}

  defp put_result_frame({tag, value, _frame}, frame)
       when tag in [:respond, :return, :error],
       do: {tag, value, frame}

  # A body phase's body as the trace keeps it: held in memory as it is, a
  # spooled one up to `@trace_body_bytes` (a preview's view, not a copy).
  defp traced(frame) do
    body =
      case Map.get(frame, :body) do
        body when is_binary(body) -> body
        {:inline, body} when is_binary(body) -> body
        {:file, _path, _size} = spooled -> Body.read_prefix(spooled, @trace_body_bytes)
        _none -> nil
      end

    %{msg: frame.msg, body: body, content_type: Map.get(frame, :content_type)}
  end

  defp head_phase?(%{phase: phase}), do: phase in [:request, :response]

  # ── containers ─────────────────────────────────────────────────────────

  defp visit_choice(%{disabled: true} = node, frame),
    do: {:cont, record_container(frame, node, :disabled, %{})}

  # The head phase passes a choice that waits for the body without deciding
  # it or entering a branch. A catch decides at once, in its one phase, and
  # so does an iteration (a For each's, an Async step's run in place), which
  # runs its callee in one phase only (`for_each_item/5`): passed over there,
  # the choice would never be decided and its steps would never run. (An
  # inline For each's choices never wait: `Prepare.prepare_choice/4`. A
  # called pipeline's are prepared on their own, and wait.)
  defp visit_choice(%{waits?: true} = _node, %{handler?: false} = frame)
       when frame.phase in [:request, :response] and not iteration?(frame),
       do: {:cont, frame}

  defp visit_choice(node, frame) do
    # `fresh_scope/2` clears a call's decisions by this key's shape.
    key = {frame.scope, node.id || node.path}

    {branch, first?, frame} =
      case Map.fetch(frame.ex.decisions, key) do
        {:ok, branch} ->
          {branch, false, frame}

        :error ->
          branch = decide(node, frame)
          frame = %{frame | ex: %{frame.ex | decisions: Map.put(frame.ex.decisions, key, branch)}}
          extra = %{branch: branch_label(branch), branch_name: branch_name(node, branch)}
          {branch, true, record_container(frame, node, :branched, extra)}
      end

    list =
      case branch do
        index when is_integer(index) -> node.branches |> Enum.at(index) |> Map.get(:steps, [])
        :otherwise -> node.otherwise
        nil -> []
      end

    # A choice decided first in a body phase (it waited for the body) has
    # steps the head never visited: an unavailable step there fails in this
    # phase (`visit_step/2`). The mark lasts for this branch only.
    outer = Map.get(frame, :unvisited_by_head?, false)
    inner = outer or (first? and not head_phase?(frame))

    list
    |> walk_nodes(Map.put(frame, :unvisited_by_head?, inner))
    |> walk_result()
    |> put_frame_mark(:unvisited_by_head?, outer)
  end

  defp put_frame_mark({:cont, frame}, key, value), do: {:cont, Map.put(frame, key, value)}

  defp put_frame_mark({kind, value, frame}, key, mark),
    do: {kind, value, Map.put(frame, key, mark)}

  defp branch_label(index) when is_integer(index), do: index
  defp branch_label(:otherwise), do: "otherwise"
  defp branch_label(nil), do: nil

  # The taken branch's name (`Runner.Prepare`: its description, else its
  # id), nil for Otherwise, none taken, or a branch without either.
  defp branch_name(node, index) when is_integer(index),
    do: node.branches |> Enum.at(index) |> Map.get(:name)

  defp branch_name(_node, _branch), do: nil

  defp decide(node, frame) do
    subject = subject(frame)

    index =
      node.branches
      |> Enum.with_index()
      |> Enum.find_value(fn {branch, index} ->
        if Matcher.node_matches?(branch.when, subject), do: index
      end)

    cond do
      index -> index
      node.otherwise != [] -> :otherwise
      true -> nil
    end
  end

  # What branch and catch conditions read.
  defp subject(frame) do
    {request, response} =
      case frame.phase do
        :request -> {frame.msg, nil}
        :response -> {frame.ex.request, frame.msg}
        :request_body -> {frame.ex.request, nil}
        :response_body -> {frame.ex.request, frame.ex.response}
      end

    %{
      request: request,
      response: response,
      vars: frame_vars(frame),
      steps: scope_outputs(frame),
      input: call_input(frame),
      context: visible_context(frame),
      error: frame.ex.error
    }
  end

  # A catch's result, unless it would carry a run that never bypasses
  # past a body refusal (`body_refusal?/2`): its steps ran, but the
  # refusal goes on outward, as when it propagates.
  defp caught(result, error, frame) do
    if body_refusal?(error, frame) and passes?(result),
      do: {:error, error, elem(result, tuple_size(result) - 1)},
      else: result
  end

  defp passes?({:cont, _frame}), do: true
  defp passes?({:return, _value, _frame}), do: true
  defp passes?({:respond, %{status: status}, _frame}) when status in 200..399, do: true
  defp passes?(_result), do: false

  defp visit_try(%{disabled: true} = node, frame),
    do: {:cont, record_container(frame, node, :disabled, %{})}

  defp visit_try(node, frame) do
    case walk_nodes(node.steps, frame) do
      {:error, error, frame} -> catch_error(node, error, frame)
      other -> walk_result(other)
    end
  end

  defp catch_error(node, error, frame) do
    subject = Map.put(subject(frame), :error, error)

    found =
      node.catches
      |> Enum.with_index()
      |> Enum.find(fn {handler, _index} ->
        (is_nil(handler.errors) or error.type in handler.errors) and
          Matcher.node_matches?(handler.when, subject)
      end)

    case found do
      nil ->
        {:error, error, frame}

      {handler, index} ->
        frame =
          record_container(frame, node, :caught, %{caught: %{catch: index, type: error.type}})

        saved = {frame.ex.error, frame.handler?}
        {request, failing} = handler_heads(frame.phase, frame.msg, frame.ex)
        readable = with_answer(error, request, failing, frame.content_type)
        handling = %{frame | ex: %{frame.ex | error: readable}, handler?: true}

        handler.steps
        |> walk_nodes(handling)
        |> case do
          {:cont, _value, frame} ->
            frame = restore(frame, saved)
            if handler.then == :propagate, do: {:error, error, frame}, else: {:cont, frame}

          {:respond, answer, frame} ->
            {:respond, answer, restore(frame, saved)}

          {:return, value, frame} ->
            {:return, value, restore(frame, saved)}

          {:error, own_error, frame} ->
            {:error, own_error, restore(frame, saved)}
        end
        |> caught(error, frame)
    end
  end

  defp restore(frame, {error, handler?}),
    do: %{frame | ex: %{frame.ex | error: error}, handler?: handler?}

  # ── the Throttle and Circuit breaker containers ────────────────────────

  # A guard gates no phase itself (`Pipelines.Guards`): its steps run as
  # a try's body does, with its guard on the exchange (`ex.guards`,
  # innermost first) for every step inside, those of the pipelines they
  # call included, and the guards around it back after them.
  defp visit_guard(%{disabled: true} = node, frame),
    do: {:cont, record_container(frame, node, :disabled, %{})}

  defp visit_guard(node, frame) do
    around = Map.get(frame.ex, :guards, [])
    result = node.steps |> walk_nodes(put_guards(frame, [node.wrapper | around])) |> walk_result()
    put_result_frame(result, put_guards(result_frame(result), around))
  end

  defp put_guards(frame, guards), do: %{frame | ex: Map.put(frame.ex, :guards, guards)}

  # ── the cache container (spec 062 S2) ─────────────────────────────────

  # The first phase that reaches the container decides, once per call
  # scope (`{scope, {:cache, id}}` in `decisions`, cleared by
  # `fresh_scope/2` as a choice's is): `{:hit, entry}` replays the entry's
  # delta for each phase; `{:fill, fill}` runs the steps and keeps each
  # phase's delta, storing the entry at the end of the side; `{:bypass,
  # reason}` runs them and stores nothing; `{:done, status}` is a fill
  # that ended, whose steps have nothing left to do.
  defp visit_cache(%{disabled: true} = node, frame),
    do: {:cont, record_container(frame, node, :disabled, %{})}

  # A container whose key reads the body waits for it as a choice does
  # (`visit_choice/2`), and is decided at once in an iteration too. There
  # an iteration of a head phase has no body: the key does not resolve, so
  # the container is bypassed (`key_unresolved`) and its steps run, which
  # passing it over would never do.
  defp visit_cache(%{waits?: true} = _node, %{handler?: false} = frame)
       when frame.phase in [:request, :response] and not iteration?(frame),
       do: {:cont, frame}

  defp visit_cache(node, frame) do
    key = {frame.scope, {:cache, node.id || node.path}}

    case Map.fetch(frame.ex.decisions, key) do
      {:ok, decision} ->
        run_cache(node, decision, key, frame)

      :error ->
        {decision, frame} = decide_cache(node, frame)
        run_cache(node, decision, key, put_decision(frame, key, decision))
    end
  end

  defp put_decision(frame, key, decision),
    do: %{frame | ex: %{frame.ex | decisions: Map.put(frame.ex.decisions, key, decision)}}

  defp decide_cache(node, frame) do
    tenant = tenant_of(frame)
    store_tenant = store_tenant(frame.ex, tenant)
    ref = cache_ref(node, frame)

    if is_nil(tenant) or is_nil(ref) do
      cache_decided(node, frame, {:bypass, "unavailable"}, %{key: nil})
    else
      case CacheKey.resolve(node.key_template, key_data(node, frame, tenant)) do
        :unresolved ->
          unless cache_dry_run?(node, frame), do: Store.count_bypass(store_tenant, ref)
          cache_decided(node, frame, {:bypass, "key_unresolved"}, %{key: nil})

        {:ok, key} ->
          # A saved container always has an id (`Step.assign_ids/2`), the one
          # an invalidate names; the path stands in only for one prepared
          # unsaved, which no invalidate can name.
          entry_key = CacheKey.entry_key(ref, node.id || node.path, key)
          look_up(node, frame, %{tenant: store_tenant, ref: ref, key: key, entry_key: entry_key})
      end
    end
  end

  defp look_up(node, frame, target) do
    dry_run? = cache_dry_run?(node, frame)

    if node.skip_lookup_when != [] and
         Matcher.node_matches?(node.skip_lookup_when, subject(frame)) do
      if dry_run? do
        dry_bypass(node, frame, target)
      else
        Store.count_bypass(target.tenant, target.ref)
        fill = new_fill(target, nil, "bypass", "skip_lookup")
        cache_decided(node, frame, {:fill, fill}, target)
      end
    else
      case read_cache_entry(dry_run?, target) do
        {:ok, %{kind: :cache} = entry} ->
          cache_decided(node, frame, {:hit, entry}, target)

        _miss when dry_run? ->
          dry_bypass(node, frame, target)

        _miss ->
          join_flight(node, frame, target)
      end
    end
  end

  defp cache_dry_run?(node, frame),
    do:
      store_dry_run?(
        frame.ex,
        Map.get(frame.ex, :dry_run?) == true or Map.get(node, :dry_run?) == true
      )

  # A dry run reads the entry as a viewer does (`Store.peek/3`): it counts
  # no hit, miss or bypass and does not mark the entry read, so a preview
  # leaves the store's counters and eviction order as the traffic left them.
  defp read_cache_entry(true, target),
    do: Store.peek(target.tenant, target.ref, target.entry_key)

  defp read_cache_entry(false, target),
    do: Store.lookup(target.tenant, target.ref, target.entry_key)

  # A dry run (a preview, the match tester) reads real entries, but never
  # writes one nor leads a flight others would wait on (FR-047).
  defp dry_bypass(node, frame, target),
    do:
      cache_decided(node, frame, {:bypass, "dry_run"}, Map.put(target, :skipped_write, "dry_run"))

  # The process a flight is led by: the one that serves the exchange and
  # completes the fill as the response arrives. That is this process, unless
  # the request names another as `pipeline_owner`: both doors run the
  # request-phase decision in a task of its own and name themselves, so the
  # flight outlives the task, its waiters are released by the HTTP/2
  # codec's `release_stream/3` (`Flight.release/1` under the codec's pid),
  # and the response-side fill, which runs in the door, finds the flight it
  # leads. A response cache's flight is led the same way
  # (`join_response_flight/3`), so a miss that comes while the first
  # response is still streaming waits for its entry.
  defp flight_owner(%{msg: request}), do: request_owner(request)
  defp flight_owner(_frame), do: self()

  # The request head of the exchange, which a step's outbound call takes its
  # parent, trace and secret token from (`Pipelines.OutboundCall`) whether
  # or not the step gets the view. A reference, not a copy: the step runs in
  # this process unless it asks for a task.
  defp exchange_request(%{phase: :request, msg: %{} = request}), do: request
  defp exchange_request(%{ex: ex}), do: Map.get(ex, :request)

  defp request_owner(%{pipeline_owner: pid}) when is_pid(pid), do: pid
  defp request_owner(_request), do: self()

  defp join_flight(node, frame, target) do
    flight_key = {target.tenant, target.ref, target.entry_key}
    leader = {flight_owner(frame), exchange_id(frame) || make_ref()}
    wait_ms = node.wait_ms || Store.settings(target.tenant).cache_wait_ms
    wait_ms = Flight.wait_ms(wait_ms, div(max(budget_left(frame), 0), 1000))

    case Flight.join(flight_key, leader, wait_ms, lead_ms: max(wait_ms, frame.deadline_ms)) do
      :lead ->
        fill = new_fill(target, {flight_key, leader}, "miss", nil)
        cache_decided(node, frame, {:fill, fill}, target)

      {:hit, entry} ->
        cache_decided(node, frame, {:hit, entry}, target)

      :go ->
        Store.count_bypass(target.tenant, target.ref)
        cache_decided(node, frame, {:bypass, "aborted"}, target)

      :wait_timeout ->
        Store.count_bypass(target.tenant, target.ref)
        cache_decided(node, frame, {:bypass, "wait_timeout"}, target)
    end
  end

  defp new_fill(target, flight, status, reason),
    do: %{
      tenant: target.tenant,
      ref: target.ref,
      key: target.key,
      entry_key: target.entry_key,
      flight: flight,
      status: status,
      reason: reason,
      phases: %{}
    }

  # Records the decision (`status`, `key`, `age_s`, `reason`) and gives
  # the container its outputs (`${steps.<id>.status}` …).
  defp cache_decided(node, frame, decision, target) do
    {status, reason, age} =
      case decision do
        {:hit, entry} -> {"hit", nil, Map.get(entry, :age_s, 0)}
        {:fill, fill} -> {fill.status, fill.reason, nil}
        {:bypass, reason} -> {"bypass", reason, nil}
      end

    key = ResponseLookup.shown_key(target)

    frame =
      cache_outcome(frame, node, status, %{
        key: key,
        age_s: age,
        reason: reason,
        skipped_write: Map.get(target, :skipped_write)
      })

    {decision, frame}
  end

  defp cache_outcome(frame, node, status, info) do
    cache =
      %{status: status}
      |> Map.merge(Map.reject(info, fn {_key, value} -> is_nil(value) end))

    frame = record_container(frame, node, cache_status(status), %{cache: cache})

    outputs =
      %{
        "status" => status,
        "key" => cache[:key],
        "age" => cache[:age_s],
        "reason" => cache[:reason]
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    case node.id do
      id when is_binary(id) and id != "" ->
        %{frame | ex: put_scope_outputs(frame.ex, scope_key(frame), id, outputs)}

      _none ->
        frame
    end
  end

  defp cache_status("hit"), do: :hit
  defp cache_status("miss"), do: :miss
  defp cache_status("bypass"), do: :bypass

  # A key from a secret store is not shown (R14).
  defp cache_ref(%{store: store} = _node, _frame) when is_binary(store) and store != "",
    do: {:named, store}

  defp cache_ref(node, frame) do
    case {pipeline_id(frame.pipeline), node.id} do
      {pipeline, id} when is_binary(pipeline) and is_binary(id) ->
        {:private, pipeline, node.version, id}

      _incomplete ->
        nil
    end
  end

  defp key_data(node, frame, tenant) do
    request =
      case frame do
        %{phase: :request, msg: %{} = request} -> request
        _later -> frame.ex.request || %{}
      end

    %{
      request: request,
      vars: frame_vars(frame),
      steps: scope_outputs(frame),
      input: call_input(frame),
      path_params: frame_path_params(frame),
      body: if(node.waits?, do: frame.body),
      tenant_vars:
        if(CacheKey.tenant_vars?(node.key_template),
          do: TenantVars.scope(tenant, TenantVars.environment(exchange_request(frame)))
        )
    }
  end

  defp run_cache(_node, {:hit, entry}, _key, frame) do
    value = entry.value

    frame =
      case Map.get(value.phases, frame.phase) do
        nil -> frame
        delta -> Delta.apply(frame, delta, scope_key(frame))
      end

    case value do
      %{result: {:respond, answer}, result_phase: phase} when phase == frame.phase ->
        {:respond, answer, frame}

      %{result: {:return, returned}, result_phase: phase} when phase == frame.phase ->
        {:return, returned, %{frame | last_value: returned}}

      _cont ->
        {:cont, frame}
    end
  end

  defp run_cache(node, {:fill, fill}, key, frame) do
    if node.body_phase == frame.phase and is_binary(Map.get(frame, :unheld)) do
      frame = end_fill(frame, node, key, fill, "body_unheld")
      node.steps |> walk_nodes(frame) |> walk_result()
    else
      fill_phase(node, fill, key, frame)
    end
  end

  defp run_cache(node, _bypass_or_done, _key, frame),
    do: node.steps |> walk_nodes(frame) |> walk_result()

  defp fill_phase(node, fill, key, frame) do
    before = Delta.snapshot(frame, scope_key(frame))
    {status, value, frame} = walk_nodes(node.steps, frame)
    delta = Delta.diff(before, Delta.snapshot(frame, scope_key(frame)))
    fill = %{fill | phases: Map.put(fill.phases, frame.phase, delta)}

    case status do
      :error ->
        {:error, value, end_fill(frame, node, key, fill, "error")}

      :respond ->
        {:respond, value, complete_fill(frame, node, key, fill, {:respond, value})}

      :return ->
        {:return, value, complete_fill(frame, node, key, fill, {:return, value})}

      :cont ->
        if last_cache_phase?(node, frame),
          do: {:cont, complete_fill(frame, node, key, fill, :cont)},
          else: {:cont, put_decision(frame, key, {:fill, fill})}
    end
  end

  # The fill ends in the container's body phase when a step in it runs
  # there, else in the phase it started in; a catch or On error runs in
  # one phase.
  defp last_cache_phase?(node, frame),
    do: frame.handler? or is_nil(node.body_phase) or node.body_phase == frame.phase

  defp complete_fill(frame, node, key, fill, result) do
    secrets? = Enum.any?(fill.phases, fn {_phase, delta} -> delta.secrets? end)

    cond do
      node.store_when != nil and not Matcher.node_matches?(node.store_when, subject(frame)) ->
        end_fill(frame, node, key, fill, "store_when_false")

      secrets? ->
        end_fill(frame, node, key, fill, "secret")

      true ->
        store_fill(frame, node, key, fill, result)
    end
  end

  defp store_fill(frame, node, key, fill, result) do
    value = %{phases: fill.phases, result: readable_result(result), result_phase: frame.phase}
    opts = [kind: :cache, overrides: node.limits] ++ if(node.ttl, do: [ttl: node.ttl], else: [])

    case Store.put(fill.tenant, fill.ref, fill.entry_key, value, opts) do
      :ok ->
        with {flight_key, leader} <- fill.flight,
             do: Flight.complete(flight_key, leader, %{value: value, kind: :cache, age_s: 0})

        put_decision(frame, key, {:done, fill.status})

      {:error, :store_value_too_large} ->
        end_fill(frame, node, key, fill, "too_large")

      {:error, reason} ->
        Logger.error(
          "Pipeline #{pipeline_id(frame.pipeline)} cache #{node.id}: the entry was not stored: " <>
            inspect(reason)
        )

        end_fill(frame, node, key, fill, "aborted")
    end
  end

  # A fill that stores nothing: its waiters run uncached (FR-019), and
  # the container records the bypass and why.
  defp end_fill(frame, node, key, fill, reason) do
    with {flight_key, leader} <- fill.flight, do: Flight.abandon(flight_key, leader)
    Store.count_bypass(fill.tenant, fill.ref)
    frame = put_decision(frame, key, {:done, "bypass"})
    cache_outcome(frame, node, "bypass", %{key: ResponseLookup.shown_key(fill), reason: reason})
  end

  defp readable_result({:respond, answer}), do: {:respond, answer}

  defp readable_result({:return, value}) when is_tuple(value) and Body.is_body(value),
    do: {:return, Body.read(value)}

  defp readable_result(result), do: result

  @doc false
  # Ends the flights of the fills a phase left open because its walk
  # stopped (an answer or an error) before the phase they end in: their
  # waiters run uncached. The entry is not stored.
  @spec close_open_fills(map() | nil) :: :ok
  def close_open_fills(%{decisions: decisions}) when is_map(decisions) do
    for {_key, {:fill, %{flight: {flight_key, leader}}}} <- decisions,
        do: Flight.abandon(flight_key, leader)

    :ok
  end

  def close_open_fills(_exchange), do: :ok

  # ── the response cache (spec 062 S3) ─────────────────────────────────

  # The innermost pipeline's Implementation is a cache around Upstream,
  # and its request side went on: the upstream would be called now. A hit
  # answers instead, as the pipeline's own answer (`own: true`, so its
  # After and the outer response sides run on it) and recorded as the
  # cache's; a miss leaves a fill in the exchange's decisions for the
  # response side (`record_pivot/3`) and the door (`response_fill/1`).
  defp look_up_response(request, applied, last) do
    cache = pivot(last).cache
    ex = exchange(request)
    tenant = Map.get(last, :tenant_id) || Map.get(request, :tenant_id)
    decision_key = {pipeline_id(last) || "", {:cache, cache.id}}

    facts = %{
      tenant: tenant,
      store_tenant: store_tenant(ex, tenant),
      ref: ResponseLookup.ref(cache, pipeline_id(last)),
      vars: Map.get(request, :pipeline_vars) || %{},
      steps: Map.get(ex.steps || %{}, top_scope_key(last), %{}),
      environment: TenantVars.environment(request),
      dry_run?: store_dry_run?(ex, Map.get(ex, :dry_run?) == true or cache.dry_run?),
      ignore_cache?: Map.get(ex, :ignore_cache?) == true
    }

    {decision, info} = ResponseLookup.decide(cache, request, facts)

    outcome = response_cache_outcome(cache, decision, info)
    applied = List.update_at(applied, -1, &put_cache_outcome(&1, outcome))

    case decision do
      {:hit, entry} ->
        summary = %{
          status: :respond,
          answer: ResponseLookup.hit_answer(entry, cache),
          error: nil,
          pipeline_id: pipeline_id(last),
          step_id: cache.id,
          handled_by: nil,
          own: true,
          answered_by: "cache"
        }

        applied = List.update_at(applied, -1, &Map.put(&1, :result, summary))
        {Map.put(request, :pipeline_result, summary), applied}

      decision ->
        {put_request_decision(request, decision_key, decision), applied}
    end
  end

  defp response_cache_outcome(cache, decision, info) do
    cache_info = ResponseLookup.info(decision, info)

    %{
      id: cache.id,
      path: cache.path,
      section: :flow,
      side: :request,
      phase: :request,
      plugin: nil,
      type: :cache,
      outcome: cache_status(cache_info.status),
      summary: %{},
      error: nil,
      cache: cache_info
    }
  end

  defp put_cache_outcome(applied, outcome),
    do: Map.update(applied, :step_outcomes, [outcome], &(&1 ++ [outcome]))

  defp put_request_decision(request, key, decision) do
    state = Map.get(request, :pipeline_state) || %{}
    decisions = state |> Map.get(:decisions, %{}) |> Map.put(key, decision)
    Map.put(request, :pipeline_state, Map.put(state, :decisions, decisions))
  end

  # At the response head of a pipeline whose response cache is filling:
  # the response rules (FR-030, A3) and `store_when`. A response they
  # refuse is sent as it is and not kept; one they keep is marked for the
  # door (`response_fill/1`), which stores it when its body has ended.
  #
  # With `status_header`, every response that went to the upstream says
  # what the cache did: `miss` (kept), or `bypass` (not looked up, as for
  # an `Authorization` request or a key that does not resolve, or refused,
  # as a 500 or a `Set-Cookie` is). A request the cache never applies to (a
  # method it does not keep, no store to use) gets none.
  defp check_response_fill(st, pipeline, index) do
    case pivot(pipeline) do
      %{cache: %{} = cache} ->
        key = {pipeline_id(pipeline) || "", {:cache, cache.id}}

        case Map.get(st.ex.decisions, key) do
          {:response_fill, fill} ->
            check_response_fill(st, cache, key, fill, index)

          {:bypass, reason} when reason not in ["method", "unavailable"] ->
            put_cache_status(st, cache, "bypass")

          _none ->
            st
        end

      _none ->
        st
    end
  end

  defp check_response_fill(st, cache, key, fill, index) do
    response = st.msg || %{}

    case ResponseLookup.refusal(cache, response, %{request: st.ex.request, vars: st.ex.vars}) do
      nil ->
        st = put_st_decision(st, key, {:response_fill, %{fill | active?: true}})
        # A refill after `skip_lookup_when` was not looked up: a bypass,
        # as its outcome says, though it is kept.
        put_cache_status(st, cache, if(fill.reason, do: "bypass", else: "miss"))

      reason ->
        with {flight_key, leader} <- fill.flight, do: Flight.abandon(flight_key, leader)
        Store.count_bypass(fill.tenant, fill.ref)

        st
        |> put_st_decision(key, {:done, "bypass"})
        |> put_cache_status(cache, "bypass")
        |> add_outcomes(index, [
          %{
            id: cache.id,
            path: cache.path,
            section: :flow,
            side: :response,
            phase: :response,
            plugin: nil,
            type: :cache,
            outcome: :bypass,
            summary: %{},
            error: nil,
            cache: %{status: "bypass", reason: reason}
          }
        ])
    end
  end

  defp put_st_decision(st, key, decision),
    do: %{st | ex: %{st.ex | decisions: Map.put(st.ex.decisions, key, decision)}}

  defp put_cache_status(st, %{response: %{status_header: true}}, status),
    do: put_status_header(st, status)

  defp put_cache_status(st, _cache, _status), do: st

  # Named as a hit's (`ResponseLookup.hit_answer/2`): one spelling whatever the status.
  defp put_status_header(st, status) do
    response = st.msg || %{}

    headers =
      HeaderUtils.put_header_case_insensitive(
        Map.get(response, :headers) || %{},
        "x-cache-status",
        status
      )

    %{st | msg: Map.put(response, :headers, headers)}
  end

  @doc """
  The response-cache fills of an exchange whose response the door should
  keep (spec 062 S3): those the response head accepted. The door stores
  each when the body has ended (`Store.ResponseFill.store/2`), or
  abandons it (`abandon_response_fills/1`).
  """
  @spec response_fills(map() | nil) :: [map()]
  def response_fills(%{decisions: decisions}) when is_map(decisions) do
    fills = for {_key, {:response_fill, %{active?: true} = fill}} <- decisions, do: fill

    # The body observers of holding steps ride the same tee
    # (`Store.ResponseFill`): a Response cache step's fill is one
    # (`Store.FillObserver`).
    observers =
      for {_key, {:body_observer, %{local?: false} = observer}} <- decisions, do: observer

    fills ++ observers
  end

  def response_fills(_exchange), do: []

  @doc """
  Feeds the body observers a holding step's Close asked for on an answer
  made on the request side (`local?`, `observe_body/3`; a Response cache
  step's fill among them) `body`, the answer's body as the door serves it
  before the response steps' body phase: the body as it reached the
  Close, since no step above a Close works on the body
  (`Pipelines.FlowCheck`). Returns the exchange without them.
  """
  @spec store_local_fills(map() | nil, binary() | Alternera.Plugin.Body.t()) :: map() | nil
  def store_local_fills(%{decisions: decisions} = exchange, body) when is_map(decisions) do
    {observers, kept} =
      Map.split_with(decisions, &match?({_key, {:body_observer, %{local?: true}}}, &1))

    for {_key, {:body_observer, observer}} <- observers,
        do: ResponseFill.observe_whole(observer, body)

    %{exchange | decisions: kept}
  end

  def store_local_fills(exchange, _body), do: exchange

  @doc "Whether the exchange has a response-cache fill the door must give the held body to."
  @spec response_fill?(map() | nil) :: boolean()
  def response_fill?(exchange), do: response_fills(exchange) != []

  @doc """
  Abandons every response-cache fill of an exchange that ended without a
  stored response: waiters run uncached.
  """
  #
  # Safe to call more than once and after a fill was stored: a flight ends
  # only for the leader that leads it (`Flight`), so a second call, or one
  # after `ResponseFill.store/2` completed it, changes nothing. The doors
  # rely on that and call it on every way out.
  @spec abandon_response_fills(map() | nil) :: :ok
  def abandon_response_fills(%{decisions: decisions} = exchange) when is_map(decisions) do
    for {_key, {:response_fill, %{flight: {flight_key, leader}}}} <- decisions,
        do: Flight.abandon(flight_key, leader)

    # A body observer whose body no door finished ends here, aborted
    # (`ResponseFill.abandon/2`); one a door finished or aborted is not
    # called again (its `once`).
    for {_key, {:body_observer, observer}} <- decisions,
        do: ResponseFill.abandon(observer, "abandoned")

    # A step whose Close never ran gives what it holds back too.
    release_holds(exchange, :not_sent)
    :ok
  end

  def abandon_response_fills(_exchange), do: :ok

  defp record_container(frame, node, outcome, extra) do
    entry =
      Map.merge(
        %{
          id: node.id,
          path: node.path,
          section: frame.section,
          side: phase_side(frame.phase),
          phase: frame.phase,
          plugin: nil,
          type: node.type,
          outcome: outcome,
          summary: %{},
          error: nil
        },
        extra
      )

    if outcome == :disabled and not head_phase?(frame) do
      frame
    else
      %{frame | outcomes: [entry | frame.outcomes]}
    end
  end

  # ── one step ───────────────────────────────────────────────────────────

  defp visit_step(%{disabled: true} = step, frame) do
    frame =
      if head_phase?(frame),
        do: record(frame, outcome(step, frame, :disabled, %{}, nil)),
        else: frame

    {:cont, frame}
  end

  # A step that could not be prepared (`Runner.Prepare`: its plugin is not
  # installed or is switched off, refuses its stored settings, raised in
  # `load/1`, or a name it reads, an API definition or a registry schema,
  # could not be resolved) never runs. It fails under its error policy, in
  # the head phase where its outcome is recorded: a gate (Validate API, a
  # rate limit, Pass client identity, a Script check) that cannot run must
  # not let the exchange through as though it had passed. Only a step whose
  # policy is `continue` is skipped, recorded `:unavailable`, as an explicit
  # opt-out; a body phase visits it again and goes on, the head having
  # decided. A step the head never visited, in a choice that waited for the
  # body (`visit_choice/2`'s `:unvisited_by_head?`), is judged in the body
  # phase instead.
  defp visit_step(%{error: [_ | _] = errors} = step, frame) do
    message = Enum.join(errors, "; ")

    first_visit? = head_phase?(frame) or Map.get(frame, :unvisited_by_head?, false)

    cond do
      not first_visit? ->
        {:cont, frame}

      Map.get(step, :policy, :fail) == :continue ->
        {:cont, record(frame, outcome(step, frame, :unavailable, %{}, message))}

      true ->
        fail_step(
          step,
          frame,
          step_error(
            step,
            frame,
            "step_unavailable",
            "the step could not be prepared and did not run: " <> message
          )
        )
    end
  end

  defp visit_step(step, frame) do
    directives = Map.get(frame.ex, :directives, %{})

    case Fill.skipping(step, directives) do
      nil -> visit_part(step, frame, Fill.skipping_part(step, directives))
      {key, value} -> {:cont, record_configured_skip(step, frame, key, value)}
    end
  end

  # One run of a step that runs in both phases skipped by a Configuration
  # step (`Runner.Fill.skipping_part/2`): the phase of that run is left
  # out. A skipped head run is recorded skipped there, and the body run's
  # outcome replaces it (`StepOutcomes`); a skipped body run leaves the
  # head run's outcome as the step's. In On error or a For each, which run
  # a step in one phase, a run left out is recorded skipped.
  defp visit_part(step, frame, nil) do
    if not head_phase?(frame) and not one_phase?(frame) and carried(step, frame) == {:ok, :failed},
      do: {:cont, frame},
      else: visit_unskipped(step, frame)
  end

  defp visit_part(step, frame, {part, key, value}) do
    if part_phase?(part, frame) do
      if part == :head or frame.handler? or iteration?(frame) do
        summary = %{reason: "a Configuration step set #{key} to #{value}", left_out: "#{part}"}
        {:cont, record(frame, outcome(step, frame, :skipped, summary, nil))}
      else
        {:cont, frame}
      end
    else
      visit_unskipped(step, frame)
    end
  end

  defp part_phase?(:head, frame), do: head_phase?(frame)
  defp part_phase?(:body, frame), do: not head_phase?(frame)

  # Skipped by a Configuration step (`Runner.Fill.skipping/2`): recorded
  # once, in the head phase, as a disabled step is. The step asks for its
  # side's head phase (`asks_for?/3`), so a Call reaching it walks its
  # callee there too; a For each walks its callee in one phase only, and
  # records it there.
  defp record_configured_skip(step, frame, key, value) do
    if head_phase?(frame) or frame.handler? or iteration?(frame) do
      reason = "a Configuration step set #{key} to #{value}"
      record(frame, outcome(step, frame, :skipped, %{reason: reason}, nil))
    else
      frame
    end
  end

  defp visit_unskipped(step, frame) do
    case phase_context(step, frame) do
      nil ->
        cond do
          frame.handler? ->
            {:cont, record(frame, outcome(step, frame, :skipped, %{reason: "not_in_phase"}, nil))}

          head_phase?(frame) ->
            {:cont, record(frame, outcome(step, frame, :skipped, %{}, nil))}

          Map.has_key?(step, :stranded) ->
            {:cont, record(frame, outcome(step, frame, :skipped, %{reason: step.stranded}, nil))}

          true ->
            {:cont, frame}
        end

      context ->
        run_step(step, context, frame)
    end
  end

  # The step's context for the frame's phase, or nil when it does not run
  # there. An any-phase step (Respond, Fail) runs in either phase of its
  # side inside a catch or On error. A step built by hand (not by
  # `prepare/2`) has its context worked out here.
  defp phase_context(step, frame) do
    phase = frame.phase

    cond do
      phase in step_needs(step) ->
        step_context(step, phase, frame)

      frame.handler? and phase_free?(step) ->
        step_context(step, phase, frame)

      # A For each runs its callee in one phase (`for_each_item/5`), so the
      # Return, Fail and variable steps run in that one.
      iteration?(frame) and phase_free?(step) ->
        step_context(step, phase, frame)

      # A called pipeline's phase-neutral step runs in the first phase its
      # Call step runs in for the exchange (`run_callee/4`), once. So does
      # one that answers or fails wherever the walk reaches it (Return,
      # Respond, Fail) placed on the head, when that first phase is the
      # body phase (a Call that follows a body step there, a script's
      # `pipeline.call` in that phase): the walk never reaches it on the
      # head, and the steps before it ran.
      Map.get(frame, :call_entry?) == true and entry_step?(step, phase) ->
        step_context(step, phase, frame)

      true ->
        nil
    end
  end

  # A callee's step its call's entry phase runs (`phase_context/2`).
  defp entry_step?(step, phase) do
    is_map_key(Map.get(step, :contexts, %{}), phase) and
      (Map.get(step, :neutral?) == true or
         (Map.get(step, :any_phase?) == true and missed_head?(step, phase)))
  end

  # Whether a step placed on its side's head is walked in that side's body
  # phase.
  defp missed_head?(step, :request_body), do: step_needs(step) == [:request]
  defp missed_head?(step, :response_body), do: step_needs(step) == [:response]
  defp missed_head?(_step, _phase), do: false

  # A step that runs in whichever phase of its side a catch or On error
  # handles the error in: one that answers or fails (Respond, Fail) and one
  # that reads no body and writes only variables (`Plugin.Signature.neutral?/1`).
  defp phase_free?(step),
    do: Map.get(step, :any_phase?) == true or Map.get(step, :neutral?) == true

  defp step_needs(%{needs: needs}), do: needs

  defp step_needs(%{module: module, opts: opts} = step)
       when is_atom(module) and not is_nil(module),
       do: StepKinds.requirements(module, opts, Map.get(step, :adapter))

  defp step_needs(_step), do: []

  defp step_context(step, phase, frame) do
    case Map.get(step, :contexts) do
      %{^phase => context} ->
        context

      _ ->
        if StepKinds.phase?(step.module, phase) do
          Prepare.context(
            pipeline_identity(frame.pipeline),
            Map.get(step, :path),
            Map.get(step, :id),
            phase,
            {frame.section, phase_side(phase)}
          )
        end
    end
  end

  defp run_step(step, context, frame) do
    timeout_ms = Map.get(step, :timeout_ms, @default_timeout_ms)
    budget_us = budget_left(frame)
    call_us = call_left_us(frame)

    cond do
      budget_us <= 0 ->
        error =
          step_error(
            step,
            frame,
            "deadline",
            "the pipeline's deadline was spent before this step"
          )

        fail_step(step, frame, error)

      call_us != nil and call_us <= 0 ->
        error =
          step_error(
            step,
            frame,
            "deadline",
            "the Request step that made this call had no time left for this step"
          )

        fail_step(step, frame, error)

      left_out_of_simulation?(step, frame) ->
        error =
          step_error(
            step,
            frame,
            "simulation",
            "this step reaches outside, and the simulation does not let it"
          )

        fail_step(step, frame, error)

      true ->
        run_step_within(step, context, frame, timeout_ms, min(budget_us, call_us || budget_us))
    end
  end

  # A step that reaches outside the proxy (a queue, a command, a Camel route)
  # is out of the simulation's rules, so in a run it fails unless the
  # simulation lets that step through. One whose calls come back in at the
  # proxy's own door (`calls_through_proxy?/0`) meets the rules there.
  defp left_out_of_simulation?(%{side_effect?: true, through_proxy?: false} = step, frame) do
    case Simulated.of(Map.get(exchange_request(frame) || %{}, :auth_info)) do
      nil ->
        false

      simulated ->
        not SimulationHook.step_allowed?(
          simulated,
          pipeline_id(frame.pipeline),
          Map.get(step, :id)
        )
    end
  end

  defp left_out_of_simulation?(_step, _frame), do: false

  # The time a Request step's call has left to answer in, in microseconds,
  # or nil for an exchange that is not one (`call_deadline`). It bounds a
  # step's time left as the pipeline's budget does, so a step that would run
  # past it fails here, as `deadline`, while the call still waits: its
  # exchange is answered and recorded, and the calling step sees which step
  # it was.
  defp call_left_us(%{ex: %{call_deadline: deadline}}) when is_integer(deadline),
    do: (deadline - System.monotonic_time(:millisecond)) * 1000

  defp call_left_us(_frame), do: nil

  defp run_step_within(step, context, frame, timeout_ms, budget_us) do
    time_left_ms = min(timeout_ms, max(div(budget_us, 1000), 1))

    # A dry run reaches the pipelines a step calls through the exchange.
    # The step a preview plays runs for real all the same.
    dry_run? =
      Map.get(context, :play?) != true and
        (Map.get(context, :dry_run?) == true or Map.get(frame.ex, :dry_run?) == true)

    frame = if dry_run?, do: %{frame | ex: Map.put(frame.ex, :dry_run?, true)}, else: frame

    {recorded, frame} =
      if dry_run?, do: recorded_output(step, context, frame), else: {:none, frame}

    case recorded do
      {:missing, ordinal} ->
        fail_step(step, frame, no_stub_error(step, frame, ordinal))

      recorded ->
        step
        |> with_recorded(recorded)
        |> run_step_ready(context, frame, timeout_ms, time_left_ms, dry_run?)
    end
  end

  # What a step is told of its pipeline's body limit. 0 holds up to the
  # instance's ceiling: a step told 0 would read an answer without end.
  @doc false
  @spec step_body_max_bytes(map()) :: pos_integer() | nil
  def step_body_max_bytes(pipeline) do
    case Map.get(pipeline, :body_max_bytes) do
      0 -> HeldDiskBudget.body_max_bytes()
      limit -> limit
    end
  end

  # The tenant's variables, read before the step's own time starts. They are
  # most often in memory; in a connection's process a read of the database
  # ends with the step's time (`Alternera.StepWait`) and comes off it.
  defp run_step_ready(%{tenant_vars?: true} = step, context, frame, timeout_ms, left_ms, dry_run?) do
    if PhasePlace.inline?() do
      started = System.monotonic_time(:microsecond)
      read = tenant_vars_within(context, step, frame, left_ms)
      us = System.monotonic_time(:microsecond) - started
      frame = charge(frame, us)

      case read do
        {:ok, context} ->
          [timeout, left] = for ms <- [timeout_ms, left_ms], do: max(ms - div(us, 1000), 1)
          run_step_told(step, context, frame, timeout, left, dry_run?)

        {:error, message} ->
          spent = %{us: us, reductions: 0, outside: nil, memory: nil, claimed: nil}

          settle(
            {:failed, step_error(step, frame, "timeout", message), frame},
            step,
            frame,
            left_ms < timeout_ms,
            spent
          )
      end
    else
      context = with_tenant_vars(context, step, frame)
      run_step_told(step, context, frame, timeout_ms, left_ms, dry_run?)
    end
  end

  defp run_step_ready(step, context, frame, timeout_ms, time_left_ms, dry_run?),
    do: run_step_told(step, context, frame, timeout_ms, time_left_ms, dry_run?)

  defp tenant_vars_within(context, step, frame, left_ms) do
    {:ok, StepWait.within(left_ms, fn -> with_tenant_vars(context, step, frame) end)}
  rescue
    error in StepWait.TimeoutError -> {:error, Exception.message(error)}
  end

  defp run_step_told(step, context, frame, timeout_ms, time_left_ms, dry_run?) do
    context =
      context
      |> Map.merge(%{
        time_left_ms: time_left_ms,
        call_depth: Map.get(frame.ex, :call_depth, 0),
        body_max_bytes: step_body_max_bytes(frame.pipeline),
        error: frame.ex.error,
        call_pipeline: call_handler(step, frame),
        provisional?: provisional?(frame),
        dry_run?: dry_run?,
        test_run?: Map.get(frame.ex, :test_run?) == true,
        call_answers: if(dry_run?, do: call_answers(frame)),
        # The outputs a later step reads, or all of them for the step whose
        # body output is its pipeline's result: a step that must read a
        # body to give it as an output (Request's spooled response) reads
        # it only then.
        outputs_read: outputs_read(step),
        guards: Map.get(frame.ex, :guards, []),
        # The exchange's environment, nil for the default one.
        environment_id: Map.get(frame.ex, :store_environment),
        # The one a gate (Throttle, Circuit breaker) keeps its state for:
        # the exchange's, or a draft's own space (`Store.Scope.gates/2`).
        gate_environment_id:
          Scope.gates(Map.get(frame.ex, :store_scope), Map.get(frame.ex, :store_environment)),
        owner: flight_owner(frame),
        exchange_request: exchange_request(frame),
        plugin: Map.get(step, :module),
        # The hold's spool options in a body phase that spools
        # (`run_body/6`'s `spool:`), for a step that writes its body to a
        # file of its own (`Plugin.Host.open_body_spool/2`); nil elsewhere.
        body_spool: Map.get(frame, :spool)
      })
      |> with_store_scope(frame.ex)
      |> with_ignore_cache(frame.ex)
      |> with_recorded_refusal(step, frame, dry_run?)
      |> with_carried(step, frame)
      |> with_one_phase(frame)
      |> with_body_declared(frame)

    # The step reads the parts as the exchange holds them before it runs: a
    # Request step builds its call from them (`SecretParts.of_call/4`), and
    # what the step itself is about to write is not in its call.
    context =
      context
      |> Map.put(:secrets, Map.get(frame.ex, :secrets, []))
      |> Map.put(:directives, Map.get(frame.ex, :directives, %{}))

    # Before the step's outcome: a step that failed half-way may have
    # written what it meant to.
    frame = note_secret_parts(frame, step, context)

    # A peak or a claim a step before this one left unread is not this step's.
    _ = HeapPeak.take()
    _ = BodyClaim.take_noted()
    # What an enclosing step added outside the BEAM before it ran this one
    # (a pipeline call's) is its own, and goes back to it afterwards.
    outer_outside = Reductions.take_outside()
    reductions = Reductions.now()
    started = System.monotonic_time(:microsecond)
    # Only what this step builds is kept for its body.
    _left_over = JsonDoc.take_built()

    {outcome, called} =
      step
      |> call_step(context, frame)
      |> keep_built_docs(frame, JsonDoc.take_built())
      |> pop_called()

    elapsed_us = System.monotonic_time(:microsecond) - started
    reductions = Reductions.now() - reductions
    memory = HeapPeak.take()
    claimed = BodyClaim.take_noted()
    outside = Reductions.take_outside()
    Reductions.put_outside(outer_outside)

    # A call step's callee charged its own steps to the same budget, and
    # so did the pipelines a script called (`pipeline.call`). Their
    # reductions are their steps' too.
    {charged_us, own_reductions} =
      if construct(step) in [:call, :for_each],
        do: {0, 0},
        else: {elapsed_us - called.us, max(reductions - called.reductions, 0)}

    frame = charge(frame, charged_us)
    # The steps a call step ran took their own work outside the BEAM, so
    # what is left is the call step's, nothing in practice.
    outside = if construct(step) in [:call, :for_each], do: nil, else: outside
    OutsideWork.count(outside)

    spent = %{
      us: charged_us,
      reductions: own_reductions,
      outside: outside,
      memory: memory,
      claimed: claimed
    }

    outcome
    |> refresh_upstream_url()
    |> charge_outcome(spent)
    |> overrun(step, frame, elapsed_us, timeout_ms, time_left_ms)
    |> settle(step, frame, time_left_ms < timeout_ms, spent)
  end

  # The JSON documents the step built for the bodies it read go into the
  # exchange (`json_docs`), for the steps after it to read through. A body
  # the step replaced loses its document (and a `:not_json` verdict,
  # `index_always/2`), so the old bytes are not held for it: the frame
  # `before` the step holds the body the documents were kept for, and a
  # body no step changed is the very same term after it, so telling the
  # two apart compares no bytes. A document built over the new body is
  # checked against it once (`JsonDoc.reads?/2`).
  defp keep_built_docs(outcome, before, built) do
    case outcome do
      {:applied, frame, out} ->
        {:applied, with_built_docs(frame, before, built), out}

      {:skip, frame, out} ->
        {:skip, with_built_docs(frame, before, built), out}

      {:respond, answer, frame, out} ->
        {:respond, answer, with_built_docs(frame, before, built), out}

      {:return, value, frame, out} ->
        {:return, value, with_built_docs(frame, before, built), out}

      {:failed, error, frame} ->
        {:failed, error, with_built_docs(frame, before, built)}

      other ->
        other
    end
  end

  defp with_built_docs(%{ex: ex} = frame, before, built) do
    kept = Map.get(ex, :json_docs) || %{}

    if kept == %{} and built == %{} do
      frame
    else
      docs =
        Enum.reduce([:request_body, :response_body], kept, fn kind, docs ->
          body = current_body(frame, kind)

          docs =
            if body === current_body(before, kind), do: docs, else: Map.delete(docs, kind)

          case built do
            %{^kind => doc} ->
              if JsonDoc.reads?(doc, body), do: Map.put(docs, kind, doc), else: docs

            _none ->
              docs
          end
        end)

      ex = Enum.reduce(built, ex, fn {kind, doc}, ex -> note_indexed(ex, kind, doc) end)
      %{frame | ex: Map.put(ex, :json_docs, docs)}
    end
  end

  # The body a document is kept for: the phase's own as the frame holds
  # it, the request body the exchange kept otherwise.
  defp current_body(%{phase: kind} = frame, kind), do: Map.get(frame, :body)
  defp current_body(%{ex: ex}, kind), do: Map.get(ex, kind)

  # A side's documents leave with its body: after the response body phase
  # the body goes to the client, and a request body the exchange does not
  # keep for the response takes its document with it.
  defp drop_json_doc(exchange, kind) do
    case Map.get(exchange, :json_docs) do
      %{^kind => _doc} = docs -> Map.put(exchange, :json_docs, Map.delete(docs, kind))
      _none -> exchange
    end
  end

  # A step that moved the request's target, or changed its scheme, changed
  # where the door sends it: a later step reads that in `upstream_url`
  # (`Alternera.UpstreamUrl`), not the site's upstream the door seeded.
  defp refresh_upstream_url({:applied, %{phase: :request, msg: %{} = request} = frame, out}),
    do: {:applied, %{frame | msg: UpstreamUrl.refresh(request)}, out}

  defp refresh_upstream_url(outcome), do: outcome

  defp outputs_read(%{result?: true}), do: :all
  defp outputs_read(step), do: Map.get(step, :reads_of)

  # The request phase runs provisionally while `Pipelines.BodyMatch` decides
  # from the head whether the body must be read: its result may be thrown
  # away and the phase run again on the body (FR-057).
  defp provisional?(%{phase: :request, msg: %{body_match: :assumed}}), do: true
  defp provisional?(_frame), do: false

  defp pop_called({:applied, frame, %{called_us: us, called_reductions: reductions} = out}),
    do:
      {{:applied, frame, Map.drop(out, [:called_us, :called_reductions])},
       %{us: us, reductions: reductions}}

  defp pop_called(outcome), do: {outcome, %{us: 0, reductions: 0}}

  # The step's own time goes on its outcome (`time_us`) as well as off the
  # budget: what it charged, so a call step records 0 and the steps it
  # called record theirs, and a script's `pipeline.call`s are not counted
  # twice. Summing every outcome of an exchange therefore gives its step
  # time (`Pipelines.StepOutcomes.step_time/1`). Its reductions
  # (`Plugin.Provisional.Reductions`) are counted the same way, a Script's sandbox
  # process's included.
  defp charge_outcome({:applied, frame, out}, spent),
    do: {:applied, charge(frame, spent.us), put_spent(out, spent)}

  defp charge_outcome({:skip, frame, out}, spent),
    do: {:skip, charge(frame, spent.us), put_spent(out, spent)}

  defp charge_outcome({:respond, answer, frame, out}, spent),
    do: {:respond, answer, charge(frame, spent.us), put_spent(out, spent)}

  defp charge_outcome({:return, value, frame, out}, spent),
    do: {:return, value, charge(frame, spent.us), put_spent(out, spent)}

  defp charge_outcome({:failed, error, frame}, spent),
    do: {:failed, error, charge(frame, spent.us)}

  defp put_spent(out, %{us: us, reductions: reductions} = spent) do
    out
    |> Map.put(:time_us, us)
    |> Map.put(:reductions, reductions)
    |> put_outside(spent)
    |> put_memory(spent)
    |> put_claimed(spent)
    |> put_largest_record()
  end

  # The step's work outside the BEAM (`Plugin.Provisional.Reductions.add_outside/2`):
  # its time and what ran it, beside the reductions it is missing from.
  defp put_outside(out, %{outside: %{us: us, kinds: kinds}}),
    do: out |> Map.put(:outside_us, us) |> Map.put(:outside, kinds)

  defp put_outside(out, _spent), do: out

  # The largest record a Script run per record from a file mapped
  # (`largest_record_bytes`), its claim being fixed whatever the body: off
  # the plugin's summary, beside what the step reserved.
  defp put_largest_record(%{summary: %{largest_record_bytes: n} = summary} = out)
       when is_integer(n) do
    %{out | summary: Map.delete(summary, :largest_record_bytes)}
    |> Map.put(:largest_record_bytes, n)
  end

  defp put_largest_record(out), do: out

  # What the step reserved on the held-bytes budget (`Pipelines.BodyClaim`):
  # the memory factor, the bytes it came to and how long the step waited
  # in line for them; nothing for a step that reserved nothing.
  defp put_claimed(out, %{claimed: %{factor: factor, bytes: bytes, wait_ms: wait_ms}}) do
    out
    |> Map.put(:memory_factor, factor)
    |> Map.put(:memory_claim_bytes, bytes)
    |> then(&if(wait_ms > 0, do: Map.put(&1, :memory_claim_wait_ms, wait_ms), else: &1))
  end

  defp put_claimed(out, _spent), do: out

  # The most memory the step's process reached and the limit it ran
  # under (`Plugin.Provisional.HeapPeak`), for a step that ran in a
  # process of its own: one on a body over the inline threshold, a
  # Request, a Script call.
  defp put_memory(out, %{memory: %{peak_bytes: peak, limit_bytes: limit}}) do
    out
    |> Map.put(:memory_peak_bytes, peak)
    |> then(&if(limit, do: Map.put(&1, :memory_limit_bytes, limit), else: &1))
  end

  defp put_memory(out, _spent), do: out

  # A step that ran past its time has its result discarded: `timeout` when
  # its own timeout was the limit, `deadline` when the pipeline's budget was.
  defp overrun({:failed, _error, _frame} = failed, _step, _frame0, _elapsed, _timeout, _left),
    do: failed

  defp overrun(outcome, step, frame, elapsed_us, timeout_ms, time_left_ms) do
    if elapsed_us > time_left_ms * 1000 do
      type = if time_left_ms < timeout_ms, do: "deadline", else: "timeout"

      message =
        "the step took #{div(elapsed_us, 1000)} ms, over its #{time_left_ms} ms" <>
          if(type == "deadline", do: " (the pipeline's deadline)", else: "")

      {:failed, step_error(step, frame, type, message), frame}
    else
      outcome
    end
  end

  # What a step's call came to, recorded and handed to the walk under the
  # step's policy. A `timeout` failure while the budget was the limit is
  # the deadline's.
  defp settle({:applied, frame, out}, _step, _frame0, _budget_bound?, _us),
    do: {:cont, record(frame, out)}

  defp settle({:skip, frame, out}, _step, _frame0, _budget_bound?, _us),
    do: {:cont, record(frame, out)}

  defp settle({:respond, answer, frame, out}, _step, _frame0, _budget_bound?, _us),
    do: {:respond, answer, record(frame, out)}

  defp settle({:return, value, frame, out}, _step, _frame0, _budget_bound?, _us),
    do: {:return, value, record(frame, out)}

  defp settle({:failed, %Error{type: "timeout"} = error, failed}, step, frame, true, spent),
    do:
      fail_step(
        step,
        keep_indexed(frame, failed),
        %{error | type: "deadline"},
        spent,
        nested_call(failed, step)
      )

  defp settle({:failed, error, failed}, step, frame, _budget_bound?, spent),
    do: fail_step(step, keep_indexed(frame, failed), error, spent, nested_call(failed, step))

  # A failed step goes on from the frame before it, but a body it scanned
  # was scanned: the verdict (`note_indexed/3`, `index_always/2` before
  # the step) stays for the execution's Body index, which would otherwise
  # say "not indexed" of a body found not to be JSON.
  defp keep_indexed(%{ex: ex} = frame, %{ex: %{indexed: %{} = indexed}}),
    do: %{frame | ex: Map.put(ex, :indexed, indexed)}

  defp keep_indexed(frame, _failed), do: frame

  # A Call step whose callee failed recorded its calling outcome, with the
  # callee's outcomes, on the frame it failed with (FR-072, the `:error`
  # of `run_callee_flow/5`). The failed outcome `fail_step/5` records in its place
  # keeps them: what ran, the inputs and the request the call found, and
  # which pipeline it called and whether as a draft, so the callee's row is written
  # (`CalledExecutions`) and the flow shows the step that failed.
  @nested_call_keys [:calls, :inputs, :call_request, :call_context]
  @callee_summary_keys [:pipeline_id, :pipeline_name, :pipeline_revision, :draft_run, :draft_save]

  defp nested_call(%{outcomes: outcomes}, step) when is_list(outcomes) do
    id = Map.get(step, :id)

    outcomes
    |> Enum.find(&(is_map(&1) and Map.get(&1, :id) == id and is_list(Map.get(&1, :calls))))
    |> case do
      nil ->
        %{}

      called ->
        called
        |> Map.take(@nested_call_keys)
        |> Map.put(:callee, Map.take(Map.get(called, :summary) || %{}, @callee_summary_keys))
    end
  end

  defp nested_call(_failed, _step), do: %{}

  # A failed step is logged, emitted and recorded; under `continue` the walk
  # goes on with the frame as it was before the step. `spent` is the time it
  # ran and its reductions, nil for a step that never started (the deadline
  # was spent).
  defp fail_step(step, frame, %Error{} = error, spent \\ nil, nested \\ %{}) do
    error = with_error_detail(error, frame)
    log_failure(step, frame, error)
    {callee, nested} = Map.pop(nested, :callee, %{})

    # The time a failed step waited on its calls stays outbound time
    # (`StepOutcomes.outbound_time/1`), and the calls stay on the step,
    # each with the exchange the forward side recorded it under, when it
    # took the call.
    summary =
      callee
      |> Map.merge(error.summary || %{})
      |> then(&if(error.outbound_us, do: Map.put(&1, :outbound_us, error.outbound_us), else: &1))
      |> then(&if(error.calls, do: Map.put(&1, :calls, error.calls), else: &1))

    out =
      step
      |> outcome(frame, :failed, summary, error.message)
      |> Map.put(:error_type, error.type)
      |> Map.merge(nested)
      |> then(&if(spent, do: put_spent(&1, spent), else: &1))

    frame = record(frame, out) |> put_carry(step, :failed)

    if continues?(step, error, frame),
      do: {:cont, frame},
      else: {:error, error, frame}
  end

  defp continues?(step, error, frame),
    do: Map.get(step, :policy, :fail) == :continue and not body_refusal?(error, frame)

  # Whether `error` refuses the body in a run that never bypasses (a
  # source trigger's message run, `no_bypass?`): over its size or not held
  # (`Unheld`, `within_cap/3`), or past a step's memory limit in a body
  # phase, where the body is what the step loaded. Such a run never goes
  # on past one as if the step had done its work: not by a step's
  # `continue` (`continues?/3`), nor by a catch that continues, returns or
  # answers 2xx or 3xx (`caught/4`).
  defp body_refusal?(%Error{type: type}, %{ex: %{no_bypass?: true}} = frame) do
    type in ["body_too_large", "body_unavailable"] or
      (type == "memory_limit" and frame.phase in [:request_body, :response_body])
  end

  defp body_refusal?(_error, _frame), do: false

  # The error answer's detail level the exchange's Configuration steps set
  # so far, over the request's environment's (`error_detail`, the last to
  # set it winning, `merge_directives/1`, `EnvironmentSettings`), stamped on a failing step's error so every
  # door's answer to it reads it
  # (`fail_closed_answer/3`). A failure that already carries one keeps it:
  # a called pipeline's step failing is stamped where it failed, then
  # fails the Call step, and the exchange's directives are the same.
  defp with_error_detail(%Error{error_detail: nil} = error, frame) do
    case get_in(frame, [:ex, :directives, :error_detail]) do
      nil -> error
      level -> %{error | error_detail: level}
    end
  end

  defp with_error_detail(%Error{} = error, _frame), do: error

  defp step_error(step, frame, type, message, status \\ nil, opts \\ []) do
    Error.new(type, message,
      step_id: Map.get(step, :id),
      pipeline_id: pipeline_id(frame.pipeline),
      status: status,
      step: failed_step(step, frame),
      retry_after_ms: Keyword.get(opts, :retry_after_ms)
    )
  end

  # The failed step as the error names it (`error.step`), so a handler in
  # another pipeline, which reads no step of this one, can say which.
  defp failed_step(step, frame) do
    %{
      "id" => Map.get(step, :id),
      "plugin" => Map.get(step, :plugin),
      "description" => Map.get(step, :description),
      "pipeline_id" => pipeline_id(frame.pipeline),
      "pipeline_name" => Map.get(frame.pipeline, :name) || Map.get(frame.pipeline, :pipeline_name)
    }
  end

  defp budget_left(frame) do
    Map.get(frame.ex.budgets, frame.budget_key, frame.deadline_ms * 1000)
  end

  defp charge(frame, elapsed_us) do
    left = budget_left(frame) - elapsed_us
    %{frame | ex: %{frame.ex | budgets: Map.put(frame.ex.budgets, frame.budget_key, left)}}
  end

  # The constructs the runner runs itself (`Pipelines.Constructs`); every
  # other step is a plugin's.
  defp call_step(step, context, frame) when not is_map_key(step, :construct),
    do: call_step(with_construct(step), context, frame)

  defp call_step(%{construct: :call} = step, context, frame) do
    deadline = step_deadline(context)
    step |> call_pipeline(context, frame) |> settle_written(step, frame, deadline)
  end

  defp call_step(%{construct: :for_each} = step, context, frame) do
    deadline = step_deadline(context)
    step |> for_each(context, frame) |> settle_written(step, frame, deadline)
  end

  defp call_step(%{construct: :async} = step, context, frame),
    do: async_start(step, context, frame)

  defp call_step(%{construct: :close} = step, _context, frame), do: close(step, frame)

  defp call_step(%{construct: pivot} = step, _context, frame)
       when pivot in [:continue, :upstream],
       do: pivot_misplaced(step, frame)

  defp call_step(step, context, frame) when frame.phase in [:request, :response],
    do: call_head(step, context, frame)

  defp call_step(step, context, frame), do: call_body(step, context, frame)

  # A Call or For each whose To rows wrote a path of a body held in a file
  # left the edit's document (`body_after/4`): written out as a body step's
  # is (`settle_body/4`), by the deadline its time left set as it started.
  defp settle_written({:applied, %{body: %JsonDoc{}}, _out} = result, step, frame, deadline),
    do: settle_body(result, step, frame, deadline)

  defp settle_written(result, _step, _frame, _deadline), do: result

  defp step_deadline(context),
    do: System.monotonic_time(:millisecond) + Map.get(context, :time_left_ms, @default_timeout_ms)

  # ── head phases ────────────────────────────────────────────────────────

  # A step that waits on I/O (`run_in_task: true`, the Request step) and makes
  # no promise to return in time (`task_of_its_own?/3`) runs in a
  # task of its own, so its timeout stops it instead of discarding a late
  # result: at the step's time left the task is killed, and what it held
  # (the call's socket) closes with it. The task is linked to nothing, so a
  # crash fails the step and nothing else; `$callers` names this process,
  # so the task sees what the exchange's process sees (the test sandbox
  # included).
  #
  # A body step whose body is over the inline threshold
  # (`BodyStorage.inline_threshold/0`, 64 KiB) runs in such a task too, under
  # a heap limit sized from the body (`heap_limit_words/3`), so a step that
  # parses or copies a large body is stopped (`memory_limit`) instead of
  # growing the exchange's process. A Script step is left inline: its call
  # already runs in a limited process of its own (`Plugins.Script.Sandbox`).
  #
  # The body and the bodies in the step's view are `Plugin.Body` handles
  # until here: they are read where the step runs (`run_materialized/3`),
  # and a file-backed one always runs the step in a task, so the exchange's
  # process never holds a spooled body; the task claims room for the
  # bodies it loads from the held-bytes budget first (`run_claimed/3`,
  # `Pipelines.BodyClaim`). A step whose plugin says
  # `body_handles: true` (the Request step) gets them as handles, unread: it
  # reads what it needs itself (`Plugin.Location.read/2`).
  # Whether a step ran in this process since `forget_step_ran/0`: the
  # evaluator asks after a compiled module crashed, to tell a crash before
  # any step (safe to run the cascade again, interpreted) from one after a
  # step may have reached outside (never run again).
  @step_ran_key :alternera_pipelines_step_ran

  @doc false
  def forget_step_ran, do: Process.delete(@step_ran_key)

  @doc false
  @spec step_ran?() :: boolean()
  def step_ran?, do: Process.get(@step_ran_key) == true

  defp invoke(step, phase, args, context) do
    Process.put(@step_ran_key, true)
    heap = heap_limit_words(step, phase, args)

    if task_of_its_own?(step, args, context) or heap != nil or
         holds_file?(loaded(step, phase, args)) or unstoppable_here?(step, args, context),
       do: invoke_in_task(step, phase, args, context, heap),
       else: invoke_watched(step, phase, args, context)
  end

  # A step declared `run_in_task: true` that also promises to return in time
  # (`inline?`) needs no task to be stopped in: a language step whose script
  # calls no pipeline and lists no store. Asked again on the settings a Configuration step
  # filled in, in any process.
  defp task_of_its_own?(step, args, context) do
    Map.get(step, :run_in_task?) == true and
      (Map.get(step, :inline?) != true or filled_unstoppable?(step, args, context))
  end

  # A phase that runs in the connection's own process reached a step that
  # did not promise to return in time (`PhasePlace`), or one that did and
  # gets large values to work on: it gets a task, which its timeout can end.
  # One that stops itself (`stoppable?`) promises nothing by that: a Script
  # that calls a pipeline runs it in the process that asked.
  defp unstoppable_here?(step, args, context) do
    PhasePlace.inline?() and
      (Map.get(step, :inline?) != true or PhasePlace.large_values?(context) or
         filled_unstoppable?(step, args, context))
  end

  # The step promised on the settings it was prepared with; one whose plugin
  # decides by them (`inline?/1`) and that a Configuration step has filled in
  # is asked again on those it runs with.
  defp filled_unstoppable?(%{fill: %{}, module: module} = step, [_arg, opts, _context], context) do
    with true <- function_exported?(module, :inline?, 1),
         {:ok, filled, _adapter} when filled != opts <-
           Fill.opts(step, opts, Map.get(context, :directives, %{})) do
      not StepKinds.inline?(module, filled)
    else
      _as_prepared -> false
    end
  end

  defp filled_unstoppable?(_step, _args, _context), do: false

  # An inline step under the watchdog (`Pipelines.StepWatchdog`): armed
  # with its time left before the call and disarmed after, in a process
  # that may be killed; a step still running when its time is up ends
  # with the process, and the owner answers for it
  # (`killed_step_stop/2`). Nothing is armed where a kill would take a
  # connection or a page, nor for a step that stops itself.
  #
  # A claim on the held-bytes budget it makes waits at most a second and
  # half its time (`BodyClaim.put_inline_wait/1`): this process may carry
  # other exchanges. In a connection's process the step's other waits end
  # with its time (`Alternera.StepWait`).
  #
  # A step that gave up its task (`task_of_its_own?/3`) keeps what the task
  # gave it, in any process: the time as the limit of its waits, since no
  # watchdog ends a `stoppable?` step, and the task's longer wait for room,
  # for which this process would have waited as well.
  defp invoke_watched(step, phase, args, context) do
    time_left = Map.get(context, :time_left_ms, @default_timeout_ms)
    was_task? = Map.get(step, :run_in_task?) == true

    waited =
      if was_task?,
        do: BodyClaim.put_step_wait(time_left),
        else: BodyClaim.put_inline_wait(time_left)

    try do
      case StepWatchdog.arm(step, phase, context) do
        nil ->
          if was_task? or PhasePlace.inline?(),
            do: StepWait.within(time_left, fn -> run_materialized(step, phase, args) end),
            else: run_materialized(step, phase, args)

        armed ->
          try do
            run_materialized(step, phase, args)
          after
            StepWatchdog.disarm(armed)
          end
      end
    after
      BodyClaim.restore_wait(waited)
    end
  end

  # The plugin's call on its arguments read into binaries. A body step that
  # returns the very body it was given hands back the handle it came as, so
  # a spooled body no step changed is never copied back.
  defp run_materialized(%{body_handles?: true} = step, phase, [body | rest])
       when phase in [:request_body, :response_body],
       do: run_plugin(step, phase, [Body.wrap(body) | rest])

  defp run_materialized(%{body_handles?: true} = step, phase, args),
    do: run_plugin(step, phase, args)

  # A step whose signature names neither reads nor writes of its phase's
  # body (one that follows the body step before it, a neutral one) gets it
  # as the handle it is, unread: its plugin hands it back untouched
  # (`Plugin.CallAdapter`), so a body held past the number for an
  # all-handle pipeline is never read for it. So does a step that reads a
  # spooled body only at paths and never writes it (`handed?/3`): each
  # path read is made from the file (`Plugin.Location`).
  #
  # A step whose plugin says `own_body_handle: true` (Script) gets its own
  # body, held in a file, as the handle, and reads it itself; the rest of
  # its view is read for it.
  defp run_materialized(step, phase, [body | rest])
       when phase in [:request_body, :response_body] and not is_nil(body) do
    cond do
      not reads_own_body?(step, phase) or handed?(step, phase, body) ->
        run_read(step, phase, body, rest, Body.wrap(body))

      own_handle?(step, body) ->
        run_read(step, phase, body, rest, body)

      true ->
        run_read(step, phase, body, rest)
    end
  end

  defp run_materialized(step, phase, args) do
    read = Enum.map(args, &materialize_context(&1, step, nil, nil))
    result = run_plugin(step, phase, read)
    rehome_built_docs(Enum.zip(read, args))
    result
  end

  defp own_handle?(step, body), do: Map.get(step, :own_body_handle?) == true and Body.file?(body)

  defp run_read(step, phase, body, rest, read \\ nil) do
    read = read || materialize(body)
    rest_read = Enum.map(rest, &materialize_context(&1, step, body, read))
    result = step |> run_plugin(phase, [read | rest_read]) |> same_body(read, body)
    rehome_built_docs([{read, body} | Enum.zip(rest_read, rest)])
    result
  end

  # A document a step built over a body read for it from a handle
  # (`materialize/1`) is put back on the handle, so that the runner, which
  # keeps the handle, finds it for the next step (`keep_built_docs/3`).
  # `pairs` are the step's arguments as it got them and as the runner
  # held them.
  defp rehome_built_docs(pairs) do
    handles =
      Enum.flat_map(pairs, fn
        {read, held} when is_binary(read) and is_tuple(held) ->
          [{read, held}]

        {%{view: %{} = read}, %{view: %{} = held}} ->
          for key <- [:request_body, :response_body],
              is_binary(Map.get(read, key)) and is_tuple(Map.get(held, key)),
              do: {Map.fetch!(read, key), Map.fetch!(held, key)}

        _other ->
          []
      end)

    if handles != [] do
      for {kind, doc} <- JsonDoc.take_built() do
        JsonDoc.note_built(kind, JsonDoc.on_handle(doc, handles))
      end
    end

    :ok
  end

  # Whether the step reads or writes its phase's body (`Prepare`'s
  # `view_bodies`); one prepared without the list does.
  defp reads_own_body?(step, phase) do
    case Map.get(step, :view_bodies, :all) do
      :all -> true
      bodies -> phase in bodies
    end
  end

  # A spooled body the step reads and writes only at paths (`Prepare`'s
  # `path_only_bodies`): it gets the handle, each path read claims only
  # the value it reads, and a path write edits the body over its file
  # (`Plugin.Location.write/3`), which `settle_body/4` writes out after it.
  #
  # Another phase's body in the step's view (`view_handed?/3`: the request
  # body a response step reads, the response an Implementation builds) is
  # handed only when the step reads it alone, at paths: what a step leaves
  # there is not settled (`settle_body/4` writes its own phase's body), so
  # an edit's document must never be left in it.
  #
  # A step that edits its own body only through its JSON document
  # (`json_doc?`, `Plugin.json_doc?/2`) is handed it as well.
  defp handed?(step, key, body),
    do:
      (key in Map.get(step, :path_only_bodies, []) or Map.get(step, :json_doc?, false)) and
        Body.file?(body)

  defp view_handed?(step, key, body),
    do: key in Map.get(step, :path_read_bodies, []) and Body.file?(body)

  # The arguments as the step will hold them: its phase's body only when it
  # reads it (`reads_own_body?/2`), and neither its own nor its view's
  # bodies it is handed (`handed?/3`).
  defp loaded(step, phase, [body | rest]) when phase in [:request_body, :response_body] do
    own = if reads_own_body?(step, phase) and not handed?(step, phase, body), do: body
    [own | Enum.map(rest, &unhanded(&1, step, phase))]
  end

  defp loaded(step, phase, args), do: Enum.map(args, &unhanded(&1, step, phase))

  defp unhanded(%{view: %{} = view} = context, step, phase) do
    view =
      Enum.reduce([:request_body, :response_body], view, fn key, view ->
        held = Map.get(view, key)

        handed =
          if key == phase, do: handed?(step, key, held), else: view_handed?(step, key, held)

        if handed, do: Map.put(view, key, nil), else: view
      end)

    %{context | view: view}
  end

  defp unhanded(other, _step, _phase), do: other

  # The step's plugin through its adapter (`Plugin.CallAdapter`): its own
  # opts, and beside them the adapter's data Prepare kept (`step.adapter`).
  # A step a Configuration step may fill runs on its filled opts
  # (`Runner.Fill`), or fails `not_configured` without them.
  defp run_plugin(step, phase, [arg, opts, context]) do
    case Fill.opts(step, opts, Map.get(context, :directives, %{})) do
      {:ok, opts, adapter} -> CallAdapter.run(step.module, phase, arg, opts, adapter, context)
      {:error, _type, _message} = failure -> failure
    end
  rescue
    error in UnresolvedVariableError -> {:error, UnresolvedVariableError.type(), error.message}
    error in StepWait.TimeoutError -> {:error, "timeout", Exception.message(error)}
  end

  defp materialize(body) when is_tuple(body), do: Body.read(body)
  defp materialize(body), do: body

  defp materialize_context(%{view: %{} = view} = context, step, body, read),
    do: %{context | view: materialize_view(view, step, body, read)}

  defp materialize_context(other, _step, _body, _read), do: other

  # The view's bodies read too, but for those the step is handed
  # (`view_handed?/3`); the step's own body, which the view carries as well,
  # only once.
  defp materialize_view(view, step, body, read) do
    Enum.reduce([:request_body, :response_body], view, fn key, view ->
      case Map.get(view, key) do
        ^body when is_tuple(body) and is_binary(read) ->
          view |> Map.put(key, read) |> doc_in_memory(key, body, read)

        ^body when is_tuple(body) ->
          Map.put(view, key, read)

        held when is_tuple(held) ->
          if view_handed?(step, key, held), do: view, else: materialize_held(view, key, held)

        _ ->
          view
      end
    end)
  end

  defp materialize_held(view, key, held) do
    text = Body.read(held)
    view |> Map.put(key, text) |> doc_in_memory(key, held, text)
  end

  # The view's document for a body now read into memory reads it there
  # (`JsonDoc.in_memory/2`): the view's body is the text from here on.
  defp doc_in_memory(view, key, held, text) do
    case Location.docs(view) do
      %{^key => doc} = docs ->
        if JsonDoc.reads?(doc, held),
          do: Map.put(view, :json_docs, Map.put(docs, key, JsonDoc.in_memory(doc, text))),
          else: view

      _none ->
        view
    end
  end

  defp same_body({:ok, read, summary}, read, given), do: {:ok, given, summary}
  defp same_body({:ok, read, summary, extras}, read, given), do: {:ok, given, summary, extras}
  defp same_body(result, _read, _given), do: result

  defp holds_file?(args) do
    Enum.any?(args, fn
      body when is_tuple(body) -> Body.file?(body)
      %{view: %{} = view} -> Body.file?(view.request_body) or Body.file?(view.response_body)
      _ -> false
    end)
  end

  defp invoke_in_task(step, phase, args, context, heap) do
    wait = Map.get(context, :time_left_ms, @default_timeout_ms)
    pdict = SettingsCache.instance_pdict_entries()

    # The task's peak is metered from here, so a task killed at its limit
    # still leaves it (`Plugin.Provisional.HeapPeak`): only under a heap
    # limit, a step on a body over the inline threshold. A Request's task
    # on a small exchange is not; a Script's sandbox meters itself.
    meter = if heap, do: HeapPeak.start()
    {args, relay} = relayed_calls(args, step, heap)
    # Each part once (`StepParcel`): the send copies a shared one per place.
    parcel = StepParcel.pack(args)

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        HeapPeak.watch(meter, self())
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        if heap, do: limit_heap(heap)
        BodyClaim.put_step_wait(wait)
        args = StepParcel.unpack(parcel)
        outcome = step |> run_claimed(phase, args) |> packed_outcome(args)
        HeapPeak.done(meter)
        # The step's reductions were spent here, and a Script's sandbox
        # reported its own to this process, not to the one measuring; so
        # did its peak. The JSON documents it built go to the exchange's
        # process too.
        {{Reductions.now(), Reductions.take_outside()}, {HeapPeak.take(), BodyClaim.take_noted()},
         outcome, JsonDoc.take_built()}
      end)

    deadline = System.monotonic_time(:millisecond) + wait
    {yielded, relay} = await_step(task, deadline, relay)
    yielded = yielded || Task.shutdown(task, :brutal_kill)
    flush_relayed(relay)
    HeapPeak.note(HeapPeak.stop(meter), heap && heap * :erlang.system_info(:wordsize))

    case yielded do
      {:ok,
       {{reductions, outside}, {noted, claimed}, {:raised, kind, reason, stacktrace}, _built}} ->
        # Raised, thrown or exited in the task: re-raised here, so the
        # caller reports it as it reports an inline step's.
        Reductions.add_elsewhere(reductions)
        Reductions.note_outside(outside)
        HeapPeak.note(noted)
        BodyClaim.note(claimed)
        :erlang.raise(kind, reason, stacktrace)

      {:ok, {{reductions, outside}, {noted, claimed}, {:returned, result}, built}} ->
        Reductions.add_elsewhere(reductions)
        Reductions.note_outside(outside)
        HeapPeak.note(noted)
        BodyClaim.note(claimed)
        Enum.each(built, fn {kind, doc} -> JsonDoc.note_built(kind, doc) end)
        result |> StepParcel.unpack_result(args) |> adopt_relayed(relay)

      {:exit, :killed} when heap != nil ->
        bytes = heap * :erlang.system_info(:wordsize)
        mib = div(bytes, 1_048_576)
        # The VM killed it past its limit: the trace ends a collection
        # before (`Plugin.Provisional.HeapPeak`).
        HeapPeak.note(bytes, bytes)

        Logger.error(
          "Pipeline step #{inspect(Map.get(step, :id))} (#{step.plugin}) passed its " <>
            "memory limit of #{mib} MiB in #{phase} and was stopped"
        )

        {:error, "memory_limit", "the step was stopped at its memory limit of #{mib} MiB"}

      {:exit, reason} ->
        Logger.error(
          "Pipeline step #{inspect(Map.get(step, :id))} (#{step.plugin}) exited: " <>
            inspect(reason, limit: 10)
        )

        {:error, "crashed", "the step's process exited: #{inspect(reason, limit: 5)}"}

      nil ->
        {:error, "timeout", "the step was stopped after #{wait} ms"}
    end
  end

  defp packed_outcome({:returned, result}, args),
    do: {:returned, StepParcel.pack_result(result, args)}

  defp packed_outcome(raised, _args), do: raised

  # `Task.yield/2` that also answers the step's relayed `pipeline.call`s
  # (`relayed_calls/3`) until the step's time is up: `{yielded, relay}`,
  # `yielded` as `Task.yield/2` gives it, `relay` with the state the calls
  # left. A call that raises here takes the task down with it, and the
  # step fails as one that raised.
  defp await_step(%Task{ref: ref} = task, deadline, relay) do
    relay_ref = if relay, do: elem(relay, 0)
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {{:ok, result}, relay}

      {:DOWN, ^ref, :process, _pid, reason} ->
        {{:exit, reason}, relay}

      {^relay_ref, :pipeline_call, from, target, time_left_ms} when relay_ref != nil ->
        relay =
          try do
            serve_call(relay, from, target, time_left_ms)
          catch
            kind, reason ->
              Task.shutdown(task, :brutal_kill)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end

        await_step(task, deadline, relay)
    after
      left -> {nil, relay}
    end
  end

  # A call the task asked for after `await_step/3` stopped waiting, its
  # time up: the task is gone and nobody answers it, so it leaves this
  # process's mailbox, which may serve the connection for a long time.
  defp flush_relayed(nil), do: :ok

  defp flush_relayed({ref, _step, _state} = relay) do
    receive do
      {^ref, :pipeline_call, _from, _target, _time_left_ms} -> flush_relayed(relay)
    after
      0 -> :ok
    end
  end

  # A step that loads bodies (`run_materialized/3`) claims what it will
  # hold from the instance's held-bytes budget first, here in the task
  # that will hold them (`Pipelines.BodyClaim`): its plugin's memory
  # factor (`Plugin.memory_factor/1`, `step.memory_factor`, the default
  # without one) times the bytes of every body it loads, inline or
  # spooled. A step that
  # takes handles (`body_handles: true`) reads what it needs itself and
  # claims through the plugin host when it reads a path
  # (`Plugin.Host.claim_held_bytes/2`).
  #
  # A claim the budget cannot take waits in the budget's line (smaller
  # claims may pass a head during its first second), for up to `BodyClaim.wait_ms/0` of the step's time (at
  # most half of it, set on the task by `invoke_in_task/5` with
  # `BodyClaim.put_step_wait/1`, so a claim the plugin host makes for the step
  # waits no longer either), then fails the step as `memory_limit`, the instance's load: 503 with a
  # `Retry-After` on the request side, 502 on the response side. A claim
  # larger than the whole budget never fits and fails at once as the
  # body's size (`body_too_large`, 413 or 502). Either way nothing was
  # read; the budget logs a refusal itself, once a second, so this adds no
  # line.

  defp run_claimed(%{body_handles?: true} = step, phase, args),
    do: run_caught(step, phase, args)

  # A plugin with a heap of its own (the Script sandbox) claims for all it
  # takes in itself (`Plugin.Host.claim_held_bytes/2`).
  defp run_claimed(%{module: module} = step, phase, args)
       when is_atom(module) and not is_nil(module) do
    if StepAnalysis.own_heap?(module),
      do: run_caught(step, phase, args),
      else: run_loading_claimed(step, phase, args)
  end

  defp run_claimed(step, phase, args), do: run_loading_claimed(step, phase, args)

  defp run_loading_claimed(step, phase, args) do
    loaded = loaded_bytes(loaded(step, phase, args))

    case BodyClaim.claim(loaded, BodyClaim.wait_left(), Map.get(step, :memory_factor)) do
      {:ok, nil} ->
        run_caught(step, phase, args)

      {:ok, claim} ->
        try do
          run_caught(step, phase, args)
        after
          BodyClaim.release(claim)
        end

      {:error, refusal} ->
        {:returned, {:claim_refused, refusal}}
    end
  end

  # The bytes of every body the step loads, each once: its own and the
  # bodies of its view.
  defp loaded_bytes(args) do
    args
    |> Enum.flat_map(fn
      body when is_tuple(body) -> [body]
      %{view: %{} = view} -> [view.request_body, view.response_body]
      _other -> []
    end)
    |> Enum.filter(&Body.is_body/1)
    |> Enum.map(&Body.wrap/1)
    |> Enum.uniq()
    |> Enum.map(&Body.size/1)
    |> Enum.sum()
  end

  # A refused claim (`run_claimed/3`) as the step's error: a claim over
  # the whole budget is the body's size, any other the instance's load.
  defp claim_refused(step, frame, refusal) do
    answer = BodyClaim.answer(refusal.kind, frame.phase)
    message = BodyClaim.message(refusal, "the step")

    step_error(step, frame, answer.type, message, answer.status,
      retry_after_ms: answer[:retry_after_ms]
    )
  end

  defp run_caught(step, phase, args) do
    {:returned, run_materialized(step, phase, args)}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  # A side whose pipelines say `always` (`json_index/1`) has its body's
  # JSON document built before its first body step, read or not, when the
  # body says it is JSON (`json_type?/1`); `auto` leaves it to the first
  # step that reads a path (`Plugin.Location`). The scan runs in a task
  # under the step heap limit for the body's size, as a spooled body path
  # read's does, and within the step's time left, which the step then runs
  # on less what the scan took (`spent/2`). A body that is not JSON
  # is kept as such (`JsonDoc.not_json/1`), so the next steps do not scan it again
  # (`keep_built_docs/3` drops it with the body); a scan stopped at its
  # time or memory limit keeps nothing, and the next step tries again.
  defp index_always(%{phase: kind, body: body} = frame, time_left_ms)
       when kind in [:request_body, :response_body] and not is_nil(body) do
    docs = Map.get(frame.ex, :json_docs) || %{}

    if Map.fetch!(json_index(frame.ex), kind) == :always and json_type?(frame.content_type) and
         not indexed?(Map.get(docs, kind), body) do
      case build_doc(body, time_left_ms) do
        {:ok, doc} -> put_json_doc(frame, kind, doc)
        :not_json -> put_json_doc(frame, kind, JsonDoc.not_json(body))
        :error -> frame
      end
    else
      frame
    end
  end

  defp index_always(frame, _time_left_ms), do: frame

  # The step's time left after `index_always/2` scanned its body: the scan
  # ran on the step's time, so the step has what is left of it.
  defp spent(%{time_left_ms: left} = context, ms) when is_integer(left) and ms > 0,
    do: %{context | time_left_ms: max(left - ms, 1)}

  defp spent(context, _ms), do: context

  defp indexed?(nil, _body), do: false
  defp indexed?(verdict, body), do: JsonDoc.reads?(verdict, body)

  defp put_json_doc(%{ex: ex} = frame, kind, doc) do
    ex = note_indexed(ex, kind, doc)
    %{frame | ex: Map.put(ex, :json_docs, Map.put(Map.get(ex, :json_docs) || %{}, kind, doc))}
  end

  # A body whose index a step or the runner built in this exchange
  # (`:indexed`, by body): `:json`, or `:not_json` for a body the scan
  # found is not JSON, a JSON one winning. The execution records it
  # (`note_body_index/1`).
  defp note_indexed(ex, kind, doc) do
    verdict = if match?({:not_json, _source}, doc), do: :not_json, else: :json

    Map.update(ex, :indexed, %{kind => verdict}, fn indexed ->
      Map.update(indexed, kind, verdict, &if(&1 == :json, do: :json, else: verdict))
    end)
  end

  defp json_type?(type) when is_binary(type) do
    type = HeaderUtils.lower_value(type)
    String.contains?(type, "json") and not String.contains?(type, "ndjson")
  end

  defp json_type?(_type), do: false

  defp build_doc(body, time_left_ms) do
    handle = Body.wrap(body)
    size = Body.size(handle)
    words = StepHeap.max_words(size)

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        limit_heap(words)
        JsonDoc.open(handle)
      end)

    case Task.yield(task, max(time_left_ms, 0)) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, doc}} ->
        # On the runner's own term rather than the copy the task sent back,
        # so that later checks find the same binary and compare no bytes.
        {:ok, %{doc | source: handle}}

      {:ok, {:error, :not_json}} ->
        Logger.warning(
          "A #{size}-byte body whose content type says JSON is not JSON; it is not indexed"
        )

        :not_json

      {:exit, :killed} ->
        Logger.warning(
          "Indexing a #{size}-byte JSON body passed its memory limit of " <>
            "#{div(words * :erlang.system_info(:wordsize), 1_048_576)} MiB"
        )

        :error

      {:exit, reason} ->
        Logger.error("Indexing a #{size}-byte JSON body failed: #{inspect(reason, limit: 10)}")
        :error

      nil ->
        Logger.warning(
          "Indexing a #{size}-byte JSON body was stopped at the step's time left of " <>
            "#{time_left_ms} ms; the step runs without it"
        )

        :error
    end
  end

  # The VM checks the limit when the process collects garbage; `kill: true`
  # stops it there. The body counts against it (`include_shared_binaries`),
  # one byte per byte against 16 words per byte, so it never trips on its
  # own.
  defp limit_heap(words) do
    Process.flag(:max_heap_size, %{
      size: words,
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    })
  end

  # Sized from every body the step will hold: its own and, for a response
  # step that reads the exchange, the request body kept for the response.
  defp heap_limit_words(step, phase, [body | rest])
       when phase in [:request_body, :response_body] and Body.is_body(body) do
    own =
      if reads_own_body?(step, phase) and not handed?(step, phase, body),
        do: Body.size(Body.wrap(body)),
        else: 0

    size = own + kept_request_bytes(step, phase, rest)

    if size > BodyStorage.inline_threshold() and not StepAnalysis.own_heap?(step.module),
      do: StepHeap.max_words(size),
      else: nil
  end

  defp heap_limit_words(_step, _phase, _args), do: nil

  defp kept_request_bytes(step, :response_body, [_opts, %{view: %{request_body: body}}])
       when Body.is_body(body) do
    if view_handed?(step, :request_body, body), do: 0, else: Body.size(Body.wrap(body))
  end

  defp kept_request_bytes(_step, _phase, _rest), do: 0

  # A streaming step's start (`CallAdapter.stream_init/3`, its `call/3`). A
  # tenant-variable reference that does not resolve
  # (`Plugin.UnresolvedVariableError`, raised wherever the plugin resolves
  # it) is the step's failure of type `unresolved_variable`, not a crash, as
  # in `run_plugin/3`.
  defp stream_start(step, context, frame) do
    case Fill.opts(step, step.opts, Map.get(context, :directives, %{})) do
      {:ok, opts, adapter} ->
        CallAdapter.stream_init(step.module, opts, Map.put(context, :adapter, adapter))

      {:error, _type, _message} = failure ->
        failure
    end
  rescue
    error in UnresolvedVariableError -> {:error, UnresolvedVariableError.type(), error.message}
  catch
    # The plugin's start (`call/3`) raised, threw or exited: the step fails
    # `crashed`, as a held step's crash does, and planning does not raise.
    kind, reason ->
      exchange_id = exchange_id(frame)

      Logger.error(
        "Pipeline step #{inspect(Map.get(step, :step_id) || Map.get(step, :id))} " <>
          "(#{step.plugin}) crashed starting its body stream for exchange " <>
          "#{exchange_id || "unknown"}:\n" <>
          Exception.format(kind, reason, __STACKTRACE__),
        exch_id: exchange_id,
        trace_id: trace_hex(frame)
      )

      {:error, "crashed", caught_message(kind, reason, __STACKTRACE__)}
  end

  # ── steps that reach outside, in a preview ─────────────────────────────

  # The step a preview plays ran for real: its summary carries `played`,
  # what the preview saves (`Pipelines.SavedStepOutputs.entry/2`), and the
  # plugin's `record` leaves the extras. A dry-run step with a saved output
  # writes the saved writes, and its summary carries `saved_output`, what
  # the preview shows of it, stale when the call it resolves now differs.
  defp outside(result, %{side_effect?: true} = step, %{play?: true}),
    do: played(result, step)

  # A run that answers calls by what they are: the step's dry run built its
  # call (`:built_call`), and the answer to it goes on as a saved output
  # does. A step waiting for the body phase has built none yet.
  defp outside(
         result,
         %{side_effect?: true} = step,
         %{dry_run?: true, call_answers: answers} = context
       )
       when is_function(answers, 3) and elem(result, 0) in [:cont, :ok] do
    case pop_built_call(result) do
      {:deferred, result} ->
        result

      {built, result} ->
        case answers.(step, built, context) do
          {:ok, entry} ->
            outside(result, Map.put(step, :saved, entry), %{context | call_answers: nil})

          {:error, type, message} ->
            {:error, type, message}
        end
    end
  end

  # A pipeline test's stub the step does not take (`"failure"`) fails the
  # step as the live call would, in place of the dry run's result; a dry
  # run that itself failed (a variable it could not resolve) keeps its own
  # failure.
  defp outside(
         result,
         %{side_effect?: true, saved: %{"failure" => %{} = failure} = entry} = step,
         %{dry_run?: true}
       )
       when elem(result, 0) in [:cont, :ok],
       do: stub_failure(failure, entry, step)

  defp outside(
         result,
         %{side_effect?: true, saved: %{} = entry} = step,
         %{dry_run?: true} = context
       ),
       do: result |> with_saved(entry, step, Map.get(context, :tenant_id)) |> with_attempts(entry)

  defp outside(result, _step, _context), do: result

  defp pop_built_call({:cont, message, %{summary: %{} = summary} = extras}) do
    {built, summary} = pop_built(summary)
    {built, {:cont, message, %{extras | summary: summary}}}
  end

  defp pop_built_call({:ok, body, %{} = summary}) do
    {built, summary} = pop_built(summary)
    {built, {:ok, body, summary}}
  end

  defp pop_built_call({:ok, body, %{} = summary, extras}) do
    {built, summary} = pop_built(summary)
    {built, {:ok, body, summary, extras}}
  end

  defp pop_built_call(result), do: {nil, result}

  defp pop_built(%{deferred: true} = summary), do: {:deferred, summary}
  defp pop_built(summary), do: Map.pop(summary, :built_call)

  defp played({:cont, message, %{} = extras}, step) do
    {record, extras} = Map.pop(extras, :record)
    summary = Map.get(extras, :summary, %{})

    {:cont, message,
     Map.put(extras, :summary, Map.put(summary, :played, played_entry(step, extras, record)))}
  end

  defp played({:ok, body, %{} = summary, %{} = extras}, step) do
    {record, extras} = Map.pop(extras, :record)
    entry = played_entry(step, Map.put(extras, :summary, summary), record)
    {:ok, body, Map.put(summary, :played, entry), extras}
  end

  defp played(result, _step), do: result

  defp played_entry(step, extras, record) do
    summary = Map.get(extras, :summary, %{})

    %{
      plugin: step.plugin,
      fingerprint: Map.get(summary, :fingerprint),
      writes: Map.get(extras, :writes, []),
      summary: summary,
      record: record
    }
  end

  # The failure a stub stands for (`Plugins.Request.replay_failure/2`), as
  # the step's own `{:error, type, message, extra}` leaves the call adapter:
  # the outputs its To rows pick, every attempt's call, and the attempts in
  # the step's summary.
  defp stub_failure(%{type: type, message: message, extra: extra}, entry, step) do
    calls = attempt_calls(entry)

    rows =
      case step do
        %{adapter: %{targets: rows}} when is_list(rows) -> rows
        _no_rows -> []
      end

    extra =
      case Targets.selected(rows, Map.get(extra, :outputs) || %{}) do
        selected when selected == %{} -> Map.delete(extra, :outputs)
        selected -> Map.put(extra, :outputs, selected)
      end

    {:error, type, message,
     Map.merge(extra, %{calls: calls, summary: %{attempts: length(calls)}})}
  end

  # A pipeline test's stubbed step says how many attempts it took and what
  # each was answered, as a live step's summary does. A preview's saved or
  # recorded output is one call, shown under `saved_output`.
  defp with_attempts({:cont, message, %{} = extras}, %{"attempted" => _} = entry),
    do: {:cont, message, Map.put(extras, :summary, put_attempts(extras[:summary] || %{}, entry))}

  defp with_attempts({:ok, body, %{} = summary}, %{"attempted" => _} = entry),
    do: {:ok, body, put_attempts(summary, entry)}

  defp with_attempts({:ok, body, %{} = summary, %{} = extras}, %{"attempted" => _} = entry),
    do: {:ok, body, put_attempts(summary, entry), extras}

  defp with_attempts(result, _entry), do: result

  defp put_attempts(summary, entry) do
    calls = attempt_calls(entry)
    Map.merge(summary, %{attempts: length(calls), calls: calls})
  end

  # One call per attempt: the stubs the step's retry passed, then the one
  # it ended on.
  defp attempt_calls(entry) do
    (Map.get(entry, "attempted") || [])
    |> Kernel.++([entry])
    |> Enum.with_index(1)
    |> Enum.map(fn {stub, attempt} ->
      request = get_in(stub, ["record", "request"]) || %{}

      %{
        attempt: attempt,
        method: Map.get(request, "method"),
        url: Map.get(request, "url"),
        status: get_in(stub, ["record", "response", "status"])
      }
    end)
  end

  defp with_saved({:cont, message, %{} = extras}, entry, step, tenant_id) do
    summary = Map.get(extras, :summary, %{})
    {writes, summary} = saved_writes(entry, step, summary, tenant_id)
    {values, summary} = saved_values(entry, summary)
    extras = extras |> Map.put(:summary, summary) |> put_present(:values, values)
    {:cont, message, if(writes == [], do: extras, else: Map.put(extras, :writes, writes))}
  end

  defp with_saved({:ok, body, %{} = summary}, entry, step, tenant_id) do
    {writes, summary} = saved_writes(entry, step, summary, tenant_id)
    {values, summary} = saved_values(entry, summary)
    extras = if writes == [], do: %{}, else: %{writes: writes}
    extras = put_present(extras, :values, values)
    if extras == %{}, do: {:ok, body, summary}, else: {:ok, body, summary, extras}
  end

  # A `call/3` step's body phase answers with its extras (`writes`, maybe
  # empty): the saved writes take their place.
  defp with_saved({:ok, body, %{} = summary, %{} = extras}, entry, step, tenant_id) do
    {writes, summary} = saved_writes(entry, step, summary, tenant_id)
    {values, summary} = saved_values(entry, summary)
    extras = if writes == [], do: extras, else: Map.put(extras, :writes, writes)
    {:ok, body, summary, put_present(extras, :values, values)}
  end

  defp with_saved(result, _entry, _step, _tenant_id), do: result

  # A saved output replays into the step's current To rows (FR-073, the
  # rows `Plugin.CallAdapter.extras/2` parsed): from the response its call got
  # (`record`), as the rows now say, so a row changed since the call writes
  # where it now points. A record whose body
  # was cut or is not text gives the writes saved with it instead.
  defp saved_writes(entry, step, summary, tenant_id) do
    shown = SavedStepOutputs.shown(entry, summary, tenant_id)

    writes =
      case replayed_writes(entry, step) do
        {:ok, writes} ->
          writes

        :none ->
          case SavedStepOutputs.writes(entry) do
            {:ok, writes} -> writes
            _not_kept -> []
          end
      end

    {writes, Map.put(summary, :saved_output, shown)}
  end

  defp replayed_writes(
         %{"record" => %{"response" => %{"status" => status} = response}},
         %{adapter: %{targets: rows}}
       )
       when is_list(rows) do
    case Map.get(response, "body") do
      %{"text" => text, "truncated" => false} ->
        values = %{"status" => status, "headers" => record_headers(response)}

        writes =
          Enum.flat_map(rows, fn row ->
            value =
              if row.output == "body",
                do: replay_body(text, row.to),
                else: Targets.pick(row, values)

            if is_nil(value), do: [], else: [{row.to, value}]
          end)

        {:ok, writes}

      _cut_or_binary ->
        :none
    end
  end

  defp replayed_writes(_entry, _step), do: :none

  # A saved record's response headers (`[[name, value], …]`) as a live run
  # reads a head's headers (`Location.headers/1`): lower-case names, a
  # header sent more than once as its values joined with `", "`. An entry
  # that is not a name and a value is left out.
  defp record_headers(response) do
    pairs =
      for [name, value] <- List.wrap(Map.get(response, "headers")),
          is_binary(name),
          do: {name, value}

    Location.headers(%{headers: pairs})
  end

  # The step's outputs (`Plugin.StepOutputs`) from the response its
  # saved call got (decision 2A): the status, the headers and the body
  # text, JSON when it is, as a live run keeps them. A body that was cut or
  # is not text is left out, and the summary's `saved_output` says so
  # (`body_output: false`); a redacted one reads as the marker it holds.
  defp saved_values(
         %{"record" => %{"response" => %{"status" => status} = response}},
         summary
       ) do
    values = %{"status" => status, "headers" => record_headers(response)}

    case Map.get(response, "body") do
      %{"text" => text, "truncated" => false} when is_binary(text) ->
        {Map.put(values, "body", replay_body(text, nil)), summary}

      _cut_or_binary ->
        {values, put_in_saved(summary, :body_output, false)}
    end
  end

  defp saved_values(_entry, summary), do: {nil, summary}

  defp put_in_saved(%{saved_output: %{} = shown} = summary, key, value),
    do: %{summary | saved_output: Map.put(shown, key, value)}

  defp put_in_saved(summary, _key, _value), do: summary

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # A whole body takes the text as it came; a variable or a JSON path takes
  # JSON when the text is JSON, as the step's own write does.
  defp replay_body(text, %{in: kind, path: nil}) when kind in [:request_body, :response_body],
    do: text

  defp replay_body(text, _to) do
    case Jason.decode(text) do
      {:ok, value} -> value
      {:error, _not_json} -> text
    end
  end

  defp call_head(step, context, frame) do
    message = frame.msg
    context = with_view(context, step, frame, fn -> head_view(frame, message) end)

    result =
      step
      |> invoke(frame.phase, [message, step.opts, context], context)
      |> outside(step, context)

    case result do
      {:cont, %{} = new_message} ->
        new_message = reindexed(new_message, message)
        {:applied, %{frame | msg: new_message}, outcome(step, frame, :applied, %{}, nil)}

      {:skip, reason} when is_binary(reason) or is_atom(reason) ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

      {:cont, %{} = new_message, %{} = extras} ->
        applied_head(step, frame, new_message, extras)

      {:hold, held, %{} = summary} when frame.phase == :request ->
        held(step, context, frame, held, summary)

      {:skip_to_after, type, message, %{} = refusal} when frame.phase == :request ->
        skipped_to_after(step, frame, type, message, refusal)

      {:answer_below_close, answer, %{} = summary} when frame.phase == :request ->
        answered_below_close(step, frame, answer, summary)

      other ->
        step_result(other, step, frame, &inspect(&1, limit: 5))
    end
  catch
    kind, reason ->
      log_crash(step, frame, kind, reason, __STACKTRACE__)

      {:failed, step_error(step, frame, "crashed", caught_message(kind, reason, __STACKTRACE__)),
       frame}
  end

  # The results a head step and a body step share: an answer, a return, an
  # error, or (`describe` says how the shape is shown) an invalid result.
  defp step_result(result, step, frame, describe) do
    case result do
      {:claim_refused, refusal} ->
        {:failed, claim_refused(step, frame, refusal), frame}

      {:respond, answer, %{} = extras} ->
        responded(step, frame, answer, extras)

      {:return, value} ->
        returned(step, frame, value, %{})

      {:return, value, %{} = summary} ->
        returned(step, frame, value, summary)

      {:error, type, message} ->
        {:failed, plugin_error(step, frame, type, message, nil), frame}

      {:error, type, message, status} ->
        {:failed, plugin_error(step, frame, type, message, status), frame}

      other ->
        {:failed, step_error(step, frame, "invalid_result", "invalid result #{describe.(other)}"),
         frame}
    end
  end

  # A Return step (`Plugins.Return`): the walk stops with its value, the
  # result of the call the pipeline runs in (`run_callee/4`). A spooled
  # body stays a handle, unread: `call_result/5` reads it only where a row
  # needs the value, within the cap (`read_result/3`), as any result.
  # A step that ends the walk with a value (`{:return, value[, summary]}`):
  # its summary, the calls it made among it, stays on its outcome.
  defp returned(step, frame, value, summary) do
    value = with {:inline, body} <- value, do: body

    {:return, value, %{frame | last_value: value},
     outcome(step, frame, :applied, Map.put(summary, :returned, true), nil)}
  end

  # A step in Before that holds something for the rest of the exchange
  # (`Plugin.Provisional.Hold`; a Throttle or Circuit breaker step's passes,
  # `Plugins.Throttle`, `Plugins.CircuitBreaker`): what it holds is kept,
  # opaque, under its pipeline and id (`hold_key/2`) with its plugin and
  # enough of its context to give it back (`release_hold/2`), until its Close
  # (`released/3`) or the exchange ends some other way (`release_holds/2`).
  # A dry run holds nothing real, and keeps the hold all the same: its
  # Close closes it, as on traffic.
  @hold_context ~w(tenant_id pipeline_id pipeline_name step path owner dry_run? test_run?)a

  defp held(step, context, frame, held, summary) do
    # The step's signature goes with the hold, for `leave/3`'s inputs at
    # the Close (`Plugin.CallAdapter.release/4` takes it off again).
    context =
      context
      |> Map.take(@hold_context)
      |> Map.put(:signature, step |> Map.get(:adapter) |> held_signature())

    hold = %{plugin: step.module, held: held, context: context}
    frame = put_in(frame.ex.decisions[hold_key(frame.position, step.id)], {:hold, hold})
    {:applied, frame, outcome(step, frame, :applied, summary, nil)}
  end

  defp held_signature(%{signature: signature}), do: signature
  defp held_signature(_adapter), do: nil

  # A step that refused with `on_refusal: skip_to_after`: the exchange is
  # answered with the refusal's error answer (429 or 503, `Retry-After`,
  # `fail_closed_answer/3`) as the pipeline's own. A Throttle or Circuit
  # breaker step's After runs from below its Close (`skipped_to/1`,
  # `side_nodes/2`); a step with no Close (a Rate limit) answers early, as
  # a Respond step in Before does.
  defp skipped_to_after(step, frame, type, message, refusal) do
    error = step |> plugin_error(frame, type, message, refusal) |> with_error_detail(frame)
    request = frame.ex.request
    answer = fail_closed_answer(error, request, fail_closed_type(request, request, nil))
    summary = %{refused: type, status: answer.status}

    summary =
      case close_path(frame.pipeline, step.id) do
        nil -> summary
        path -> Map.put(summary, :skipped_to, path)
      end

    {:respond, answer, frame, outcome(step, frame, :responded, summary, nil)}
  end

  # A holding step (`Plugin.CallAdapter`) that answers in its `call/3` (a
  # Response cache step's hit) answers the exchange, and After runs from
  # below its Close, as a refusal that skips to After does
  # (`skipped_to_after/5`). With no Close to land below, the answer is an
  # ordinary one.
  defp answered_below_close(step, frame, answer, summary) do
    case check_answer(answer) do
      {:ok, answer} ->
        summary = Map.put_new(summary, :status, answer.status)

        summary =
          case close_path(frame.pipeline, step.id) do
            nil -> summary
            path -> Map.put(summary, :skipped_to, path)
          end

        {:respond, answer, frame, outcome(step, frame, :responded, summary, nil)}

      {:error, reason} ->
        {:failed, step_error(step, frame, "invalid_result", "invalid answer: #{reason}"), frame}
    end
  end

  defp close_path(pipeline, of) do
    pipeline
    |> section_nodes(:response)
    |> Enum.find_value(fn
      %{plugin: "close", opts: %{of: ^of}, path: path} -> path
      _node -> nil
    end)
  end

  # A Close in After (`Constructs.Close`), in the response head; anywhere
  # else, which a save refuses, it fails. A crash in the holding plugin's
  # release is logged and the Close applies (`release_hold/4`); a crash in
  # the runner's own work at the Close fails it, as a crash of any step
  # fails it.
  defp close(%{opts: %{of: of}} = step, %{phase: :response} = frame) do
    Process.put(@step_ran_key, true)
    released(step, frame, of)
  catch
    kind, reason ->
      log_crash(step, frame, kind, reason, __STACKTRACE__)

      {:failed, step_error(step, frame, "crashed", caught_message(kind, reason, __STACKTRACE__)),
       frame}
  end

  defp close(step, frame) do
    Logger.error(
      "Pipeline #{inspect(pipeline_id(frame.pipeline))} step #{inspect(step.id)}: a Close " <>
        "reached in the #{frame.phase} phase, where it closes nothing"
    )

    {:failed, step_error(step, frame, "invalid_result", "a Close runs only in the response head"),
     frame}
  end

  # The construct a prepared step is (`Prepare`'s `construct:`), or nil.
  # A step prepared before it carried the key (a dev server's cached
  # pipelines across a recompile) had `call?:`/`for_each?:` and the module
  # the construct was then: its kind and module come from its stored id.
  defp construct(%{construct: construct}), do: construct
  defp construct(step), do: with_construct(step).construct

  defp with_construct(step) do
    case Constructs.fetch(Map.get(step, :plugin)) do
      {:ok, module} -> Map.merge(step, %{construct: Constructs.kind_of(module), module: module})
      :error -> Map.put(step, :construct, nil)
    end
  end

  # A pivot a walk reached (`Constructs.Pivot`): one stored outside the
  # Implementation, which a save refuses.
  defp pivot_misplaced(step, frame) do
    name = StepKinds.meta(step.module).name
    {:error, type, message} = Pivot.misplaced(name)
    {:failed, plugin_error(step, frame, type, message, nil), frame}
  end

  # A Close step in After (`Constructs.Close`): what its step holds is given
  # back to its plugin (`release_hold/2`) with the response head as it
  # reached After (`arrived`, `walk_side/2`): a breaker counts what the
  # Implementation answered, not what an After step above the Close made
  # of it. A step that did not run holds nothing, and the Close is skipped.
  # The plugin reads the exchange as the Close sees it (`closing_view/1`),
  # may observe the body as it leaves (`observe_body/3`) and may write the
  # response's headers (`closing_writes/4`): a Response cache step keeps
  # its fill so, and writes `X-Cache-Status`.
  defp released(step, frame, of) do
    case Map.pop(frame.ex.decisions, hold_key(frame.position, of)) do
      {{:hold, hold}, decisions} ->
        response = Map.get(frame, :arrived) || frame.msg || %{}
        status = Map.get(response, :status)

        {summary, observer, writes} =
          closing_hold(
            hold,
            {:response, status, Map.get(response, :headers, %{})},
            closing_view(frame)
          )

        frame = %{frame | ex: %{frame.ex | decisions: decisions}}
        # The observer sees the head as it reached the Close, before the
        # plugin's own writes (a Response cache step's `X-Cache-Status`).
        frame = observe_body(frame, of, observer)
        frame = closing_writes(frame, step, hold, writes)

        {:applied, frame,
         outcome(step, frame, :applied, Map.merge(summary, %{released: of, status: status}), nil)}

      {nil, _decisions} ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: "#{of} holds nothing"}, nil)}
    end
  end

  # The exchange as it stands at a Close, for the holding plugin's
  # `leave/3`: the response head as the Close sees it, the request, the
  # variables.
  defp closing_view(%{phase: :response, msg: %{} = response} = frame),
    do: head_view(frame, response)

  defp closing_view(_frame), do: nil

  # The response-header writes a holding plugin's `leave/3` returned at its
  # Close, applied to the response as the Close sees it, under the
  # tenant's limits. One the runner refuses is logged and dropped: the
  # client's response does not depend on it.
  defp closing_writes(frame, _step, _hold, []), do: frame

  defp closing_writes(%{msg: %{} = response} = frame, step, hold, writes) do
    case write_all(with_limits(head_view(frame, response), frame), writes, frame, step) do
      {:ok, view, _changes} ->
        from_head_view(frame, view)

      {:error, reason} ->
        Logger.error(
          "Pipeline step #{get_in(hold, [:context, :step])} (#{inspect(hold.plugin)}): " <>
            "its writes at the Close #{step.id || step.path} were refused: #{reason}"
        )

        frame
    end
  end

  defp closing_writes(frame, _step, _hold, _writes), do: frame

  defp applied_head(step, frame, new_message, extras) do
    {carry, extras} = Map.pop(extras, :carry)
    frame = put_carry(frame, step, {:carry, carry})
    {frame, calls} = adopt_calls(frame, extras)
    new_message = step |> called(new_message, calls, frame.msg) |> reindexed(frame.msg)

    step
    |> applied_head_writes(frame, new_message, adoptable(extras, calls))
    |> keep_values(step, extras)
    |> put_calls(calls)
  end

  # What a `checks_head: true` step's head run handed its body run
  # (`carry`, `Plugin.CallAdapter`): kept in the exchange's `carried`, which
  # rides the exchange from one phase to the next (`with_state/2`,
  # `exchange/1`), under the step's scope, so a call that starts afresh
  # drops it (`fresh_scope/2`). The body run reads it as `context.carried`.
  # A head run that failed is kept as `:failed` (`fail_step/5`): the walk
  # went on past it (a catch that continued, the step's policy
  # `continue`), and its body run does not run, so the step fails once.
  defp put_carry(frame, step, carry) do
    if two_phase?(step) and head_phase?(frame) and not one_phase?(frame) do
      carried = Map.get(frame.ex, :carried) || %{}
      %{frame | ex: Map.put(frame.ex, :carried, Map.put(carried, carry_key(step, frame), carry))}
    else
      frame
    end
  end

  defp carry_key(step, frame), do: {frame.scope, Map.get(step, :id) || step.path}

  defp carried(step, frame),
    do: Map.fetch(Map.get(frame.ex, :carried) || %{}, carry_key(step, frame))

  # A step that runs in its side's head and body phases (`checks_head: true`).
  defp two_phase?(%{needs: [head, body]})
       when {head, body} in [{:request, :request_body}, {:response, :response_body}],
       do: true

  defp two_phase?(_step), do: false

  # A catch, On error and a For each walk a step in one phase alone.
  defp one_phase?(frame), do: frame.handler? or iteration?(frame)

  defp with_carried(context, step, %{phase: phase} = frame)
       when phase in [:request_body, :response_body] do
    case carried(step, frame) do
      {:ok, {:carry, carry}} -> Map.put(context, :carried, carry)
      _none -> context
    end
  end

  defp with_carried(context, _step, _frame), do: context

  # A catch, On error and a For each run a step in one phase alone: a step
  # that runs in both phases (`checks_head: true`) does all it can there.
  defp with_one_phase(context, frame) do
    if one_phase?(frame),
      do: Map.put(context, :one_phase?, true),
      else: context
  end

  # On the request head, whether the head declares a body (`has_body`,
  # which each door sets from Content-Length, Transfer-Encoding or the
  # HTTP/2 stream): a head check can tell a bodiless request from one
  # whose body has not arrived. Left out where the head does not say.
  defp with_body_declared(context, %{phase: :request, msg: %{has_body: declared}})
       when is_boolean(declared),
       do: Map.put(context, :body_declared?, declared)

  defp with_body_declared(context, _frame), do: context

  defp applied_head_writes(step, frame, new_message, extras) do
    summary = Map.get(extras, :summary, %{})
    directives = merge_step_directives(extras, frame.directives, frame.phase)
    # What the later steps read, the response phases' Request steps too.
    seen = merge_step_directives(extras, Map.get(frame.ex, :directives, %{}), frame.phase)
    frame = %{frame | directives: directives, ex: Map.put(frame.ex, :directives, seen)}

    case Map.get(extras, :writes, []) do
      [] ->
        frame = note_would_write(frame, summary)
        {:applied, %{frame | msg: new_message}, outcome(step, frame, :applied, summary, nil)}

      writes ->
        case write_or_adopt(extras, writes, frame, step, fn -> head_view(frame, new_message) end) do
          {:ok, view, changes} ->
            written = new_context(frame.ex, view)

            frame =
              frame
              |> from_head_view(view)
              |> note_building(frame, step)

            applied = outcome(step, frame, :applied, summary, nil)

            {:applied, frame,
             applied |> with_vars(view.vars) |> with_context(written) |> with_changes(changes)}

          {:error, reason} ->
            {:failed, step_error(step, frame, "write_refused", reason), frame}
        end
    end
  end

  # A later step's directives win (`merge_directives/1`). Only the request
  # head phase sets them.
  defp merge_step_directives(%{directives: step_directives}, directives, :request)
       when is_map(step_directives) and map_size(step_directives) > 0,
       do: merge_two_directives(directives, step_directives)

  defp merge_step_directives(_extras, directives, _phase), do: directives

  # The exchange view of a head phase. The request phase's message is the
  # request, carrying the variables; the response phase's is the response
  # head, the rest coming from the exchange.
  defp head_view(%{phase: :request} = frame, request) do
    %{
      Location.empty_view()
      | request: request,
        vars: Map.get(request, :pipeline_vars) || %{}
    }
    |> Map.put(:error, frame.ex.error)
    |> put_scope(frame)
    |> with_building(frame)
  end

  defp head_view(%{phase: :response} = frame, response) do
    %{
      Location.empty_view()
      | request: frame.ex.request,
        request_body: frame.ex.request_body,
        response: response,
        vars: frame.ex.vars
    }
    |> Map.put(:error, frame.ex.error)
    |> put_scope(frame)
  end

  defp from_head_view(%{phase: :request} = frame, view),
    do:
      %{frame | msg: put_vars(view.request, view.vars), ex: put_context(frame.ex, frame, view)}
      |> building_from_view(view)

  defp from_head_view(%{phase: :response} = frame, view),
    do: %{
      frame
      | msg: view.response,
        ex: put_context(%{frame.ex | vars: view.vars}, frame, view)
    }

  defp put_vars(request, vars) when map_size(vars) == 0, do: Map.delete(request, :pipeline_vars)
  defp put_vars(request, vars), do: Map.put(request, :pipeline_vars, vars)

  # The variables as the walk stands: on the request in the request phase,
  # in the exchange after it.
  defp frame_vars(%{phase: :request, msg: %{} = request}),
    do: Map.get(request, :pipeline_vars) || %{}

  defp frame_vars(frame), do: frame.ex.vars

  defp put_frame_vars(exchange, %{phase: :request} = frame),
    do: %{exchange | vars: frame_vars(frame)}

  defp put_frame_vars(exchange, _frame), do: exchange

  # The variables of the frame's own pipeline (spec 063 S3): each pipeline
  # has its own, so a pipeline reads only what its own steps wrote. The
  # live map (`frame_vars/1`) belongs to `ex.var_owner`; entering another
  # pipeline puts it away in `ex.var_scopes` and takes that pipeline's
  # out. The values written to the wrappers' inner parameters
  # (`Location.outer_key/0`) are not a pipeline's own: they stay on the
  # live map, so the wrappers read them. A map no pipeline owns yet (one a
  # caller of the runner put on the request) becomes the first one's,
  # over what its scope already holds (the runner never stores one without
  # an owner, but a scope given without one is kept, not dropped).
  defp enter_vars(frame) do
    to = pipeline_id(frame.pipeline)
    from = Map.get(frame.ex, :var_owner)

    if from == to do
      frame
    else
      {outer, own} = frame |> frame_vars() |> Map.pop(Location.outer_key())
      scopes = Map.get(frame.ex, :var_scopes) || %{}

      {mine, scopes} =
        if is_nil(from) do
          {kept, scopes} = Map.pop(scopes, to, %{})
          {Map.merge(kept, own), scopes}
        else
          scopes |> put_var_scope(from, own) |> Map.pop(to, %{})
        end

      frame
      |> set_frame_vars(with_outer(mine, outer))
      |> Map.update!(:ex, &(&1 |> Map.put(:var_scopes, scopes) |> Map.put(:var_owner, to)))
    end
  end

  defp put_var_scope(scopes, _key, vars) when map_size(vars) == 0, do: scopes
  defp put_var_scope(scopes, key, vars), do: Map.put(scopes, key, vars)

  defp with_outer(vars, nil), do: vars
  defp with_outer(vars, outer), do: Map.put(vars, Location.outer_key(), outer)

  # The live variables, where `frame_vars/1` reads them.
  defp set_frame_vars(%{phase: :request, msg: %{} = request} = frame, vars),
    do: %{frame | msg: put_vars(request, vars)}

  defp set_frame_vars(frame, vars), do: %{frame | ex: %{frame.ex | vars: vars}}

  # Only a step that says it uses the exchange (`exchange?`) gets the
  # view, so no other step pays for building it. The view carries the
  # tenant's variable cap (`with_limits/2`): the step's scratch holds its
  # variables to it, since the runner adopts a scratch the step hands back
  # without writing it again (`adopt_all/4`).
  defp with_view(context, %{exchange?: true} = step, frame, view_fun) do
    view =
      view_fun.()
      |> only_bodies(Map.get(step, :view_bodies, :all), frame)
      |> with_limits(frame)
      |> put_view_vars(context)
      |> with_json_docs(frame)

    Map.put(context, :view, view)
  end

  defp with_view(context, _step, _frame, _view_fun), do: context

  # The documents the exchange keeps for the bodies in the view, or the
  # verdict that a body is not JSON, and how the pipelines want each body
  # indexed (`Plugin.Location.docs/1`): a body path read goes through a
  # document only for the very body it was built over
  # (`JsonDoc.reads?/2`), so one kept for a body a step has since replaced
  # is never read.
  defp with_json_docs(view, frame) do
    docs =
      for {kind, doc} <- Map.get(frame.ex, :json_docs) || %{},
          Map.get(view, kind) != nil,
          into: %{},
          do: {kind, doc}

    view
    |> Map.put(:json_docs, docs)
    |> Map.put(:json_index, json_index(frame.ex))
  end

  defp json_index(ex),
    do: Map.merge(%{request_body: :auto, response_body: :auto}, Map.get(ex, :json_index) || %{})

  @doc """
  When the body of `phase` is indexed for an exchange that `pipelines`
  matched, from their `request_body_index` or `response_body_index`
  (`"auto"` unless one says otherwise): `:always` when one says so, else
  `:off` when one says so, else `:auto`. The exchange's body phase keeps
  it (`:json_index`) for every step and the called pipelines, whose own
  settings do not apply.
  """
  @spec json_index([map()], :request_body | :response_body) :: :auto | :always | :off
  def json_index(pipelines, phase) when phase in [:request_body, :response_body] do
    key = if phase == :request_body, do: :request_body_index, else: :response_body_index

    values =
      Enum.map(pipelines, &index_value(Map.get(&1, key) || Map.get(&1, Atom.to_string(key))))

    cond do
      :always in values -> :always
      :off in values -> :off
      true -> :auto
    end
  end

  defp index_value(value) when value in ["always", :always], do: :always
  defp index_value(value) when value in ["off", :off], do: :off
  defp index_value(_value), do: :auto

  # What the execution records of each body phase that ran (`:body_index`,
  # by side): the setting the exchange ran with and whether an index was
  # built (`"json"`, `"not_json"` for a body the scan found is not JSON,
  # `"none"`). Noted at the end of each body phase, so a response step's
  # read of the request body counts for the request.
  defp note_body_index(ex) do
    indexed = Map.get(ex, :indexed) || %{}

    recorded =
      for {kind, setting} <- Map.get(ex, :json_index) || %{}, into: %{} do
        side = if kind == :request_body, do: :request, else: :response
        built = indexed |> Map.get(kind, :none) |> Atom.to_string()
        {side, %{setting: Atom.to_string(setting), built: built}}
      end

    Map.put(ex, :body_index, recorded)
  end

  # The view carries the phase's own body and the bodies the step reads or
  # writes (`Prepare`'s `view_bodies`), no other: a response step that does
  # not read the request body is not handed it, so the runner neither reads
  # it nor claims its bytes for the step (`run_claimed/3`) nor counts it
  # against the step's heap (`heap_limit_words/3`). An Implementation's
  # steps keep the response they make, which the runner takes back from
  # their view (`building_from_view/2`).
  defp only_bodies(view, :all, _frame), do: view

  defp only_bodies(view, bodies, frame) do
    own = if frame.phase in [:request_body, :response_body], do: [frame.phase], else: []
    building = if building_frame?(frame), do: [:response_body], else: []
    Location.only_bodies(view, bodies ++ own ++ building)
  end

  defp put_view_vars(view, %{tenant_vars: %{} = scope}), do: Map.put(view, :tenant_vars, scope)
  defp put_view_vars(view, _context), do: view

  # The tenant's variables, for a step that reads them (`tenant_vars?`), in
  # the environment its pipeline resolves in (`TenantVars.environment/1`).
  # An ETS read of `Testing.VariableSubstitutor`'s cache; the database only
  # after a variable changed. A secret reference resolves to one stamped
  # with the exchange's token (`secret_token/1`), the only kind the socket
  # write resolves (`Pipelines.WireSecrets`); the step's scope holds the
  # secrets' names, never their values (`TenantVars.for_step/1`).
  defp with_tenant_vars(context, %{tenant_vars?: true}, frame) do
    case Map.get(context, :tenant_id) || tenant_of(frame) do
      nil ->
        context

      tenant_id ->
        Map.put(
          context,
          :tenant_vars,
          tenant_id
          |> TenantVars.scope(TenantVars.environment(exchange_request(frame)))
          |> TenantVars.with_token(secret_token(frame))
          |> TenantVars.for_step()
        )
    end
  end

  # The parts of the exchange this step can leave a stamped secret
  # reference in (`SecretParts`): its own references' parts when it runs
  # with the exchange's token, and every part it writes once the exchange
  # holds one, which it may copy. A stamp needs the token, and the only one
  # a step can reach is the scope `with_tenant_vars/3` put in its context
  # (`TenantVars.value/4`, a Script's `tenant.secret` included): a step
  # without it stamps nothing. A step prepared before the lists existed
  # (a pipelines module compiled then) counts as writing every part.
  defp note_secret_parts(frame, step, context) do
    parts = Map.get(step, :secret_parts) || SecretParts.unknown()
    held = Map.get(frame.ex, :secrets, [])
    token? = match?(%{token: token} when is_binary(token), Map.get(context, :tenant_vars))

    added =
      if(token?, do: parts.secret, else: []) ++ if(held != [], do: parts.writes, else: [])

    case Enum.reject(added, &(&1 in held)) do
      [] -> frame
      new -> %{frame | ex: Map.put(frame.ex, :secrets, held ++ Enum.uniq(new))}
    end
  end

  # ── body phases ────────────────────────────────────────────────────────

  defp body_view(%{phase: :request_body} = frame, body) do
    %{
      Location.empty_view()
      | request: frame.ex.request,
        request_body: body,
        vars: frame.ex.vars
    }
    |> Map.put(:error, frame.ex.error)
    |> put_scope(frame)
    |> with_body_limit(frame)
    |> with_building(frame)
    |> with_phase_type(frame)
  end

  defp body_view(%{phase: :response_body} = frame, body) do
    %{
      Location.empty_view()
      | request: frame.ex.request,
        request_body: frame.ex.request_body,
        response: frame.ex.response,
        response_body: body,
        vars: frame.ex.vars
    }
    |> Map.put(:error, frame.ex.error)
    |> put_scope(frame)
    |> with_body_limit(frame)
    |> with_phase_type(frame)
  end

  # A body step reads the message's `Content-Type` as the phase has it.
  # One an earlier step of the phase wrote is the body's `content_type`
  # (`Plugin.CallAdapter` turns the header write into it, and the codec
  # writes it into the head), not a header of the exchange's message, so
  # the view puts it there for the steps after: only once a step changed
  # the type the phase began with (`:arrived_type`), the head's own.
  # `body_written/7` puts the message's own back (`unphase_type/3`): the
  # head goes out with the body's type alone.
  defp with_phase_type(view, %{phase: phase, content_type: type, arrived_type: arrived} = frame)
       when is_binary(type) and type != arrived do
    location = phase_type_location(phase)

    case phase_head(view, phase) && Location.read(location, view) do
      nil -> view
      {:ok, ^type} -> view
      _other -> put_phase_type(view, location, type, frame)
    end
  end

  defp with_phase_type(view, _frame), do: view

  defp put_phase_type(view, location, type, frame) do
    case Location.write(location, type, view) do
      {:ok, typed} ->
        typed

      {:error, reason} ->
        Logger.warning(
          "Pipeline step view (#{frame.phase}): the body's Content-Type " <>
            "#{inspect(type)} was not shown to the step: #{reason}"
        )

        view
    end
  end

  # The message after a body step's writes, with the `Content-Type` it had
  # before `with_phase_type/2` (its own spelling, or none).
  defp unphase_type(message, original, phase) when is_map(message) and is_map(original) do
    side = if phase == :request_body, do: :request, else: :response
    kind = phase_type_location(phase).in
    location = Location.header(kind, Location.header_key(original, "content-type"))

    value =
      case Location.read(location, Map.put(Location.empty_view(), side, original)) do
        {:ok, value} -> value
        _missing -> :remove
      end

    case Location.write(location, value, Map.put(Location.empty_view(), side, message)) do
      {:ok, view} ->
        Map.fetch!(view, side)

      {:error, reason} ->
        Logger.warning(
          "Pipeline body step (#{phase}): the message's own Content-Type was not " <>
            "put back after the step: #{reason}"
        )

        message
    end
  end

  defp unphase_type(message, _original, _phase), do: message

  @request_type %{in: :request_headers, name: "content-type", lower: "content-type"}
  @response_type %{in: :response_headers, name: "content-type", lower: "content-type"}

  defp phase_type_location(:request_body), do: @request_type
  defp phase_type_location(:response_body), do: @response_type

  defp phase_head(view, :request_body), do: view.request
  defp phase_head(view, :response_body), do: view.response

  # The exchange's body limit for the phase's own body (`run_body/6`'s
  # `cap:`, the number), for a JSON path that reads a spooled body whole
  # (`Plugin.Location.read/2`). The request body a response step reads was
  # kept only within its own.
  defp with_body_limit(view, %{cap: cap, phase: phase}) when is_integer(cap),
    do: Map.put(view, :limits, %{body_bytes: %{phase => cap}})

  defp with_body_limit(view, _frame), do: view

  # An Implementation of own steps sees the response it is
  # making as the response (`building`): its steps write it there.
  defp with_building(view, %{ex: %{building: %{} = building}} = frame) do
    if building_frame?(frame),
      do: %{
        view
        | response: %{status: building.status, headers: building.headers},
          response_body: building.body || <<>>
      },
      else: view
  end

  defp with_building(view, _frame), do: view

  defp building_frame?(%{ex: %{building: %{pipeline_id: id}}, pipeline: pipeline} = frame),
    do: frame.section == :flow and pipeline_id(pipeline) == id

  defp building_frame?(_frame), do: false

  defp building_from_view(frame, view) do
    if building_frame?(frame) do
      building = frame.ex.building
      response = view.response || %{}

      # An empty body the view started with is no body written.
      body =
        case view.response_body do
          empty when empty in [<<>>, {:inline, <<>>}] and is_nil(building.body) -> nil
          body -> body
        end

      building = %{
        building
        | status: Map.get(response, :status),
          headers: Map.get(response, :headers) || %{},
          body: body
      }

      %{frame | ex: %{frame.ex | building: building}}
    else
      frame
    end
  end

  # A step that changed the response being made is the one that made it.
  defp note_building(frame, before, step) do
    if building_frame?(frame) and
         Map.take(frame.ex.building, [:status, :headers, :body]) !=
           Map.take(before.ex.building, [:status, :headers, :body]) do
      %{
        frame
        | ex: %{
            frame.ex
            | building: %{frame.ex.building | written?: true, step_id: Map.get(step, :id)}
          }
      }
    else
      frame
    end
  end

  # A step that ran dry and says it would write the response (the
  # `writes_response` of a Request's `would_call` summary).
  defp note_would_write(frame, %{writes_response: true}) do
    if building_frame?(frame) do
      %{frame | ex: %{frame.ex | building: %{frame.ex.building | would_write?: true}}}
    else
      frame
    end
  end

  defp note_would_write(frame, _summary), do: frame

  # Planning a streamed body (`plan_body/4`): a step that streams adds its
  # filter, the first that holds marks the plan held, and every step after
  # that is skipped rather than run.
  defp call_body(step, context, %{ex: %{stream_plan: plan}} = frame) when is_list(plan),
    do: call_plan_body(step, context, frame, plan)

  defp call_body(step, _context, %{ex: %{stream_plan: {:hold, _reason}}} = frame),
    do: {:skip, frame, outcome(step, frame, :skipped, %{reason: "the body is held"}, nil)}

  # A body not held, in a pipeline that refuses that (its `over_limit` is
  # not `"bypass"`): each step of that pipeline that holds the body
  # (`holds_body?/2`) fails with the refusal, so the step's policy, a try
  # or On error decides what the client gets. Every other step, and every
  # other pipeline's, runs as for a body that was not held.
  defp call_body(step, context, %{refused: %{} = refused} = frame) do
    refuse_holding(step, frame, refused, refusing?(frame, refused), fn ->
      call_unheld(step, context, frame, Map.get(frame, :unheld))
    end)
  end

  # A body the codec could not hold: a step that answers or fails where the
  # walk reaches it runs, and so does a step that requires the body, unless
  # the message has none by the protocol; every other step is skipped.
  defp call_body(step, context, %{unheld: reason} = frame) when is_binary(reason) do
    case unheld_refusal(step, frame, reason) do
      nil -> call_unheld(step, context, frame, reason)
      error -> {:failed, error, frame}
    end
  end

  defp call_body(step, context, frame) do
    frame = Map.put(frame, :over_counts?, counts_over?(context, frame.ex))

    case over_number(frame) do
      nil ->
        held_step(step, context, frame)

      over ->
        if warns_over_limit?(frame.pipeline),
          do: call_warned(step, context, frame, over),
          else: call_over_number(step, context, frame, over)
    end
  end

  # A pipeline whose `over_limit` is "warn" runs its body steps on a body
  # over the exchange's number as on any other, in a trigger's message run
  # too (it skips nothing). Each step that holds the body says so in its
  # summary (`over_limit`), and the body counts once per pipeline and
  # side towards the pipeline's notice (`OverLimitNotices`).
  defp call_warned(step, context, frame, over) do
    if holds_body?(step, frame.phase, frame_callees(frame), Map.get(frame.ex, :directives)) do
      size = Body.size(Body.wrap(frame.body))
      frame = note_over_limit(frame, size, over.bytes)
      side = phase_side_word(frame.phase)

      note =
        "the #{side} body is #{size} bytes, over the #{over.bytes}-byte limit; " <>
          "the step ran on it (over limit: warn)"

      # The note goes on first, so that `within_cap/3` adds its own after
      # it when the step also leaves a body over the limit.
      held_step(step, context, frame, &put_over_note(&1, note))
    else
      held_step(step, context, frame)
    end
  end

  # A body step run on the body the codec held: the step, what it left
  # held to the cap (`within_cap/3`), and a body it left in memory written
  # out within the step's time left (`settle_body/4`).
  defp held_step(step, context, frame, noted \\ & &1) do
    deadline =
      System.monotonic_time(:millisecond) + Map.get(context, :time_left_ms, @default_timeout_ms)

    step
    |> call_held_body(context, frame)
    |> noted.()
    |> within_cap(step, frame)
    |> settle_body(step, frame, deadline)
  end

  # Traffic counts towards the notice; a preview (its dry-run steps and the
  # one step it plays, `play?`), a pipeline test run or a match test does
  # not.
  defp counts_over?(context, ex),
    do:
      Map.get(context, :dry_run?) != true and Map.get(context, :play?) != true and
        Map.get(ex, :dry_run?) != true and Map.get(ex, :test_run?) != true

  # Once per pipeline and phase of an exchange: the frame remembers it.
  defp note_over_limit(frame, size, number) do
    key = {pipeline_id(frame.pipeline), frame.phase}
    noted = Map.get(frame, :over_noted, MapSet.new())

    if MapSet.member?(noted, key) or Map.get(frame, :over_counts?) == false do
      frame
    else
      OverLimitNotices.note(
        pipeline_identity(frame.pipeline),
        phase_side_word(frame.phase),
        size,
        number
      )

      Map.put(frame, :over_noted, MapSet.put(noted, key))
    end
  end

  defp phase_side_word(:request_body), do: :request
  defp phase_side_word(_phase), do: :response

  # The step's line in the execution: its summary's `over_limit`, a
  # second note joined to the first.
  defp put_over_note({tag, frame, outcome}, note) when tag in [:applied, :skip],
    do: {tag, frame, over_note(outcome, note)}

  defp put_over_note({tag, value, frame, outcome}, note) when tag in [:respond, :return],
    do: {tag, value, frame, over_note(outcome, note)}

  defp put_over_note(result, _note), do: result

  defp over_note(%{summary: %{} = summary} = outcome, note),
    do: %{outcome | summary: Map.update(summary, :over_limit, note, &(&1 <> "; " <> note))}

  defp over_note(outcome, note), do: Map.put(outcome, :summary, %{over_limit: note})

  # The body is over the exchange's number (`run_body/6`'s `number:`) in a
  # pipeline whose body steps do not all take handles: it is a body this
  # pipeline cannot take, as one the codec did not hold. A step that holds
  # it fails with the size refusal where the pipeline refuses; otherwise
  # the step runs or is skipped as for an unheld body, never on this body
  # read whole (`call_unheld_over/4` hands a step that requires it an empty
  # one).
  defp over_number(%{number: %{bytes: _} = number, body: body} = frame) do
    if over_number?(number, body) and not exempt?(frame), do: number
  end

  defp over_number(_frame), do: nil

  defp over_number?(%{bytes: bytes}, body) when is_integer(bytes) and not is_nil(body),
    do: Body.size(Body.wrap(body)) > bytes

  defp over_number?(_number, _body), do: false

  # An On error handler is never exempt: its steps are not the flow's.
  defp exempt?(%{section: :flow} = frame), do: handles_only?(frame.pipeline, frame.phase)
  defp exempt?(_frame), do: false

  defp call_over_number(step, context, frame, over) do
    refuse_holding(step, frame, over, refuses_in?(frame.pipeline, frame.ex), fn ->
      call_unheld_over(step, context, frame, over.reason)
    end)
  end

  # A refusal (`type`, `message`, `status`, a `retry_after_ms` when a
  # budget refused) fails a step that holds the body where the pipeline
  # refuses; every other step runs `otherwise`.
  defp refuse_holding(step, frame, refusal, refuses?, otherwise) do
    if refuses? and
         holds_body?(step, frame.phase, frame_callees(frame), Map.get(frame.ex, :directives)) do
      {:failed,
       step_error(step, frame, refusal.type, refusal.message, refusal.status,
         retry_after_ms: Map.get(refusal, :retry_after_ms)
       ), frame}
    else
      otherwise.()
    end
  end

  # As `call_unheld/4`, but the frame still carries the body for the
  # pipelines after this one: a step that requires it runs on an empty one
  # and the body is put back after it.
  defp call_unheld_over(step, context, frame, reason) do
    if body_required?(step) and not (phase_free?(step) or Map.get(step, :follows?) == true) do
      step
      |> call_held_body(Map.put(context, :unheld, reason), %{frame | body: {:inline, <<>>}})
      |> put_frame_body(frame.body)
    else
      call_unheld(step, context, frame, reason)
    end
  end

  # Every shape a body step's call ends in (`call_held_body/3`): an
  # answer or a return carries the frame too, and its body is the one the
  # client or the caller gets when the walk ends there.
  defp put_frame_body({tag, %{body: _} = frame, outcome}, body) when tag in [:applied, :skip],
    do: {tag, %{frame | body: body}, outcome}

  defp put_frame_body({:failed, error, %{body: _} = frame}, body),
    do: {:failed, error, %{frame | body: body}}

  defp put_frame_body({tag, value, %{body: _} = frame, outcome}, body)
       when tag in [:respond, :return],
       do: {tag, value, %{frame | body: body}, outcome}

  @doc """
  Whether every step of `pipeline`'s flow that holds `phase`'s body takes
  it as a handle (`body_handles: true`, Request), with at least one such
  step, and, for the request body, no response step reads it: such a
  pipeline never loads the body, so the codec may hold it up to the
  instance's ceiling for it (`Streaming.BodyRewrite.hold_cap/3`), and the
  exchange's number does not apply to it (`run_body/6`'s `number:`).
  A Request step whose `source` is a JSON path in the body still reads
  it whole, within the number the view carries (`with_body_limit/2`),
  with a claim and under a heap limit (`Plugin.Location.read/2`).
  """
  @spec handles_only?(map(), :request_body | :response_body) :: boolean()
  def handles_only?(pipeline, phase) when phase in [:request_body, :response_body] do
    handle_steps?(pipeline, phase) and all_handles?(pipeline, phase)
  end

  # Prepare's flag (`Prepare.prepare/2`'s `handle_steps`): a side with no
  # step that takes handles answers without a walk. A pipeline built
  # without it (a test's, an older compiled payload's) is walked.
  defp handle_steps?(%{handle_steps: %{} = flags}, phase),
    do: Map.fetch!(flags, phase_side(phase))

  defp handle_steps?(_pipeline, _phase), do: true

  defp all_handles?(pipeline, phase) do
    callees = Map.get(pipeline, :callees)
    holding = Enum.filter(section_steps(pipeline, phase), &holds_body?(&1, phase, callees))

    holding != [] and Enum.all?(holding, &(Map.get(&1, :body_handles?) == true)) and
      not (phase == :request_body and keep_request_body?([pipeline]))
  end

  # The cap (`run_body/6`'s `cap:`, the exchange's number) bounds every
  # body a step changes, as it bounds the body read; a body a step leaves
  # as it was given passes, so an all-handle pipeline's steps pass a body
  # held past the number on: in a pipeline that refuses a body over
  # it (`over_limit` not `"bypass"`) a step that leaves a larger one fails
  # `body_too_large`, so its policy, a try or On error decides what the
  # client gets. In a pipeline that bypasses, the codec sends the original
  # body on (`Streaming.BodyRewrite`). The step has run by then: the walk
  # goes on from the frame before it, dropping what it wrote to the
  # exchange, but not what it did outside (a call it made).
  defp within_cap({:applied, %{body: body} = after_step, out} = result, step, %{cap: cap} = frame)
       when is_integer(cap) do
    size = if body != frame.body, do: body_size(body), else: 0
    side = phase_side_word(frame.phase)

    cond do
      size <= cap ->
        result

      warns_on_write?(frame) and size <= HeldDiskBudget.body_max_bytes() ->
        note =
          "the #{side} body this step left is #{size} bytes, over the #{cap}-byte limit; " <>
            "it goes on (over limit: warn)"

        {:applied, note_over_limit(after_step, size, cap), over_note(out, note)}

      refuses_in?(frame.pipeline, frame.ex) ->
        {:failed,
         step_error(
           step,
           frame,
           "body_too_large",
           "the #{side} body this step left is #{size} bytes, over the #{cap}-byte cap",
           if(side == :request, do: 413, else: 502)
         ), frame}

      true ->
        result
    end
  end

  defp within_cap(result, _step, _frame), do: result

  # ── a body a step left in memory, written out ──────────────────────────

  # A step that left its phase's body in memory, larger than the spool
  # threshold, in a phase that spools (`run_body/6`'s `spool:`): the bytes
  # go to a file of the runner's own (`<exchange>-held-<side>-edited-N`,
  # which `BodyStorage.held_file?/1` sweeps), so the steps after it, the
  # encoding and the send take the handle and the step's copy is not held
  # for the rest of the exchange. The document the step built over the
  # bytes moves to the file (`JsonDoc.on_handle/2`), so nothing scans it
  # again. After the step's writes and the cap (`within_cap/3`): one copy,
  # of a body that goes on. A body over the cap that goes on only because
  # its pipeline bypasses is not written: the codec sends the original
  # (`Streaming.BodyRewrite`), so a copy would be work, and a full disk
  # budget would fail a step the bypass lets through.
  #
  # A file the runner makes never holds a stamped secret reference: the
  # door sends a file body to the upstream unresolved and to the client
  # unstamped (`Streaming.BodyRewrite`'s `wire_body/2`, `client_body/2`).
  # In an exchange that holds no stamp (`secrets`, `note_secret_parts/3`)
  # nothing is searched; in one that holds any, bytes with a mark
  # (`WireSecrets.may_hold_stamp?/1`) stay in memory, as every body did.
  #
  # Only where `run_body/6` keeps the list of files it made: a pipeline a
  # Script calls runs in the step's own process, and leaves its body in
  # memory as before. The bytes are written in a task of their own, which
  # is stopped at the step's `deadline` (its time left when it started):
  # the step then fails `timeout` and the partial file goes. A disk budget
  # that refuses the file, or a write that fails, fails the step with the
  # answer a hold that cannot spool gives (`Unheld.spool/1`). A failed step
  # leaves the frame as it was before it; a full budget never falls back
  # to memory.
  #
  # A body a step edited over its file (`JsonDoc`'s pieces, `body_after/4`)
  # is written out the same way, streamed from the file's ranges and the
  # bytes the edit put in, never read whole, and its document goes on the
  # new file (`JsonDoc.written/2`) with the index it has. In an exchange
  # whose `secrets` name a part the write searches the text for the marks
  # as it passes (`WireSecrets.scan_stamp/2`) and gives up at the first.
  # Where it is not written (no spool, no list of made files, at or under
  # the threshold, over the instance's ceiling for one body, a mark) it is
  # read into memory and goes on as the bytes,
  # as a step that read the body whole left it, its size claimed from the
  # held-bytes budget as the step's read would claim it
  # (`settle_in_memory/3`).
  defp settle_body(
         {:applied, %{body: %JsonDoc{} = doc} = after_step, _out} = result,
         step,
         frame,
         deadline
       ) do
    with [_ | _] = opts <- Map.get(after_step, :spool),
         size = JsonDoc.size(doc),
         true <- size > Keyword.fetch!(opts, :threshold),
         true <- size <= HeldDiskBudget.body_max_bytes(),
         made when is_list(made) <- Process.get(@made_key) do
      write_settled(doc, opts, made, result, step, frame, deadline)
    else
      _in_memory -> settle_in_memory(result, step, frame)
    end
  end

  defp settle_body(
         {:applied, %{body: {:inline, bytes}, spool: [_ | _] = opts} = after_step, _out} = result,
         step,
         frame,
         deadline
       ) do
    with true <- after_step.body !== frame.body,
         true <- byte_size(bytes) > Keyword.fetch!(opts, :threshold),
         true <- goes_on?(frame, byte_size(bytes)),
         made when is_list(made) <- Process.get(@made_key),
         false <- stamp_held?(after_step.ex, bytes) do
      write_settled(bytes, opts, made, result, step, frame, deadline)
    else
      _stays -> result
    end
  end

  defp settle_body(result, _step, _frame, _deadline), do: result

  # Whether a body of `size` bytes goes on to the codec as the step left
  # it: within the phase's cap, or past it in a pipeline that warns
  # (`within_cap/3`), and within the instance's ceiling for one body.
  defp goes_on?(%{cap: cap} = frame, size) when is_integer(cap) and size > cap,
    do: warns_on_write?(frame) and size <= HeldDiskBudget.body_max_bytes()

  defp goes_on?(_frame, size), do: size <= HeldDiskBudget.body_max_bytes()

  defp stamp_held?(ex, bytes),
    do: Map.get(ex, :secrets, []) != [] and WireSecrets.may_hold_stamp?(bytes)

  # An edited file's document read into memory, under a claim for its
  # size (`BodyClaim`) while it is read: refused, the step fails as a step
  # whose read is refused does (`claim_refused/3`), a body over the whole
  # budget as its size. A file that cannot be read fails it as a body that
  # cannot be held.
  defp settle_in_memory({:applied, %{body: %JsonDoc{} = doc} = after_step, out}, step, frame) do
    case BodyClaim.claim(JsonDoc.size(doc), BodyClaim.wait_left()) do
      {:ok, claim} ->
        try do
          text = JsonDoc.to_binary(doc)

          rehome(fn built ->
            if built == doc, do: %{doc | source: {:inline, text}}, else: built
          end)

          {:applied, %{after_step | body: {:inline, text}}, out}
        rescue
          error in File.Error ->
            Logger.error("Reading the body a step edited failed: #{Exception.message(error)}")
            settle_failed(step, frame, :spool_failed)
        after
          if claim, do: BodyClaim.release(claim)
        end

      {:error, refusal} ->
        {:failed, claim_refused(step, frame, refusal), frame}
    end
  end

  # `content` (the bytes, or an edited file's document) written to a file
  # of the runner's own, which the frame goes on with.
  defp write_settled(content, opts, made, {:applied, after_step, out}, step, frame, deadline) do
    left_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    stamped? = Map.get(after_step.ex, :secrets, []) != []

    case write_out(content, opts, left_ms, stamped?) do
      {:ok, {:file, _path, _size} = file} ->
        budget = Keyword.get(opts, :disk_budget, HeldDiskBudget)
        made = release_superseded(made, frame, after_step)
        Process.put(@made_key, [{file, budget, frame.scope} | made])
        rehome_on_file(content, file)
        {:applied, %{after_step | body: file}, out}

      {:error, :timeout} ->
        {:failed,
         step_error(
           step,
           frame,
           "timeout",
           "the step was stopped after its time left, writing the " <>
             "#{phase_side_word(frame.phase)} body it left to disk"
         ), frame}

      {:error, :stamped} ->
        settle_in_memory({:applied, after_step, out}, step, frame)

      {:error, cause} ->
        settle_failed(step, frame, cause)
    end
  end

  defp settle_failed(step, frame, cause) do
    unheld = Unheld.spool(cause)
    side = phase_side(frame.phase)

    {:failed,
     step_error(
       step,
       frame,
       Unheld.error_type(unheld),
       "the #{phase_side_word(frame.phase)} body this step left could not be " <>
         "written to disk: #{unheld.message}",
       Unheld.status(unheld, side),
       retry_after_ms: Unheld.retry_after_ms(unheld, side)
     ), frame}
  end

  # The new file claims its whole size from the disk budget at once
  # (`declared:`); the hold's recording-only options do not apply to it.
  # Written in a task stopped after `left_ms`: a stopped write's partial
  # file and its claim go here, found by the record id the spool names it
  # by (`BodyStorage.generate_file_path/4`).
  # An edited file's document is streamed (`JsonDoc.stream/1`) in the
  # task, which opens the file it reads; with `stamped?` its chunks are
  # searched for the marks as they pass, and the first gives the write up
  # (`{:error, :stamped}`), its partial file removed.
  defp write_out(content, opts, left_ms, stamped?) do
    side = "#{Keyword.fetch!(opts, :side)}-edited-#{System.unique_integer([:positive])}"

    {size, chunks} =
      case content do
        %JsonDoc{} = doc when stamped? -> {JsonDoc.size(doc), fn -> unstamped(doc) end}
        %JsonDoc{} = doc -> {JsonDoc.size(doc), fn -> JsonDoc.stream(doc) end}
        bytes -> {byte_size(bytes), fn -> bytes end}
      end

    opts =
      opts
      |> Keyword.drop([:max_size, :recording])
      |> Keyword.put(:side, side)
      |> Keyword.put(:declared, size)

    task =
      Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
        try do
          opts |> BodySpool.open() |> BodySpool.write_all(chunks.())
        catch
          :throw, {__MODULE__, :stamped} -> {:error, :stamped}
        end
      end)

    case Task.yield(task, left_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:error, :stamped}} ->
        remove_partial(opts)
        {:error, :stamped}

      {:ok, result} ->
        result

      {:exit, reason} ->
        Logger.error(
          "Writing the body a step left to disk failed (#{inspect(reason, limit: 10)}); " <>
            "its partial file is removed"
        )

        remove_partial(opts)
        {:error, :spool_failed}

      nil ->
        Logger.error(
          "Writing the body a step left to disk was stopped at the step's time left; " <>
            "its partial file is removed"
        )

        remove_partial(opts)
        {:error, :timeout}
    end
  end

  defp remove_partial(opts) do
    record_id = "#{Keyword.fetch!(opts, :exchange_id)}-held-#{Keyword.fetch!(opts, :side)}"
    budget = Keyword.get(opts, :disk_budget, HeldDiskBudget)
    dir = BodyStorage.date_dir(Keyword.get(opts, :tenant_id), Date.utc_today())

    for path <- Path.wildcard(Path.join(dir, record_id <> "_*")) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Logger.error("Removing #{path} failed: #{inspect(reason)}")
      end

      HeldDiskBudget.release(path, budget)
    end

    :ok
  end

  defp unstamped(doc) do
    Stream.transform(JsonDoc.stream(doc), <<>>, fn chunk, carry ->
      case WireSecrets.scan_stamp(carry, chunk) do
        :marked -> throw({__MODULE__, :stamped})
        {:clean, carry} -> {[chunk], carry}
      end
    end)
  end

  # The documents the step built (noted in this process by now,
  # `invoke_in_task/5`) over the bytes it left, or the edited document
  # itself, read the file from here on.
  defp rehome_on_file(%JsonDoc{} = doc, file) do
    rehome(fn
      ^doc ->
        case JsonDoc.written(doc, file) do
          {:ok, written} -> written
          {:error, :size} -> nil
        end

      built ->
        built
    end)
  end

  defp rehome_on_file(bytes, file), do: rehome(&JsonDoc.on_handle(&1, [{bytes, file}]))

  defp rehome(fun) do
    for {kind, doc} <- JsonDoc.take_built(),
        kept = fun.(doc),
        kept != nil,
        do: JsonDoc.note_built(kind, kept)

    :ok
  end

  # A file this step's input body was, made in this frame's scope or in a
  # call nested in it whose body came back to it: nothing but the frame
  # names it once the step has replaced it, so it goes now, unless it is
  # the result a called pipeline hands back (`last_value`). A file made
  # in an outer scope stays until the phase ends: the caller's frame, put
  # back when a call fails, may still hold it.
  defp release_superseded(made, %{body: {:file, _, _} = input} = frame, after_step) do
    if input in [Map.get(frame, :last_value), Map.get(after_step, :last_value)] do
      made
    else
      {gone, kept} =
        Enum.split_with(made, fn {file, _budget, scope} ->
          file == input and within_scope?(scope, frame.scope)
        end)

      for {file, budget, _scope} <- gone, do: BodySpool.release_body(file, budget)
      kept
    end
  end

  defp release_superseded(made, _frame, _after_step), do: made

  defp within_scope?(scope, outer), do: scope == outer or String.starts_with?(scope, outer <> ">")

  # A For each iteration's files (made under `scope` or a call nested in
  # it): its frame is dropped (`item_done/4`), so nothing names them,
  # except the outer frame's own body.
  defp release_scope(scope, outer_body) do
    case Process.get(@made_key) do
      [_ | _] = made ->
        {gone, kept} =
          Enum.split_with(made, fn {file, _budget, made_in} ->
            file != outer_body and within_scope?(made_in, scope)
          end)

        for {file, budget, _scope} <- gone, do: BodySpool.release_body(file, budget)
        Process.put(@made_key, kept)

      _none ->
        :ok
    end
  end

  # Releases the files this phase made (`settle_body/4`, `note_made/3`)
  # except those in `kept`: the result's body and the request body the
  # exchange keeps, which are the caller's. A file a later step replaced in an outer scope
  # than the one it was made in waits for this (`release_superseded/3`).
  defp release_made(kept) do
    case Process.get(@made_key) do
      [_ | _] = made ->
        for {file, budget, _scope} <- made,
            file not in kept,
            do: BodySpool.release_body(file, budget)

        Process.put(@made_key, [])

      _none ->
        :ok
    end
  end

  # A pipeline that warns lets a larger body a step leaves go on, but not
  # in a trigger's message run, where a body past the limit is refused.
  defp warns_on_write?(%{ex: %{no_bypass?: true}}), do: false
  defp warns_on_write?(frame), do: warns_over_limit?(frame.pipeline)

  # Whether `pipeline` refuses a body it cannot take in an exchange `ex`:
  # by its own `over_limit`, or always in a run that never bypasses.
  defp refuses_in?(_pipeline, %{no_bypass?: true}), do: true
  defp refuses_in?(pipeline, _ex), do: refuses_unheld?(pipeline)

  defp call_plan_body(step, context, frame, plan) do
    case Map.get(step, :streams?) || StepKinds.streams(step.module, step.opts) do
      true when frame.ex.stream_probe? ->
        {:applied, frame, outcome(step, frame, :streamed, %{}, nil)}

      true ->
        # A `call/3` plugin's start reads its inputs through its step's
        # signature, as a held body's does (`CallAdapter.stream_init/3`
        # takes `adapter` off again).
        context =
          context
          |> Map.put(:content_type, frame.content_type)
          |> with_view(step, frame, fn -> body_view(frame, nil) end)
          |> Map.put(:adapter, Map.get(step, :adapter))

        {us, {reductions, started}} =
          :timer.tc(fn ->
            Reductions.measure(fn ->
              stream_start(step, context, frame)
            end)
          end)

        planned(started, step, frame, plan, %{us: us, reductions: reductions})

      {:holds, reason} ->
        label = "step #{Map.get(step, :id) || Map.get(step, :path)} (#{step.plugin})"
        frame = put_stream_plan(frame, {:hold, "#{label}: #{reason}"})
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}
    end
  end

  # `init`: the time and reductions `CallAdapter.stream_init/3` took, the first part of
  # the step's `time_us` and `reductions` (`stream_finish/1` adds the rest).
  defp planned({:ok, first, state}, step, frame, plan, init),
    do: plan_filter(step, frame, plan, first, state, init)

  defp planned({:ok, first, state, %{content_type: type}}, step, frame, plan, init) do
    case Alternera.Plugin.check_content_type(type) do
      :ok ->
        frame = %{frame | content_type: type}
        plan_filter(step, frame, plan, first, state, Map.put(init, :content_type, type))

      {:error, reason} ->
        {:failed, step_error(step, frame, "invalid_content_type", reason), frame}
    end
  end

  defp planned({:error, type, message}, step, frame, _plan, _init),
    do: {:failed, step_error(step, frame, type, message), frame}

  defp planned({:skip, reason}, step, frame, _plan, _init),
    do: {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

  defp plan_filter(step, frame, plan, first, state, init) do
    filter = %{
      # Unique by construction: it ties the filter's summary back to its
      # outcome (`stream_outcomes/2`) whatever the step's path.
      key: make_ref(),
      module: step.module,
      first: first,
      state: state,
      bytes_in: 0,
      bytes_out: 0,
      time_us: init.us,
      reductions: init.reductions,
      client?: frame.phase == :response_body,
      step: failure_identity(step, frame)
    }

    filter = %{filter | first: client_piece(filter, first)}

    # The content type its start set goes on the outcome, which a skip at
    # the finish keeps (`streamed_outcome/2`).
    summary = Map.take(init, [:content_type])

    out =
      step |> outcome(frame, :streamed, summary, nil) |> Map.put(:stream_key, filter.key)

    {:applied, put_stream_plan(frame, [filter | plan]), out}
  end

  # What a streamed response step writes before and after the body goes to
  # the client: a secret reference a step stamped into it goes without the
  # exchange's token (`Pipelines.WireSecrets`). The body between passes as
  # it came: a step writes no reference into it.
  defp client_piece(%{client?: true}, piece),
    do: piece |> IO.iodata_to_binary() |> WireSecrets.unstamp()

  defp client_piece(_filter, piece), do: piece

  defp put_stream_plan(frame, plan), do: %{frame | ex: Map.put(frame.ex, :stream_plan, plan)}

  # A body not held that no matched pipeline refuses (the door found no
  # step holding it, as when the only one is in a pipeline a script calls
  # by name): in a run that never bypasses, a step that holds it fails
  # with the refusal all the same, unless the message has no body.
  defp unheld_refusal(step, %{ex: %{no_bypass?: true}} = frame, reason) do
    case Unheld.from_reason(reason) do
      %Unheld{kind: :absent} ->
        nil

      unheld ->
        side = if frame.phase == :request_body, do: :request, else: :response

        if Map.get(frame, :bodiless?) != true and
             holds_body?(step, frame.phase, frame_callees(frame)),
           do:
             step_error(
               step,
               frame,
               Unheld.error_type(unheld),
               unheld.message,
               Unheld.status(unheld, side),
               retry_after_ms: Unheld.retry_after_ms(unheld, side)
             )
    end
  end

  defp unheld_refusal(_step, _frame, _reason), do: nil

  defp refusing?(%{ex: %{no_bypass?: true}}, %{}), do: true
  defp refusing?(frame, %{pipelines: ids}), do: pipeline_id(frame.pipeline) in ids
  defp refusing?(_frame, _refused), do: false

  defp call_unheld(step, context, frame, nil), do: call_held_body(step, context, frame)

  defp call_unheld(step, context, frame, reason) do
    cond do
      # A step that follows reads no body: it is in this phase only to run
      # after the steps before it, so it runs when there is no body too.
      phase_free?(step) or Map.get(step, :follows?) == true ->
        call_held_body(step, context, frame)

      body_required?(step) and
          (Map.get(frame, :bodiless?) != true or runs_bodiless?(step)) ->
        context =
          context
          |> Map.put(:unheld, reason)
          |> Map.put(:body_absent?, Map.get(frame, :absent?) == true)

        call_held_body(step, context, frame)

      true ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}
    end
  end

  @doc """
  Whether a pipeline refuses a body the proxy cannot hold for its body
  steps: its `over_limit` is anything but `"bypass"` (the default is
  `"refuse"`).
  """
  @spec refuses_unheld?(map()) :: boolean()
  def refuses_unheld?(pipeline) when is_map(pipeline) do
    value =
      case Map.fetch(pipeline, :over_limit) do
        {:ok, value} -> value
        :error -> Map.get(pipeline, "over_limit")
      end

    value != "bypass"
  end

  @doc """
  Whether a pipeline runs its body steps on a body over its limit and
  says so (`over_limit` `"warn"`) rather than refusing or bypassing it.
  """
  @spec warns_over_limit?(map()) :: boolean()
  def warns_over_limit?(pipeline) when is_map(pipeline) do
    value =
      case Map.fetch(pipeline, :over_limit) do
        {:ok, value} -> value
        :error -> Map.get(pipeline, "over_limit")
      end

    value == "warn"
  end

  @doc """
  Whether `step` holds `phase`'s body (`:request_body` or
  `:response_body`): it runs in that phase on the body, so it cannot run
  when the proxy does not hold it. A step that answers or fails wherever
  the walk reaches it (Respond, Fail), a phase-neutral one (it reads no
  body and writes only variables) and one that follows the body step
  before it (`follows?`) do not, except a Call that follows one, which
  holds the body when its callee does. A step that streams the body counts: it
  runs only where the body is held or streamed, never on a body not held.
  """
  @spec holds_body?(
          map(),
          :request_body | :response_body,
          CallTargets.callees() | nil,
          map() | nil
        ) :: boolean()
  def holds_body?(step, phase, callees \\ nil, directives \\ nil)
      when phase in [:request_body, :response_body] do
    needs = %{callees: callees, depth: 0, directives: directives, holding?: true}

    asks_for?(step, phase, needs) and not phase_free?(step) and
      (Map.get(step, :follows?) != true or call?(step))
  end

  # A Call that follows holds the body when its callee does (`runs_in?/3`).
  defp call?(step) when not is_map_key(step, :construct), do: call?(with_construct(step))
  defp call?(step), do: step.construct == :call

  @doc """
  The steps of the pipeline a Call step runs (looked up now) whose head
  work it would never do because the call is entered in `phase`, a body
  phase: those its side's head alone runs, which neither write only
  variables nor answer or fail wherever the walk reaches them, and those
  that check the head before their body run (`checks_head: true`), whose
  head run never happens; the same of the pipelines its own Call steps run,
  as deep as calls go. Their ids or paths, empty when the callee is not
  found. A Call that follows the body step before it is entered in that
  phase (`Prepare`'s `call_follows?`).
  """
  @spec unreached_on_body_entry(map(), :request_body | :response_body) :: [String.t()]
  def unreached_on_body_entry(step, phase) when phase in [:request_body, :response_body],
    do: step |> unreached_on_entry(phase, nil, 0) |> Enum.uniq()

  defp unreached_on_entry(_step, _phase, _callees, depth) when depth >= @max_call_depth, do: []

  defp unreached_on_entry(step, phase, callees, depth) do
    case needs_callee(step, callees) do
      {:ok, callee} ->
        inner = Map.get(callee, :callees) || callees

        callee
        |> callee_nodes(phase_side(phase))
        |> Node.steps_in()
        |> Enum.reject(&(Map.get(&1, :disabled) == true))
        |> Enum.flat_map(fn called ->
          cond do
            call?(called) -> unreached_on_entry(called, phase, inner, depth + 1)
            head_work_missed?(called, phase) -> [Map.get(called, :id) || Map.get(called, :path)]
            true -> []
          end
        end)

      :error ->
        []
    end
  end

  defp head_work_missed?(step, phase),
    do: (missed_head?(step, phase) and not phase_free?(step)) or two_phase?(step)

  @doc """
  Whether any step of `pipelines`' sections for `phase` holds the body
  (`holds_body?/2`), wherever it stands in the flow: the steps a refusal
  can fail (`Streaming.BodyRewrite.unheld/5`), and what the editor and the
  pipeline list mark when the tenant's body transformations are off.
  """
  @spec holding_body_steps?([pipeline()], :request_body | :response_body) :: boolean()
  def holding_body_steps?(pipelines, phase)
      when is_list(pipelines) and phase in [:request_body, :response_body] do
    Enum.any?(pipelines, fn pipeline ->
      callees = Map.get(pipeline, :callees)
      directives = Map.get(pipeline, :fill_directives)
      Enum.any?(section_steps(pipeline, phase), &holds_body?(&1, phase, callees, directives))
    end)
  end

  @doc """
  Whether any step of `pipelines`' section for `phase` (`:request_body` or
  `:response_body`) runs in that phase and requires the body
  (`body_required: true`): the codec then runs the phase for a body it could
  not hold (`run_body/6`'s `unheld:`) instead of skipping it.
  """
  @spec requires_body?([pipeline()], :request_body | :response_body) :: boolean()
  def requires_body?(pipelines, phase) when is_list(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      needs = needs_context(pipeline)

      Enum.any?(
        section_steps(pipeline, phase),
        &(asks_for?(&1, phase, needs) and body_required?(&1))
      )
    end)
  end

  def requires_body?(_pipelines, _phase), do: false

  @doc """
  Whether the body phase `phase` of `pipelines` must run although the codec
  holds no body (`run_body/6`'s `unheld:`): a step of the side runs in
  that phase and either requires the body (`requires_body?/2`) or answers or
  fails wherever the walk reaches it (Respond, Fail) or follows the steps
  before it (`Plugin.Signature.follows?/1`). With `bodiless: true`
  (the message has no body by the protocol) only the latter count, and a
  required-body step that runs there too (`runs_bodiless: true`). On the
  request side it must also run when the innermost pipeline's flow has no
  pivot and a step of it runs there: the phase makes its answer (or fails
  it `no_response`), and nothing else would.
  """
  @spec runs_unheld?([pipeline()], :request_body | :response_body, keyword()) :: boolean()
  def runs_unheld?(pipelines, phase, opts \\ [])

  def runs_unheld?(pipelines, phase, opts) when is_list(pipelines) do
    bodiless? = Keyword.get(opts, :bodiless, false) == true

    Enum.any?(pipelines, fn pipeline ->
      needs = needs_context(pipeline)

      Enum.any?(section_steps(pipeline, phase), fn step ->
        asks_for?(step, phase, needs) and
          (Map.get(step, :any_phase?) == true or Map.get(step, :follows?) == true or
             (body_required?(step) and (not bodiless? or runs_bodiless?(step))))
      end) or waiting_choice?(pipeline, phase) or caching_body?(pipeline, phase)
    end) or (phase == :request_body and answers_in_body?(pipelines))
  end

  def runs_unheld?(_pipelines, _phase, _opts), do: false

  # The innermost applied pipeline has no pivot and a step of its request
  # side runs in the request body phase: that phase makes the answer.
  defp answers_in_body?([_ | _] = pipelines) do
    last = List.last(pipelines)
    pivotless?(last) and request_body_side?(last)
  end

  defp answers_in_body?(_pipelines), do: false

  # Whether a section holds a choice that waits for the body: it is decided
  # only in the body phase, which must run for it (held or not) and cannot
  # stream past it.
  defp waiting_choice?(pipeline, phase) when phase in [:request_body, :response_body] do
    pipeline |> section_nodes(phase) |> Enum.any?(&waits_within?/1)
  end

  defp waiting_choice?(_pipeline, _phase), do: false

  defp waits_within?(%{type: :choice, waits?: true}), do: true
  defp waits_within?(%{type: :cache, waits?: true}), do: true

  defp waits_within?(%{type: type} = node) when type in [:cache, :throttle, :circuit_breaker],
    do: Enum.any?(node.steps, &waits_within?/1)

  defp waits_within?(%{type: :choice} = node),
    do: Enum.any?(Enum.flat_map(node.branches, & &1.steps) ++ node.otherwise, &waits_within?/1)

  defp waits_within?(%{type: :try} = node),
    do: Enum.any?(node.steps ++ Enum.flat_map(node.catches, & &1.steps), &waits_within?/1)

  defp waits_within?(_step), do: false

  # Whether a section holds a cache container whose fill ends in this body
  # phase (`prepare_cache/4`): the phase must run for it, held or not, so
  # the fill ends there (stored, or `body_unheld`), and it holds the body,
  # whose changes are part of the entry.
  defp caching_body?(pipeline, phase) when phase in [:request_body, :response_body] do
    pipeline
    |> section_nodes(phase)
    |> Node.flatten("", skip_disabled: true)
    |> Enum.any?(fn {node, _path} ->
      match?(%{type: :cache, disabled: false, body_phase: ^phase}, node)
    end)
  end

  defp caching_body?(_pipeline, _phase), do: false

  # Read from the prepared step (`Prepare`, through `StepKinds.flag/4`);
  # a step prepared before it carried the flag asks the adapter.
  defp body_required?(%{body_required?: required?}), do: required? == true

  defp body_required?(%{module: module, opts: opts} = step) do
    Code.ensure_loaded?(module) and
      StepKinds.flag(module, :body_required?, opts, Map.get(step, :adapter))
  end

  defp body_required?(_step), do: false

  defp runs_bodiless?(%{runs_bodiless?: runs?}), do: runs? == true

  defp runs_bodiless?(%{module: module, opts: opts} = step) do
    Code.ensure_loaded?(module) and
      StepKinds.flag(module, :runs_bodiless?, opts, Map.get(step, :adapter))
  end

  defp runs_bodiless?(_step), do: false

  defp call_held_body(step, context, frame) do
    started = System.monotonic_time(:millisecond)
    frame = index_always(frame, Map.get(context, :time_left_ms, @default_timeout_ms))
    context = spent(context, System.monotonic_time(:millisecond) - started)
    body = frame.body || {:inline, <<>>}

    # The prepared context is a literal shared by every exchange; the
    # content type is this message's, as the earlier steps left it.
    context =
      context
      |> Map.put(:content_type, frame.content_type)
      |> with_view(step, frame, fn -> body_view(frame, body) end)

    result =
      step
      |> invoke(frame.phase, [body, step.opts, context], context)
      |> outside(step, context)
      |> skip_keeping()
      |> note_made(body, frame.scope)

    case result do
      {:ok, new_body, %{} = summary} when Body.is_body(new_body) ->
        frame = note_would_write(frame, summary)

        {:applied, %{frame | body: Body.wrap(new_body)},
         outcome(step, frame, :applied, summary, nil)}
        |> keep_values(step, body_output(%{}, step, new_body))

      {:ok, new_body, %{} = summary, %{} = extras}
      when Body.is_body(new_body) ->
        applied_body(step, frame, Body.wrap(new_body), summary, extras)

      {:skip, reason, %{} = kept} ->
        held_skip(step, frame, reason, kept)

      other ->
        # The shape only: a result holds the body, which is never logged.
        step_result(other, step, frame, &describe_result/1)
    end
  catch
    kind, reason ->
      log_crash(step, frame, kind, reason, __STACKTRACE__)

      {:failed, step_error(step, frame, "crashed", caught_message(kind, reason, __STACKTRACE__)),
       frame}
  end

  # A file a step wrote the body it leaves to (`Plugin.Host.open_body_spool/2`,
  # named `-edited-N`, `BodyStorage.edited_file?/1`), as its result or as a
  # write of its view (Script sets its own body through `writes`), noted
  # for `run_body/6` to release at the phase's end unless its result
  # carries it: whether the step's body goes on, fails its cap or is
  # replaced by a later step, nothing else releases it. Only where
  # `run_body/6` keeps the list: a pipeline a Script calls runs in the
  # step's own process.
  defp note_made(result, given, scope) do
    case Process.get(@made_key) do
      made when is_list(made) ->
        listed = for {file, _budget, _scope} <- made, do: file

        files =
          for {:file, path, _size} = file <- Enum.uniq(made_bodies(result)),
              file != given and file not in listed and BodyStorage.edited_file?(path),
              do: {file, HeldDiskBudget, scope}

        if files != [], do: Process.put(@made_key, files ++ made)

      _none ->
        :ok
    end

    result
  end

  defp made_bodies({:ok, body, _summary}), do: [body]

  defp made_bodies({:ok, body, _summary, %{} = extras}),
    do: [body | for({_at, value} <- Map.get(extras, :writes, []), do: value)]

  defp made_bodies(_result), do: []

  # A skip keeps nothing, or (a streaming step's skip at its finish after
  # its start set the content type) the content type: it stays, as it does
  # when the body streams (`streamed_outcome/2`), and the outcome records it.
  defp skip_keeping({:skip, reason}), do: {:skip, reason, %{}}
  defp skip_keeping(result), do: result

  defp held_skip(step, frame, reason, %{content_type: type}) do
    case extra_content_type(type, frame.content_type) do
      {:ok, type} ->
        summary = %{reason: reason, content_type: type}
        {:skip, %{frame | content_type: type}, outcome(step, frame, :skipped, summary, nil)}

      {:error, error_type, message} ->
        {:failed, step_error(step, frame, error_type, message), frame}
    end
  end

  defp held_skip(step, frame, reason, kept) when kept == %{},
    do: {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

  defp held_skip(step, frame, _reason, kept) do
    message = "invalid result a skip keeping #{inspect(Map.keys(kept))}"
    {:failed, step_error(step, frame, "invalid_result", message), frame}
  end

  # A step that set a content type or wrote other locations: the content
  # type is kept when it is one header value, and the writes when every
  # one is allowed and succeeds; otherwise the step fails, leaving body,
  # type and exchange as they stood.
  defp applied_body(step, frame, new_body, summary, extras) do
    {frame, calls} = adopt_calls(frame, extras)
    new_body = called(step, new_body, calls, frame.body)

    result = applied_body_writes(step, frame, new_body, summary, adoptable(extras, calls))

    # The body the step left, its writes to it included: a step that
    # edited it through its inputs (`Plugin.Inputs.edit_json/3`) returned
    # the body it got.
    left =
      case result do
        {:applied, %{body: body}, _out} -> body
        _failed -> new_body
      end

    result
    |> keep_values(step, body_output(extras, step, left))
    |> put_calls(calls)
  end

  defp applied_body_writes(step, frame, new_body, summary, extras) do
    with {:ok, new_type} <- extra_content_type(Map.get(extras, :content_type), frame.content_type),
         {:ok, frame, outcome} <-
           body_writes(step, frame, new_body, new_type, extras, summary) do
      {:applied, frame, outcome}
    else
      {:error, type, reason} -> {:failed, step_error(step, frame, type, reason), frame}
    end
  end

  defp extra_content_type(nil, content_type), do: {:ok, content_type}

  defp extra_content_type(value, _content_type) do
    case Alternera.Plugin.check_content_type(value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, "invalid_result", "invalid content type: #{reason}"}
    end
  end

  defp body_writes(
         step,
         frame,
         new_body,
         new_type,
         %{writes: [_ | _] = writes} = extras,
         summary
       ),
       do: body_written(step, frame, new_body, new_type, writes, extras, summary)

  defp body_writes(step, frame, new_body, new_type, _extras, summary) do
    frame = note_would_write(frame, summary)

    {:ok, %{frame | body: new_body, content_type: new_type},
     outcome(step, frame, :applied, summary, nil)}
  end

  defp body_written(step, frame, new_body, new_type, writes, extras, summary) do
    case write_or_adopt(extras, writes, frame, step, fn -> body_view(frame, new_body) end) do
      {:ok, view, changes} ->
        context = new_context(frame.ex, view)
        response = if building_frame?(frame), do: frame.ex.response, else: view.response

        {request, response} = untyped_messages(frame, view.request, response)

        ex =
          put_context(
            %{frame.ex | vars: view.vars, request: request, response: response},
            frame,
            view
          )

        body = body_after(view, frame.phase, new_body, writes)

        written =
          %{frame | body: body, content_type: new_type, ex: ex}
          |> building_from_view(view)
          |> note_building(frame, step)

        applied = outcome(step, written, :applied, summary, nil)

        {:ok, written,
         applied |> with_vars(view.vars) |> with_context(context) |> with_changes(changes)}

      {:error, reason} ->
        {:error, "write_refused", reason}
    end
  end

  # Only a frame `with_phase_type/2` overlaid has a header to put back.
  defp untyped_messages(%{content_type: type, arrived_type: arrived} = frame, request, response)
       when is_binary(type) and type != arrived do
    case frame.phase do
      :request_body -> {unphase_type(request, frame.ex.request, :request_body), response}
      :response_body -> {request, unphase_type(response, frame.ex.response, :response_body)}
    end
  end

  defp untyped_messages(_frame, request, response), do: {request, response}

  defp body_key(:request_body), do: :request_body
  defp body_key(:response_body), do: :response_body

  # The body a step leaves: the view's, when one of its writes went to the
  # body (a path in it); else the one it returned, which hands back the
  # handle a spooled body came as (`same_body/3`). The view of a scratch
  # the step handed back holds the body as read for the step, so taking it
  # would load a spooled body the step did not touch into memory for every
  # step after, and drop its JSON document (`keep_built_docs/3`).
  #
  # A body a write edited over its file is the document of the edit
  # (`JsonDoc.body/1`), which stays one until the step's end, where
  # `settle_body/4` writes it out.
  defp body_after(view, phase, new_body, writes) do
    if Enum.any?(writes, &match?({%{in: ^phase}, _value}, &1)),
      do: view |> Map.fetch!(body_key(phase)) |> wrap_body(),
      else: if(is_nil(new_body), do: new_body, else: Body.wrap(new_body))
  end

  defp wrap_body(%JsonDoc{} = doc), do: doc
  defp wrap_body(body), do: Body.wrap(body)

  # A body's size, an edited file's document (`body_after/4`) included.
  defp body_size(%JsonDoc{} = doc), do: JsonDoc.size(doc)
  defp body_size(body), do: Body.size(body)

  # ── answers and errors from a step ─────────────────────────────────────

  # An answer goes to the client, never to an upstream: a secret reference
  # a step stamped into it goes as the setting writes it,
  # `{{secret.NAME}}`, without the exchange's token (`Pipelines.WireSecrets`).
  defp responded(step, frame, answer, extras) do
    case check_answer(answer) do
      {:ok, answer} ->
        answer = %{
          answer
          | headers: WireSecrets.unstamp_term(answer.headers),
            body: WireSecrets.unstamp(answer.body)
        }

        summary = Map.get(extras, :summary, %{status: answer.status})
        {:respond, answer, frame, outcome(step, frame, :responded, summary, nil)}

      {:error, reason} ->
        {:failed, step_error(step, frame, "invalid_result", "invalid answer: #{reason}"), frame}
    end
  end

  @doc """
  Checks an answer a step returned (`{:respond, answer, extras}`): a status
  of 100..599, headers as `{name, value}` pairs (or a map) of a valid name
  and a one-line value, a body (a binary, or a `Plugin.Body` handle: a
  response cache's hit streams a file), and an optional content type
  (`Alternera.Plugin.check_content_type/1`). Returns the answer in the
  shape the codecs serve (`%{status, headers, body, content_type}`, headers
  a list), or `{:error, reason}`.
  """
  @spec check_answer(term()) :: {:ok, Result.answer()} | {:error, String.t()}
  def check_answer(%{status: status} = answer) when is_integer(status) and status in 100..599 do
    headers = answer |> Map.get(:headers, []) |> Enum.to_list()
    body = Map.get(answer, :body) || <<>>
    content_type = Map.get(answer, :content_type)

    trailers = Map.get(answer, :trailers) || []

    with :ok <- check_headers(headers),
         :ok <- if(Body.is_body(body), do: :ok, else: {:error, "the body is not a binary"}),
         :ok <- check_trailers(trailers),
         :ok <-
           if(is_nil(content_type),
             do: :ok,
             else: Alternera.Plugin.check_content_type(content_type)
           ) do
      checked = %{
        status: status,
        headers: Enum.map(headers, fn {name, value} -> {to_string(name), to_string(value)} end),
        body: body,
        content_type: content_type
      }

      # Trailers go with a body that has them (a cached response's); an
      # answer without leaves the key out, as before.
      {:ok, if(trailers == [], do: checked, else: Map.put(checked, :trailers, trailers))}
    end
  end

  def check_answer(%{status: status}),
    do: {:error, "status #{inspect(status)} is not in 100..599"}

  def check_answer(_answer), do: {:error, "an answer is a map with a status"}

  # An answer's trailers: header lines as its headers are, none of them
  # one that frames the body.
  defp check_trailers(trailers) when is_list(trailers) do
    if Enum.all?(trailers, &match?({name, value} when is_binary(name) and is_binary(value), &1)),
      do: check_headers(trailers),
      else: {:error, "the trailers are not a list of {name, value} text pairs"}
  end

  defp check_trailers(_trailers), do: {:error, "the trailers are not a list"}

  defp check_headers(headers) do
    Enum.reduce_while(headers, :ok, fn
      {name, value}, :ok when (is_binary(name) or is_atom(name)) and is_binary(value) ->
        cond do
          not H1Grammar.token?(to_string(name)) ->
            {:halt, {:error, "header name #{inspect(name)} is not a token"}}

          String.match?(value, ~r/[\x00-\x08\x0A-\x1F\x7F]/) ->
            {:halt, {:error, "header #{name} holds a line break or a control character"}}

          HeaderUtils.lower_in?(to_string(name), ["content-length", "transfer-encoding"]) ->
            {:halt, {:error, "header #{name} frames the body and is set by the proxy"}}

          true ->
            {:cont, :ok}
        end

      other, :ok ->
        {:halt, {:error, "invalid header #{inspect(other, limit: 3)}"}}
    end)
  end

  # A failure that hands over what the step's To rows selected
  # (`Runner.Error`'s `outputs`).
  defp plugin_error(step, frame, type, message, %{} = extra) do
    error = plugin_error(step, frame, type, message, Map.get(extra, :status))

    %{
      error
      | target: target(Map.get(extra, :target)),
        on_purpose: if(Map.get(extra, :on_purpose) == true, do: true),
        outputs: present(Map.get(extra, :outputs)),
        header_vars: present(Map.get(extra, :header_vars)),
        request: present(Map.get(extra, :request)),
        response: present(Map.get(extra, :response)),
        outbound_us: Map.get(extra, :outbound_us),
        calls: calls(Map.get(extra, :calls)),
        retry_after_ms: retry_after_ms(Map.get(extra, :retry_after_ms)),
        summary: present(Map.get(extra, :summary))
    }
  end

  defp plugin_error(step, frame, type, message, status) do
    type = to_string(type)
    type = if Error.valid_type?(type), do: type, else: "failed"
    status = if is_integer(status) and status in 100..599, do: status
    error = step_error(step, frame, type, to_string(message), status)

    if declared_status?(step, frame, type, status),
      do: %{error | declared_status: true},
      else: error
  end

  # Whether the failure's status is one its type is declared with:
  # by the step's plugin on the settings it ran with (`raises/1`,
  # `refuses:`, `Fill.declared_statuses/2`), or by a Throttle or Circuit
  # breaker container whose refusal a Request step carries
  # (`Guards.refusal_status/1`).
  defp declared_status?(_step, _frame, _type, nil), do: false

  defp declared_status?(step, frame, type, status) do
    directives = Map.get(frame.ex, :directives, %{})

    status in Map.get(Fill.declared_statuses(step, directives), type, []) or
      Guards.refusal_status(type) == status
  end

  defp calls([_ | _] = calls), do: calls
  defp calls(_none), do: nil

  defp retry_after_ms(ms) when is_integer(ms) and ms > 0, do: ms
  defp retry_after_ms(_none), do: nil

  defp present(%{} = map) when map_size(map) > 0, do: map
  defp present(_none), do: nil

  # A Fail step's `error_target`, resolved: an empty one is no target, and
  # one longer than the answer carries is cut as the answer cuts it, so the
  # record and a handler see what the client sees.
  defp target(target) when is_binary(target) and target != "",
    do: ErrorAnswer.cut(target, ErrorAnswer.max_target_bytes())

  defp target(_none), do: nil

  # ── pipeline calls ─────────────────────────────────────────────────────

  # A call step runs the callee's section for the current side on the
  # current message and exchange, one level deeper, on the caller's budget.
  defp call_pipeline(step, context, frame) do
    depth = Map.get(frame.ex, :call_depth, 0)
    callee_id = call_target(step)

    if depth >= @max_call_depth do
      {:failed,
       step_error(
         step,
         frame,
         "depth_exceeded",
         "pipeline calls nest deeper than #{@max_call_depth}"
       ), frame}
    else
      case callee(step, frame, callee_id) do
        {:ok, callee} ->
          run_callee(step, callee, frame, depth, context)

        :error ->
          {:failed,
           step_error(
             step,
             frame,
             "not_found",
             "pipeline #{callee_id} is not enabled or does not exist"
           ), frame}
      end
    end
  end

  # The pipeline a call runs: one a Call step built in code carries
  # (`:callee`, prepared: the preview of a pipeline run as a call, which
  # runs the editor's version, saved or not), else a draft the preview was
  # given for it (`called_drafts`, the editors open beside the previewed
  # one in the Workbench, at any depth), else the tenant's enabled
  # pipeline by id or name (`CallTargets`).
  defp callee(%{opts: %{callee: %{} = callee}}, _frame, _callee_id), do: {:ok, callee}

  # A pipeline test run (spec 067) names its own callees, by id and by name
  # (`:pipeline_call_targets`, prepared): the editor's draft among them, and
  # no dependence on what this instance's engine has loaded.
  defp callee(_step, frame, callee_id) do
    callees = %{
      targets: Map.get(frame.ex, :call_targets),
      drafts: Map.get(frame.ex, :called_drafts)
    }

    CallTargets.find(callees, tenant_of(frame), callee_id)
  end

  # Whether this is the first phase the Call step runs in on this side of
  # the exchange: the callee's phase-neutral steps run then, and only then.
  # Kept with the choices' decisions, which outlive a phase.
  defp call_entry(step, section, frame) do
    # `fresh_scope/2` clears a call's entries by this key's shape.
    key = "call-entry:#{section}:#{frame.scope}>#{Map.get(step, :path)}"

    case Map.fetch(frame.ex.decisions, key) do
      {:ok, phase} ->
        {phase == Atom.to_string(frame.phase), frame}

      :error ->
        decisions = Map.put(frame.ex.decisions, key, Atom.to_string(frame.phase))
        {true, %{frame | ex: %{frame.ex | decisions: decisions}}}
    end
  end

  # A callee whose walk ended in a Return has ended on this side: kept with
  # the call's entry (`call_entry/3`) under the callee's scope, so a later
  # phase of the same call does not walk it again and run its steps of
  # that phase. `fresh_scope/2` clears it when the call starts afresh, and
  # when a For each's iteration ends (`item_done/4`).
  defp call_returned(sub, side) do
    decisions = Map.put(sub.ex.decisions, call_return_key(side, sub.scope), true)
    %{sub | ex: %{sub.ex | decisions: decisions}}
  end

  # `sub` comes from `fresh_scope/2`, which has cleared the call's return
  # in its entry phase.
  defp call_returned?(sub, side),
    do: Map.has_key?(sub.ex.decisions, call_return_key(side, sub.scope))

  # `fresh_scope/2` clears a call's returns by this key's shape.
  defp call_return_key(side, scope), do: "call-return:#{side}:#{scope}"

  @doc "The prepared nodes a call of `callee` runs on `side` of its caller."
  @spec callee_nodes(map(), :request | :response) :: [map()]
  def callee_nodes(callee, side) do
    case prepared_flow(callee) do
      %{call: %{^side => nodes}} -> nodes
      flow -> if side == :request, do: flow.request, else: flow.response
    end
  end

  # A step left without a pipeline (Pipeline chosen, none picked yet)
  # says so, rather than naming an empty one.
  defp not_found_message(id) when id in [nil, ""], do: "no pipeline is picked"
  defp not_found_message(id), do: "pipeline #{id} is not enabled or does not exist"

  defp call_target(%{opts: %{pipeline_id: id}}), do: id
  defp call_target(%{opts: opts}) when is_map(opts), do: Map.get(opts, "pipeline_id")
  defp call_target(_step), do: nil

  # The exchange's token, which the door minted when it read the request
  # head and put on the request it hands the steps (`:secret_token`).
  defp secret_token(frame) do
    case get_in(frame, [:ex, :request]) do
      %{} = request -> Map.get(request, :secret_token)
      _none -> nil
    end
  end

  # The store key a read or write uses: a pipeline test run's scoped
  # tenant (spec 067, `Store.Scope`), else the exchange's environment's
  # (`Store.Scope.environment/2`), the tenant's own for the default one.
  defp store_tenant(ex, tenant),
    do: Map.get(ex, :store_scope) || Scope.environment(tenant, Map.get(ex, :store_environment))

  # Whether a store write is skipped: a dry run's is, unless the run has a
  # private store of its own to write to (a pipeline test run).
  defp store_dry_run?(ex, dry_run?), do: dry_run? and is_nil(Map.get(ex, :store_scope))

  # A step reads and writes the store key `store_tenant/2` picks
  # (`Plugins.Store`, Lua `store.*`, a Response cache step): a pipeline
  # test run's private store, marked `store_private?` (a dry run writes
  # there), else its environment's. The context of the default
  # environment's steps carries neither, and they use the tenant's own.
  defp with_store_scope(context, ex) do
    case {Map.get(ex, :store_scope), Map.get(ex, :store_environment)} do
      {nil, nil} ->
        context

      {nil, environment_id} ->
        tenant = Map.get(context, :tenant_id)

        if is_binary(tenant),
          do: Map.put(context, :store_tenant, Scope.environment(tenant, environment_id)),
          else: context

      {scoped, _environment_id} ->
        context |> Map.put(:store_tenant, scoped) |> Map.put(:store_private?, true)
    end
  end

  # A preview that ignores cached entries (`ignore_cache?`) says so to a
  # Response cache step (`Plugin.Provisional.ResponseCache`).
  defp with_ignore_cache(context, %{ignore_cache?: true}),
    do: Map.put(context, :ignore_cache?, true)

  defp with_ignore_cache(context, _ex), do: context

  defp tenant_of(frame) do
    Map.get(frame.pipeline, :tenant_id) ||
      get_in(frame, [:ex, :request, :tenant_id])
  end

  # A callee runs its Before, own Implementation steps and After; its
  # pivot, when it holds one, is skipped (`prepare/2`'s `call`). A callee
  # that declares parameters gets them bound first (`Declarations.bind/3`:
  # defaults, types, required, no undeclared name), so none of its steps
  # runs on inputs it does not take.
  defp run_callee(step, callee, frame, depth, context) do
    # Each input holds at most what a variable may (`var_bytes/1`).
    with {:ok, inputs} <- callee_inputs(step, frame, context),
         :ok <- CallInputs.check_size(inputs, var_bytes(tenant_of(frame))),
         {:ok, inputs} <- CallInputs.read_bodies(inputs),
         {:ok, inputs} <-
           Declarations.bind(
             Map.get(callee, :parameters),
             inputs,
             Map.get(callee, :name) || call_target(step)
           ),
         # Again on what binding made: a default and a converted value are
         # held to the same cap.
         :ok <- CallInputs.check_size(inputs, var_bytes(tenant_of(frame))) do
      run_callee_flow(step, callee, frame, depth, inputs)
    else
      {:error, message} ->
        {:failed, step_error(step, frame, "input_error", message), frame}
    end
  end

  # The inputs the call passes (`Pipelines.CallInputs`), resolved in the
  # caller: a script's `pipeline.call` gives them as values
  # (`input_values`), a Call step as templates and locations.
  # A source trigger's run (`Triggers.MessageRun`): the trigger's
  # stored rows resolve as any Call step's, and the message, a value, goes
  # over them.
  defp callee_inputs(
         %{opts: %{inputs: [_ | _], input_values: %{} = values} = opts} = step,
         frame,
         context
       ) do
    with {:ok, resolved} <-
           callee_inputs(%{step | opts: Map.delete(opts, :input_values)}, frame, context),
         do: {:ok, Map.merge(resolved, values)}
  end

  defp callee_inputs(%{opts: %{input_values: %{} = values}}, _frame, _context),
    do: {:ok, values}

  defp callee_inputs(%{opts: %{inputs: [_ | _] = inputs}}, frame, context) do
    view =
      if head_phase?(frame),
        do: head_view(frame, frame.msg),
        else: body_view(frame, frame.body || {:inline, <<>>})

    CallInputs.resolve(inputs, put_view_vars(view, context))
  rescue
    error in UnresolvedVariableError -> {:error, Exception.message(error)}
  end

  defp callee_inputs(_step, _frame, _context), do: {:ok, %{}}

  # The callee's sections run as a sub-flow of the caller's side, in the
  # direction of that side (`prepare/2`'s `call`), with the inputs and a
  # scope of their own: its step outputs are not the caller's, and the
  # caller's inputs are there again after. Its result (`call_result/5`) is
  # the Return step's value, or else what its last producing step made.
  defp run_callee_flow(step, callee, frame, depth, inputs) do
    at = call_at(step, frame)
    side = phase_side(frame.phase)
    {entry?, frame} = call_entry(step, side, frame)
    # A callee was not matched: it reads no path values, its caller's
    # included (decision D2); the caller's come back after it.
    caller_params = frame_path_params(frame)

    sub =
      %{
        frame
        | pipeline: callee,
          section: :flow,
          outcomes: [],
          scope: "#{frame.scope}>#{Map.get(step, :path)}#{Map.get(step, :call_seq)}",
          handler?: false,
          last_value: nil,
          ex: frame.ex |> Map.put(:call_depth, depth + 1) |> Map.put(:input, inputs)
      }
      |> Map.put(:call_entry?, entry?)
      # The pipelines that called this one, which context it sees of
      # theirs (`visible_context/1`); its `position` is its caller's.
      |> Map.put(:callers, [pipeline_id(frame.pipeline) | Map.get(frame, :callers, [])])
      |> put_frame_path_params(%{})
      |> fresh_scope(entry?)

    # The callee's variables are its own (spec 063 S3, V4, V5): a call
    # starts with none, a later phase of the same call with what its
    # earlier one left (kept under the call's scope), and the caller gets
    # its own back after it.
    {caller_outer, caller_vars} = frame |> frame_vars() |> Map.pop(Location.outer_key())
    scopes = Map.get(sub.ex, :var_scopes) || %{}
    callee_vars = if entry?, do: %{}, else: Map.get(scopes, sub.scope, %{})
    sub = set_frame_vars(sub, with_outer(callee_vars, caller_outer))

    # A callee that returned in an earlier phase of this call has ended
    # (`call_returned/2`): it is not walked again, and answers as a phase
    # with no step to run does, with no result, so the caller keeps the
    # one it returned.
    {status, value, sub} =
      if call_returned?(sub, side),
        do: {:cont, nil, sub},
        else: walk_nodes(callee_nodes(callee, side), sub)

    sub = if status == :return, do: call_returned(sub, side), else: sub

    {callee_outer, callee_vars} = sub |> frame_vars() |> Map.pop(Location.outer_key())

    sub =
      sub
      |> Map.update!(:ex, fn ex ->
        scopes = Map.delete(Map.get(ex, :var_scopes) || %{}, sub.scope)
        Map.put(ex, :var_scopes, put_var_scope(scopes, sub.scope, callee_vars))
      end)
      |> set_frame_vars(with_outer(caller_vars, callee_outer))

    calls = Enum.reverse(sub.outcomes)

    frame =
      put_frame_path_params(
        %{
          frame
          | msg: sub.msg,
            body: sub.body,
            content_type: sub.content_type,
            directives: merge_directives([frame.directives, sub.directives]),
            ex:
              sub.ex |> Map.put(:call_depth, depth) |> Map.put(:input, Map.get(frame.ex, :input))
        },
        caller_params
      )

    # With the saved state it ran at (`Pipeline.revision`; nil for a draft
    # a preview ran), so the exchange records it with its own pipelines'.
    # An inline scope's steps are the holding pipeline's, no call of it:
    # `inline` says so (`CalledExecutions` gives them no row of their own).
    summary =
      inline_mark(
        %{
          pipeline_id: pipeline_id(callee),
          pipeline_name: Map.get(callee, :name),
          pipeline_revision: Map.get(callee, :revision)
        },
        callee
      )

    case status do
      :cont ->
        call_result(step, frame, sub.last_value, summary, {calls, inputs, at})

      :return ->
        call_result(step, frame, value, summary, {calls, inputs, at})

      :respond ->
        {:respond, value, frame,
         outcome(step, frame, :called, summary, nil) |> with_calls({calls, inputs, at})}

      :error ->
        # The callee's failure is the calling step's (FR-072); its outcomes
        # stay nested under the call.
        frame =
          record(
            frame,
            outcome(step, frame, :called, summary, value.message)
            |> with_calls({calls, inputs, at})
          )

        # Its type, message and status stay; it is the calling step's.
        error = %{value | step_id: Map.get(step, :id), pipeline_id: pipeline_id(frame.pipeline)}
        {:failed, error, frame}
    end
  end

  # An Async step (`Constructs.Async`): its inputs resolved here, as a For
  # each's are, the pipeline found (an inline scope's steps, prepared as
  # one, are on the step), a slot claimed and the run started in a
  # task of its own (`AsyncRuns`, `AsyncRun`); the exchange goes on at
  # once. Its outcome is `:started`, its output the run's exchange id. The
  # step's own time is charged as any step's; the run is charged nothing.
  # A dry run (a test run, the preview) runs the callee in place instead
  # (`async_in_place/3`).
  defp async_start(step, context, frame) do
    if Map.get(context, :dry_run?) == true do
      async_in_place(step, context, frame)
    else
      case async_spec(step, context, frame) do
        {:ok, spec} -> async_started(step, frame, spec)
        {:error, type, message} -> {:failed, step_error(step, frame, type, message), frame}
      end
    end
  end

  defp async_spec(step, context, frame) do
    with {:ok, user, own?} <- async_user(step, frame),
         {:callee, {:ok, callee}} <- {:callee, callee(step, frame, call_target(step))},
         {:ok, values} <- async_inputs(step, context, frame) do
      fields = OutboundCall.context_fields(Map.put(context, :tenant_id, tenant_of(frame)))
      callee = with_holding_revision(callee, frame)

      {:ok,
       %{
         callee: callee,
         values: values,
         fields: fields,
         as_client_id: user,
         own_user?: own?,
         timeout_ms: step.opts.run_timeout_ms,
         record?: step.opts.record_runs?,
         exchange_id: Uniq.UUID.uuid7(),
         started_by: %{
           pipeline: Map.get(frame.pipeline, :name) || pipeline_id(frame.pipeline),
           step: Map.get(step, :id)
         },
         async_by: async_by(callee, step, frame, fields)
       }}
    else
      {:callee, :error} ->
        {:error, "not_found", not_found_message(call_target(step))}

      {:error, type, message} ->
        {:error, type, message}
    end
  end

  # An inline scope's steps are the holding pipeline's, prepared without
  # its revision, so its run is recorded at the revision it is running.
  defp with_holding_revision(%{inline?: true} = callee, frame),
    do: Map.put(callee, :revision, Map.get(frame.pipeline, :revision))

  defp with_holding_revision(callee, _frame), do: callee

  # What an inline scope's run is marked with (`AsyncRun`): its execution
  # is the holding pipeline's, so the row says which step's run it is and
  # which exchange started it. A called pipeline's run is that pipeline's
  # own and carries none.
  defp async_by(%{inline?: true}, step, frame, fields) do
    %{
      pipeline_id: frame.pipeline |> pipeline_id() |> then(&(&1 && to_string(&1))),
      step_id: Map.get(step, :id),
      path: Map.get(step, :path),
      exchange_id: Map.get(fields, :parent_exchange_id)
    }
  end

  defp async_by(_callee, _step, _frame, _fields), do: nil

  # The client the step names (granted, checked on save and by the
  # forward side), else the one the exchange signed in as, read from the
  # request as the door gave it (`exchange/1`), which no step writes.
  defp async_user(%{opts: %{as_client_id: id}}, _frame) when is_binary(id), do: {:ok, id, false}

  defp async_user(_step, frame) do
    case get_in(frame.ex, [:request, :auth_info]) do
      %{client_id: id} when is_binary(id) and id != "" ->
        {:ok, id, true}

      _none ->
        {:error, "no_client",
         "the request signed in as no client: name the one the run is made as (as_client_id)"}
    end
  end

  # Values only: the run outlives this exchange, so a body an input read
  # from a spooled file is read into memory, within the variable cap.
  defp async_inputs(step, context, frame) do
    with {:ok, values} <- callee_inputs(step, frame, context),
         :ok <- CallInputs.check_size(values, var_bytes(tenant_of(frame))),
         {:ok, values} <- CallInputs.read_bodies(values) do
      {:ok, values}
    else
      {:error, message} -> {:error, "input_error", message}
    end
  end

  defp async_started(step, frame, spec) do
    key = {pipeline_id(frame.pipeline), Map.get(step, :id)}

    case AsyncRuns.start(tenant_of(frame), key, step.opts.max_parallel, fn ->
           AsyncRun.run(spec)
         end) do
      {:ok, _pid} ->
        async_counted(frame, :started)

        {:applied, frame, outcome(step, frame, :started, async_summary(spec), nil)}
        |> keep_values(step, %{values: %{"exchange_id" => spec.exchange_id}})

      {:full, which} ->
        async_full(step, frame, which)

      {:error, message} ->
        {:failed, step_error(step, frame, "unavailable", message), frame}
    end
  end

  # A dry run (a pipeline test, the preview) has no exchange to start a run
  # in, and a test that raced its own background work would test nothing:
  # the callee runs here, at the step, as a For each's iteration runs it
  # (`call_pipeline/3` under a `call_seq` of its own, `iteration?`), and the
  # exchange goes on after it. The callee sees what the live run sees: the
  # inputs as values, no variables, and a request of its own, a GET of
  # `AsyncRun.url/2` with no headers, in its head phase. Its steps of that
  # phase run, an inline scope's all of them; a called pipeline's After and
  # body steps do not. A choice or cache container that waits for the body
  # is decided in that head phase (`visit_choice/2`), where the live run, an
  # exchange walked phase by phase, decides it in the body phase: a body
  # step inside one runs live and not here, so a dry run shows a choice's
  # head and neutral steps only. What it does to the message is dropped, and its
  # failure is recorded under the step (`run_error` in the summary) without
  # failing it. Its outcomes are the step's `calls`. Neither a client
  # nor a slot is needed: no call is made as anyone.
  defp async_in_place(step, context, frame) do
    with {:callee, {:ok, callee}} <- {:callee, callee(step, frame, call_target(step))},
         {:ok, values} <- async_inputs(step, context, frame) do
      calling =
        step
        |> Map.put(:opts, %{
          pipeline_id: call_target(step),
          callee: callee,
          input_values: values,
          targets: []
        })
        |> Map.put(:call_seq, @async_seq)

      run_frame =
        %{frame | outcomes: [], phase: :request, msg: async_request(step, frame), body: nil}
        |> Map.put(:iteration?, true)

      calling
      |> call_pipeline(nil, run_frame)
      |> async_ran(step, callee, values, frame)
    else
      {:callee, :error} ->
        message = not_found_message(call_target(step))
        {:failed, step_error(step, frame, "not_found", message), frame}

      {:error, type, message} ->
        {:failed, step_error(step, frame, type, message), frame}
    end
  end

  # The request a live run is made with (`AsyncRun.run/1`), as its steps
  # would see it: a GET of the run's URL with no headers and no body, from
  # the forward side's loopback address, signed in as the run's client
  # by the pipeline method (`ForwardCall`'s `auth_info`). Nothing of the
  # starting request's client, sign-in or body comes along.
  defp async_request(step, frame) do
    url =
      AsyncRun.url(
        Map.get(frame.pipeline, :name) || pipeline_id(frame.pipeline),
        Map.get(step, :id)
      )

    uri = URI.parse(url)
    request = get_in(frame, [:ex, :request]) || frame.msg

    Map.merge(request, %{
      method: "GET",
      url: url,
      scheme: "http",
      host: uri.host,
      port: 80,
      path: uri.path,
      query: nil,
      headers: %{},
      has_body: false,
      client_ip: AsyncRun.client_ip(),
      auth_info: async_auth_info(step, frame)
    })
  end

  defp async_auth_info(step, frame) do
    signed_in = get_in(frame.ex, [:request, :auth_info]) || %{}

    {user_id, name} =
      case step.opts do
        %{as_client_id: id} when is_binary(id) -> {id, nil}
        _own -> {Map.get(signed_in, :client_id), Map.get(signed_in, :display_name)}
      end

    %{
      method: "pipeline",
      ip: AsyncRun.client_ip(),
      tenant_id: tenant_of(frame),
      client_id: user_id,
      display_name: name
    }
  end

  defp async_ran(result, step, callee, values, frame) do
    {run_error, calls, sub} =
      case result do
        {:applied, sub, out} -> {nil, Map.get(out, :calls, []), sub}
        {:respond, _answer, sub, out} -> {nil, Map.get(out, :calls, []), sub}
        {:failed, error, sub} -> {error, failed_calls(sub), sub}
      end

    frame = async_done(frame, sub, step)
    exchange_id = Uniq.UUID.uuid7()

    summary =
      %{callee: callee, exchange_id: exchange_id}
      |> async_summary()
      |> Map.put(:dry_run, true)
      |> with_run_error(run_error)

    out =
      step
      |> outcome(frame, :started, summary, nil)
      |> Map.put(:calls, calls)
      |> then(&if(values == %{}, do: &1, else: Map.put(&1, :inputs, values)))

    keep_values({:applied, frame, out}, step, %{values: %{"exchange_id" => exchange_id}})
  end

  defp with_run_error(summary, nil), do: summary

  defp with_run_error(summary, error),
    do: Map.put(summary, :run_error, %{type: error.type, message: error.message})

  # A failed call recorded its calling outcome, with what ran, in the frame.
  defp failed_calls(sub) do
    Enum.find_value(sub.outcomes, [], fn
      %{calls: calls} when is_list(calls) -> calls
      _other -> nil
    end)
  end

  # The exchange as the run left it, without what it kept under its scope,
  # and the step's own message, phase and last value back.
  defp async_done(frame, sub, step) do
    scope = "#{frame.scope}>#{Map.get(step, :path)}#{@async_seq}"
    ex = fresh_scope(%{frame | ex: sub.ex, scope: scope}, true).ex

    var_scopes =
      Map.reject(Map.get(ex, :var_scopes) || %{}, fn {key, _vars} ->
        key == scope or String.starts_with?(key, scope <> ">")
      end)

    %{frame | ex: Map.put(ex, :var_scopes, var_scopes)}
  end

  # An inline scope's callee carries the holding pipeline's id and name
  # (`Runner.Prepare`): the run is of its own steps, not of a pipeline.
  # A run not recorded (`record_runs: false`) says so: its exchange id
  # names no row to open.
  defp async_summary(%{callee: %{inline?: true}} = spec),
    do: unrecorded(%{inline: true, exchange_id: spec.exchange_id}, spec)

  defp async_summary(spec) do
    unrecorded(
      %{
        pipeline_id: pipeline_id(spec.callee),
        pipeline_name: Map.get(spec.callee, :name),
        exchange_id: spec.exchange_id
      },
      spec
    )
  end

  defp unrecorded(summary, %{record?: false}), do: Map.put(summary, :recorded, false)
  defp unrecorded(summary, _spec), do: summary

  # A cap of 0 starts nothing: nothing is in flight, so "full" would mislead.
  defp tenant_full_text(0), do: "the tenant's Async runs setting is 0, so no run starts"

  defp tenant_full_text(cap),
    do: "the tenant already has its #{runs_text(cap)} in flight on this node (Async runs)"

  defp runs_text(1), do: "1 run"
  defp runs_text(count), do: "#{count} runs"

  defp async_full(step, frame, which) do
    message =
      case which do
        :tenant ->
          tenant_full_text(AsyncRuns.tenant_cap(tenant_of(frame)))

        :step ->
          "the step already has its #{runs_text(step.opts.max_parallel)} in flight (max_parallel)"
      end

    case step.opts.when_full do
      :skip ->
        async_counted(frame, :skipped)

        {:skip, frame,
         outcome(step, frame, :skipped, %{reason: "async_full", detail: message}, nil)}

      :fail ->
        async_counted(frame, :refused)
        {:failed, step_error(step, frame, "async_full", message), frame}
    end
  end

  # The pipeline metrics' Async counts (`Telemetry.PerformanceMetrics`): a
  # run started, or a step that found no slot and failed or was skipped.
  defp async_counted(frame, outcome) do
    :telemetry.execute([:alternera, :pipelines, :async], %{count: 1}, %{
      tenant_id: tenant_of(frame),
      pipeline_id: pipeline_id(frame.pipeline),
      outcome: outcome
    })
  end

  # A For each step (`Constructs.ForEach`): the callee once per element, each
  # a call of its own (`call_seq`) as a script's `pipeline.call` is, under
  # a budget capped at the step's time. Only the exchange comes back from
  # an iteration: the frame's message, body and last value stay the
  # caller's, so no iteration sees what another did to them.
  defp for_each(step, context, frame) do
    case for_each_start(step, context, frame) do
      {:ok, callee, items, inputs} ->
        budget = budget_left(frame)
        cap = min(budget, context.time_left_ms * 1000)

        run = %{
          callee: callee,
          inputs: inputs,
          step_bound?: cap < budget,
          count: length(items),
          at: call_at(step, frame)
        }

        items
        |> Enum.with_index()
        |> Enum.reduce_while(
          {:ok, %{results: [], errors: [], outs: []}, put_budget(frame, cap)},
          fn {item, index}, {:ok, acc, frame} ->
            for_each_item(step, run, {item, index}, acc, frame)
          end
        )
        |> for_each_done(step, run)
        |> restore_budget(budget, cap)

      {:skip, reason} ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

      {:error, type, message} ->
        {:failed, step_error(step, frame, type, message), frame}
    end
  end

  defp for_each_start(step, context, frame) do
    each_input = CallInputs.each_input()
    each = %{step | opts: %{inputs: [step.opts.each | step.opts.inputs]}}

    with {:callee, {:ok, callee}} <- {:callee, callee(step, frame, call_target(step))},
         {:ok, resolved} <- callee_inputs(each, frame, context),
         :ok <- CallInputs.check_size(resolved, var_bytes(tenant_of(frame))),
         {:ok, resolved} <- CallInputs.read_bodies(resolved),
         {each_value, inputs} = Map.pop(resolved, each_input),
         {:ok, items} <- for_each_items(each_value),
         {:ok, items} <- for_each_empty(items, step.opts.on_empty, context),
         :ok <- for_each_count(items, step.opts.max_items) do
      {:ok, callee, items, inputs}
    else
      {:callee, :error} ->
        {:error, "not_found", not_found_message(call_target(step))}

      {:skip, reason} ->
        {:skip, reason}

      {:error, type, message} ->
        {:error, type, message}

      {:error, message} ->
        {:error, "input_error", message}
    end
  end

  # A list, or text holding a JSON array. Nothing read, blank text and a
  # JSON null are all nothing (`nil`), which `for_each_empty/3` decides.
  defp for_each_items(items) when is_list(items), do: {:ok, items}
  defp for_each_items(nil), do: {:ok, nil}

  defp for_each_items(text) when is_binary(text) do
    if String.trim(text) == "" do
      {:ok, nil}
    else
      case Jason.decode(text) do
        {:ok, items} when is_list(items) or is_nil(items) -> {:ok, items}
        {:ok, _other} -> {:error, "invalid_items", "each holds JSON that is not an array"}
        {:error, _reason} -> {:error, "invalid_items", "each holds text that is not JSON"}
      end
    end
  end

  defp for_each_items(_other), do: {:error, "invalid_items", "each did not read an array"}

  # No elements, an empty array or nothing, is `on_empty`'s. In a preview
  # nothing read skips rather than fails: a step before that reaches
  # outside only says what it would call there and gives no output.
  defp for_each_empty([_ | _] = items, _on_empty, _context), do: {:ok, items}
  defp for_each_empty(_none, :run, _context), do: {:ok, []}

  defp for_each_empty(none, on_empty, context) do
    reason = if none == nil, do: "each read nothing", else: "each holds no elements"

    cond do
      none == nil and Map.get(context, :dry_run?) == true ->
        {:skip,
         reason <>
           " in this preview: a step before it that reaches outside gives no output here, " <>
           "or nothing writes what each reads"}

      on_empty == :skip ->
        {:skip, reason}

      true ->
        {:error, "no_items", reason}
    end
  end

  defp for_each_count(items, max) do
    count = length(items)

    if count > max,
      do: {:error, "too_many_items", "each holds #{count} elements, over max_items (#{max})"},
      else: :ok
  end

  defp for_each_item(step, run, {_item, index} = element, acc, frame) do
    if budget_left(frame) <= 0 do
      type = call_failure_type("deadline", run.step_bound?)
      {:halt, {:out_of_time, type, "the time ran out before element #{index}", frame}}
    else
      calling =
        step
        |> Map.put(:opts, %{
          pipeline_id: call_target(step),
          callee: run.callee,
          input_values: item_inputs(run, element),
          targets: []
        })
        |> Map.put(:call_seq, "#item-#{index}")

      calling
      |> call_pipeline(nil, %{frame | outcomes: []} |> Map.put(:iteration?, true))
      |> for_each_iterated(step, run, index, acc, frame)
    end
  end

  # A callee that declares parameters takes only those.
  defp item_inputs(run, {item, index}) do
    element = %{"item" => item, "index" => index}

    case Declarations.input_parameters(Map.get(run.callee, :parameters)) do
      [] -> Map.merge(run.inputs, element)
      declared -> Map.merge(run.inputs, Map.take(element, Declarations.names(declared)))
    end
  end

  defp for_each_iterated({:applied, sub, out}, step, run, index, acc, frame) do
    case read_result(sub.last_value, step, sub) do
      {:ok, value} ->
        outs = keep_item(acc.outs, index, [item_out(out, index)])
        acc = %{acc | results: [value | acc.results], outs: outs}
        {:cont, {:ok, acc, item_done(frame, sub, step, index)}}

      {:error, error} ->
        frame = item_done(frame, sub, step, index)
        for_each_failed(step, run, {index, [item_out(out, index)]}, error, acc, frame)
    end
  end

  defp for_each_iterated({:respond, _answer, sub, out}, step, run, index, acc, frame) do
    error =
      step_error(
        step,
        frame,
        "invalid_result",
        "the called pipeline answered the request; an iteration cannot answer (use Return)"
      )

    frame = item_done(frame, sub, step, index)
    for_each_failed(step, run, {index, [item_out(out, index)]}, error, acc, frame)
  end

  defp for_each_iterated({:failed, error, sub}, step, run, index, acc, frame) do
    outs = sub.outcomes |> Enum.reverse() |> Enum.map(&item_out(&1, index))
    for_each_failed(step, run, {index, outs}, error, acc, item_done(frame, sub, step, index))
  end

  # The exchange as the iteration left it, without what it kept under its
  # scope (`fresh_scope/2`): a loop never comes back to an iteration, and up
  # to `ForEach.max_items/0` of them would stay until the exchange ends.
  defp item_done(frame, sub, step, index) do
    scope = "#{frame.scope}>#{Map.get(step, :path)}#item-#{index}"
    release_scope(scope, frame.body)
    ex = fresh_scope(%{frame | ex: sub.ex, scope: scope}, true).ex

    var_scopes =
      Map.reject(Map.get(ex, :var_scopes) || %{}, fn {key, _vars} ->
        key == scope or String.starts_with?(key, scope <> ">")
      end)

    %{frame | ex: Map.put(ex, :var_scopes, var_scopes)}
  end

  # A spent time limit ends the loop whatever `on_item_error` says.
  defp for_each_failed(step, _run, {index, _outs}, error, _acc, frame)
       when step.opts.on_item_error == :stop or error.type in ["deadline", "timeout"],
       do: {:halt, {:stopped, index, error, frame}}

  defp for_each_failed(_step, _run, {index, outs}, error, acc, frame) do
    entry = %{"index" => index, "type" => error.type, "message" => error.message}

    acc = %{
      acc
      | results: [nil | acc.results],
        errors: [entry | acc.errors],
        outs: Enum.reverse(outs) ++ acc.outs
    }

    {:cont, {:ok, acc, frame}}
  end

  defp keep_item(outs, index, new) when index < @for_each_recorded_items,
    do: Enum.reverse(new) ++ outs

  defp keep_item(outs, _index, _new), do: outs

  defp item_out(out, index), do: Map.put(out, :summary, Map.put(out.summary || %{}, :item, index))

  defp for_each_done({:ok, acc, frame}, step, run) do
    errors = Enum.reverse(acc.errors)

    call_result(
      step,
      frame,
      Enum.reverse(acc.results),
      for_each_summary(run, length(errors)),
      {Enum.reverse(acc.outs), run.inputs, run.at},
      %{"errors" => errors}
    )
  end

  defp for_each_done({:out_of_time, type, message, frame}, step, _run),
    do: {:failed, step_error(step, frame, type, message), frame}

  # Its type and status stay; it is this step's, and says which element.
  defp for_each_done({:stopped, index, error, frame}, step, _run) do
    {:failed,
     %{
       error
       | message: "element #{index}: #{error.message}",
         step_id: Map.get(step, :id),
         pipeline_id: pipeline_id(frame.pipeline)
     }, frame}
  end

  defp for_each_summary(run, failed) do
    inline_mark(
      %{
        pipeline_id: pipeline_id(run.callee),
        pipeline_name: Map.get(run.callee, :name),
        pipeline_revision: Map.get(run.callee, :revision),
        items: run.count,
        failed: failed
      },
      run.callee
    )
  end

  defp inline_mark(summary, %{inline?: true}), do: Map.put(summary, :inline, true)

  # A draft a send ran (`Pipelines.Engine`): it has no revision to name.
  defp inline_mark(summary, %{draft_run?: true} = callee),
    do: Map.merge(summary, %{draft_run: true, draft_save: Map.get(callee, :draft_save)})

  defp inline_mark(summary, _callee), do: summary

  # A Call step's outcome holds the called pipeline's outcomes (`calls`)
  # and the inputs it gave it after binding (`inputs`, none when it gave
  # none): the preview of the called pipeline starts its fields from them
  # (`PreviewInputs.parameters/2`); the record cuts and redacts them as a
  # step's variables (`StepOutcomes`, `StepVars`). A For each's `inputs` are
  # the ones its iterations share, without the element, which that preview
  # leaves out (`PreviewInputs`): an iteration's own outcome has them all.
  #
  # A Call step's and a For each's own outcome also hold the request and
  # the context as the call found them (`call_request`, `call_context`,
  # `call_at/2`), which a test made from the call starts from
  # (`CalledExecutions`, `PipelineTestFromExchange`).
  defp with_calls(outcome, {calls, inputs, at}) do
    outcome = Map.put(outcome, :calls, calls)
    outcome = if inputs == %{}, do: outcome, else: Map.put(outcome, :inputs, inputs)

    case at do
      %{request: request, context: context} ->
        outcome
        |> Map.put(:call_request, request)
        |> then(&if(context == %{}, do: &1, else: Map.put(&1, :call_context, context)))

      nil ->
        outcome
    end
  end

  # The request (method, URL, headers; not the body) and the context values
  # a call starts from. Only a step's own call: a For each's iterations and
  # a script's calls (`call_seq`) leave it to their step, which would
  # otherwise record one copy per call.
  defp call_at(%{call_seq: _seq}, _frame), do: nil

  defp call_at(_step, frame) do
    request = if frame.phase == :request, do: frame.msg, else: Map.get(frame.ex, :request) || %{}

    %{
      request: %{
        method: Map.get(request, :method),
        url: Map.get(request, :url),
        headers: Map.get(request, :headers) || %{}
      },
      context: visible_context(frame)
    }
  end

  # A call starts afresh: in the first phase its Call step runs in on its
  # side (`call_entry/3`), what an earlier run of the same step left under
  # the callee's scope, and the scopes of the calls it makes, goes: step
  # outputs, choice decisions and call entries. In a later phase of the
  # same call they are kept: the callee's body steps read what its head
  # steps made, and its choices stay decided.
  defp fresh_scope(sub, true = _entry?) do
    scope = sub.scope
    within? = &(&1 == scope or String.starts_with?(&1, scope <> ">"))

    steps =
      (Map.get(sub.ex, :steps) || %{})
      |> Map.reject(fn {{_pipeline_id, call_scope}, _outputs} -> within?.(call_scope) end)

    decisions =
      Map.reject(sub.ex.decisions, fn
        {{decision_scope, _node}, _branch} when is_binary(decision_scope) ->
          within?.(decision_scope)

        {"call-entry:" <> rest, _phase} ->
          rest |> String.split(":", parts: 2) |> List.last() |> String.starts_with?(scope <> ">")

        # The call's own return too: it starts afresh.
        {"call-return:" <> rest, _returned} ->
          rest |> String.split(":", parts: 2) |> List.last() |> within?.()

        # The only scoped keys are a choice's (`visit_choice/2`), a cache
        # container's (`visit_cache/2`, `{scope, {:cache, id}}`, matched
        # above), a call's entry (`call_entry/3`) and its return
        # (`call_returned/2`); a new kind of
        # decision keyed by scope must be added above, or a call keeps it
        # from an earlier run.
        _other ->
          false
      end)

    # What the call's head runs carried (`put_carry/3`) starts afresh too.
    carried =
      (Map.get(sub.ex, :carried) || %{})
      |> Map.reject(fn {{carried_scope, _step}, _carry} -> within?.(carried_scope) end)

    %{
      sub
      | ex:
          sub.ex
          |> Map.put(:steps, steps)
          |> Map.put(:carried, carried)
          |> Map.put(:decisions, decisions)
    }
  end

  defp fresh_scope(sub, false = _entry?), do: sub

  # The call's result is the Call step's `body` output (kept for the steps
  # that read it, `keep_values/3`), written where its To rows say; among an
  # Implementation's own steps, without rows, as the response body
  # (`Constructs.Call`). No result writes nothing.
  defp call_result(step, frame, result, summary, nested, more_values \\ %{}) do
    # The result is the frame's last value too: a script's `pipeline.call`
    # reads it there (`lua_call/4`).
    frame = %{frame | last_value: result}

    called = fn {:applied, frame, out} ->
      {:applied, frame, %{out | outcome: :called} |> with_calls(nested)}
    end

    if is_nil(result) do
      {:applied, frame, outcome(step, frame, :called, summary, nil) |> with_calls(nested)}
    else
      case result_for_rows(result, call_rows(step), step, frame) do
        {:ok, result} -> write_call_result(step, frame, result, summary, called, more_values)
        {:error, error} -> {:failed, error, frame}
      end
    end
  end

  defp write_call_result(step, frame, result, summary, called, more_values) do
    values = Map.put(more_values, "body", result)
    writes = Targets.writes(call_rows(step), values)
    json_type = json_type(writes, result, frame)

    written =
      if head_phase?(frame),
        do:
          applied_head_writes(step, frame, frame.msg, %{
            writes: writes ++ json_type_write(json_type),
            summary: summary
          }),
        else:
          applied_body_writes(
            step,
            frame,
            frame.body || {:inline, <<>>},
            summary,
            body_result_writes(frame, writes, json_type)
          )

    case keep_values(written, step, %{values: values}) do
      {:applied, _frame, _out} = applied -> called.(applied)
      {:failed, error, frame} -> {:failed, error, frame}
    end
  end

  # The request body's own Content-Type is not the response's: a result
  # that makes the response in the request's body phase writes the header.
  defp body_result_writes(%{phase: :request_body}, writes, json_type),
    do: %{writes: writes ++ json_type_write(json_type)}

  defp body_result_writes(_frame, writes, nil), do: %{writes: writes}

  defp body_result_writes(_frame, writes, json_type),
    do: %{writes: writes, content_type: json_type}

  # A result the callee left as a spooled body (`Plugin.Body`): a
  # whole-body row takes the handle as it is; a row that needs the value
  # (a variable, a header, a JSON path) reads it, within the variable cap.
  defp result_for_rows({:file, _path, _size} = body, rows, step, frame) do
    if Enum.all?(
         rows,
         &match?(%{to: %{in: kind, path: nil}} when kind in [:request_body, :response_body], &1)
       ),
       do: {:ok, body},
       else: read_result(body, step, frame)
  end

  defp result_for_rows(result, _rows, _step, _frame), do: {:ok, result}

  # A spooled result read into memory: at most the variable cap
  # (`var_bytes/1`), as a step output is (`StepOutputs.check_size/3`).
  defp read_result({:file, path, size} = body, step, frame) do
    cap = var_bytes(tenant_of(frame))

    if size > cap do
      {:error,
       step_error(
         step,
         frame,
         "step_output_too_large",
         "the called pipeline's result would hold #{size} bytes, over #{cap}"
       )}
    else
      case File.read(path) do
        {:ok, text} ->
          {:ok, text}

        {:error, reason} ->
          Logger.error(
            "Reading the spooled call result #{inspect(body)} failed: #{inspect(reason)}"
          )

          {:error,
           step_error(
             step,
             frame,
             "unavailable",
             "the called pipeline's result could not be read"
           )}
      end
    end
  end

  defp read_result(value, _step, _frame), do: {:ok, value}

  defp call_rows(%{opts: %{targets: rows}}) when is_list(rows), do: rows
  defp call_rows(_step), do: []

  # The response's Content-Type header as a location.
  defp content_type_header,
    do: elem(Location.parse(%{"in" => "response_headers", "name" => "Content-Type"}), 1)

  # A JSON result (a map or a list) written as the whole response body
  # makes it `application/json`, unless the response already says it is
  # JSON of some kind (`application/problem+json`, a charset).
  defp json_type(writes, result, frame) when is_map(result) or is_list(result) do
    whole_body? = Enum.any?(writes, &match?({%{in: :response_body, path: nil}, _value}, &1))

    if whole_body? and not json_content_type?(current_content_type(frame)),
      do: "application/json"
  end

  defp json_type(_writes, _result, _frame), do: nil

  defp json_type_write(nil), do: []
  defp json_type_write(type), do: [{content_type_header(), type}]

  defp json_content_type?(type) when is_binary(type),
    do: String.contains?(HeaderUtils.lower_value(type), "json")

  defp json_content_type?(_none), do: false

  # The response's Content-Type as the walk stands: the response being made
  # in a request phase, the response's own after it.
  defp current_content_type(frame) do
    view =
      if head_phase?(frame),
        do: head_view(frame, frame.msg),
        else: body_view(frame, frame.body || {:inline, <<>>})

    case view.response && Location.read(content_type_header(), view) do
      {:ok, type} -> type
      _none -> if head_phase?(frame), do: nil, else: frame.content_type
    end
  end

  # ── pipeline.call from a script ────────────────────────────────────────

  # What a step's context offers for `pipeline.call` (`Plugins.Script`):
  # `run.({target, inputs}, state, time_left_ms)` runs pipeline `target`
  # (an id or a name of the tenant) with `inputs` (a map) as a call step
  # would, on the frame the step started
  # with plus what earlier calls wrote (`state`), within the step's time
  # left (the callee's steps see no more budget than that), and returns
  # `{reply, state}`; the
  # reply is `{:ok, %{view: view, current: current, result: result}}` (the
  # exchange view after the call, the phase's message or body, the callee's
  # result or nil, plus, in a body phase, `content_type`, the body's as the
  # callee left it) or `{:error, type,
  # message}`. The plugin hands the final state back as `:calls_state` in
  # its result's extras, and the step goes on from that frame.
  defp call_handler(step, frame) when not is_map_key(step, :construct),
    do: call_handler(with_construct(step), frame)

  defp call_handler(%{construct: construct}, _frame)
       when construct in [:call, :for_each, :async],
       do: nil

  #
  # The handle holds the whole frame, so a step that runs in a task of its
  # own gets a small one instead (`relayed_calls/3`): its calls come back
  # to this process, which keeps the frame, and the task copies only the
  # reply.
  defp call_handler(step, frame) do
    %{
      state: %{frame: frame, outs: [], called_us: 0, called_reductions: 0},
      run: fn target, state, time_left_ms ->
        {reply, state} = lua_call(step, target, state, time_left_ms)
        {read_call_reply(reply), state}
      end
    }
  end

  # A step running in a task (`invoke_in_task/5`) with a `pipeline.call`
  # handle: the handle it gets names this process instead of holding the
  # frame, which the task would otherwise copy whole (every earlier step's
  # outcome and value, the prepared pipelines it may call) for a call most
  # steps never make. `{args, relay}`: `relay` is what `serve_call/4` runs
  # a relayed call on, nil when the step has no handle.
  #
  # A step under a heap limit keeps its whole handle: the pipelines it
  # calls then run in its task, inside the limit. Its body is over the
  # inline threshold, so the frame it copies is the smaller cost.
  defp relayed_calls(args, _step, heap) when heap != nil, do: {args, nil}

  defp relayed_calls(
         [message, opts, %{call_pipeline: %{state: %{frame: _}} = handle} = context],
         step,
         nil
       ) do
    ref = make_ref()
    owner = self()

    relayed = %{
      state: %{relay: ref, owner: owner},
      run: fn target, state, time_left_ms -> relay_call(target, state, time_left_ms) end
    }

    {[message, opts, %{context | call_pipeline: relayed}], {ref, step, handle.state}}
  end

  defp relayed_calls(args, _step, nil), do: {args, nil}

  # In the step's task: the call runs in the process that started the task,
  # and the reply's body is read here, where the step runs, so that process
  # never loads a spooled body (`read_call_reply/1`).
  defp relay_call(target, %{relay: ref, owner: owner} = state, time_left_ms) do
    monitor = Process.monitor(owner)
    send(owner, {ref, :pipeline_call, self(), target, time_left_ms})

    receive do
      {^ref, :pipeline_called, reply} ->
        Process.demonitor(monitor, [:flush])
        {read_call_reply(reply), state}

      {:DOWN, ^monitor, :process, _pid, reason} ->
        Logger.error(
          "A pipeline.call's runner exited before the call answered: " <>
            inspect(reason, limit: 5)
        )

        {{:error, "crashed", "the step's runner exited during pipeline.call"}, state}
    end
  end

  # In the runner, while the task waits on it: the call runs on the frame
  # this process kept, and only the reply goes back.
  defp serve_call({ref, step, state}, from, target, time_left_ms) do
    {reply, state} = lua_call(step, target, state, time_left_ms)
    send(from, {ref, :pipeline_called, reply})
    {ref, step, state}
  end

  # The state the step's calls left, in place of the relayed handle's state
  # the plugin handed back in its extras (`adopt_calls/2`).
  defp adopt_relayed(result, nil), do: result

  defp adopt_relayed(result, {ref, _step, state}) when is_tuple(result) do
    result
    |> Tuple.to_list()
    |> Enum.map(fn
      %{calls_state: %{relay: ^ref}} = extras -> %{extras | calls_state: state}
      other -> other
    end)
    |> List.to_tuple()
  end

  defp adopt_relayed(result, _relay), do: result

  defp lua_call(step, {target, inputs}, %{frame: frame} = state, time_left_ms) do
    reductions = Reductions.now()
    started = System.monotonic_time(:microsecond)

    # Each call of the script's is a call of its own: fresh step outputs
    # (`call_seq` in the callee's scope), the script's inputs as values.
    # `outs` gains at least one entry per call, the call's own outcome (a
    # failed one its nested outcomes too), so the number never repeats
    # within the step.
    calling =
      step
      |> Map.put(:opts, %{pipeline_id: target, input_values: inputs, targets: []})
      |> Map.put(:call_seq, "#call-#{length(state.outs) + 1}")

    budget = budget_left(frame)
    cap = min(budget, time_left_ms * 1000)

    result =
      calling
      |> call_pipeline(nil, put_budget(%{frame | outcomes: []}, cap))
      |> restore_budget(budget, cap)

    us = System.monotonic_time(:microsecond) - started
    reductions = Reductions.now() - reductions

    state = %{
      state
      | called_us: state.called_us + us,
        called_reductions: state.called_reductions + reductions
    }

    case result do
      {:applied, sub, out} ->
        case read_result(sub.last_value, step, sub) do
          {:ok, value} ->
            reply = sub |> call_view() |> Map.put(:result, value)
            sub = %{sub | outcomes: frame.outcomes, last_value: frame.last_value}
            {{:ok, reply}, %{state | frame: sub, outs: [out | state.outs]}}

          {:error, error} ->
            sub = %{sub | outcomes: frame.outcomes, last_value: frame.last_value}
            {{:error, error.type, error.message}, %{state | frame: sub, outs: [out | state.outs]}}
        end

      {:respond, _answer, sub, out} ->
        sub = %{sub | outcomes: frame.outcomes, last_value: frame.last_value}

        {{:error, "invalid_result",
          "pipeline #{inspect(target)} answered the request; a script's pipeline.call " <>
            "cannot answer (use a Call step)"}, %{state | frame: sub, outs: [out | state.outs]}}

      {:failed, error, sub} ->
        outs = Enum.reverse(sub.outcomes) ++ state.outs
        sub = %{sub | outcomes: frame.outcomes, last_value: frame.last_value}
        type = call_failure_type(error.type, cap < budget)
        {{:error, type, error.message}, %{state | frame: sub, outs: outs}}
    end
  end

  # The callee runs on a budget capped at the step's time left: spending
  # it is the step's `timeout`, not the pipeline's `deadline`, unless the
  # pipeline's budget was the smaller. Without this the type depended on
  # which clock fired first, the step's or the callee's.
  defp call_failure_type("deadline", true = _step_bound?), do: "timeout"
  defp call_failure_type(type, _step_bound?), do: type

  defp put_budget(frame, us),
    do: %{frame | ex: %{frame.ex | budgets: Map.put(frame.ex.budgets, frame.budget_key, us)}}

  # The budget after a call made under a cap: what the callee used comes
  # off the budget the step had.
  defp restore_budget(result, budget, cap) do
    restore = fn frame -> put_budget(frame, budget - (cap - budget_left(frame))) end

    case result do
      {:applied, frame, out} -> {:applied, restore.(frame), out}
      {:respond, answer, frame, out} -> {:respond, answer, restore.(frame), out}
      {:failed, error, frame} -> {:failed, error, restore.(frame)}
    end
  end

  defp call_view(%{phase: phase} = frame) when phase in [:request, :response],
    do: %{view: head_view(frame, frame.msg), current: frame.msg}

  # A body phase's reply holds the body unread: `read_call_reply/1` reads
  # it in the process the step runs in, the step's task when the call was
  # relayed (`relay_call/3`).
  defp call_view(frame) do
    body = frame.body || {:inline, <<>>}
    %{unread: {body_view(frame, body), body}, content_type: frame.content_type}
  end

  defp read_call_reply({:ok, %{unread: {view, body}} = reply}) do
    {:ok,
     reply
     |> Map.delete(:unread)
     |> Map.merge(%{view: materialize_view(view, %{}, nil, nil), current: Body.read(body)})}
  end

  defp read_call_reply(reply), do: reply

  # The frame after the pipelines a script called, the step's own result
  # applied on it; their outcomes nest under the step.
  defp adopt_calls(
         _frame,
         %{
           calls_state: %{frame: called, outs: outs, called_us: us, called_reductions: reductions}
         }
       ),
       do: {called, {Enum.reverse(outs), us, reductions}}

  # A relayed handle the runner did not swap for the state it kept
  # (`adopt_relayed/2`): the calls happened, but their frame is not here.
  defp adopt_calls(frame, %{calls_state: %{relay: _ref}}) do
    Logger.error(
      "A pipeline step handed back a relayed calls state the runner did not swap; " <>
        "it goes on from the exchange before its pipeline.calls"
    )

    {frame, nil}
  end

  defp adopt_calls(frame, _extras), do: {frame, nil}

  # A `call/3` step hands back the message or body it was given: after
  # calls, the one the calls left is the step's, its writes on top
  # (`Plugin.CallAdapter`).
  defp called(%{adapter: %{}}, _given, {_outs, _us, _reductions}, left), do: left
  defp called(_step, given, _calls, _left), do: given

  defp put_calls(result, nil), do: result

  defp put_calls({:applied, frame, out}, {outs, us, reductions}),
    do:
      {:applied, frame,
       out
       |> Map.put(:calls, outs)
       |> Map.put(:called_us, us)
       |> Map.put(:called_reductions, reductions)}

  defp put_calls(result, _calls), do: result

  # ── writes ─────────────────────────────────────────────────────────────

  # Writes `writes` in order onto `view`, each checked against what the
  # phase's direction may write (an Implementation of own steps
  # writes as `:answer`: the response it makes too); the first refusal or
  # failure is the step's. Answers `{:ok, view, changes}`: the step's
  # Changes record (`change/4`), one entry per write that changed what its
  # location holds. A step that wrote the URL's host or port has the `Host`
  # header follow, unless it wrote `Host` itself, and on a reverse site the
  # upstream URL with it (`url_followed/2`).
  defp write_all(view, writes, %{phase: phase} = frame, step) when is_list(writes) do
    direction = write_direction(frame)
    writes_url? = writes_url?(step)
    # A value is searched for a stamped secret only where the exchange may
    # hold one (`note_secret_parts/3` ran before the step), so an exchange
    # no step wrote a secret into is never searched.
    stamped? = Map.get(frame.ex, :secrets, []) != []

    writes
    |> Enum.reduce_while({:ok, view, []}, fn
      {location, value}, {:ok, view, changes} ->
        with :ok <- url_allowed(location, writes_url?),
             {:ok, written} <- write_one(location, value, view, direction, phase) do
          {:cont, {:ok, written, change(location, value, {view, written}, stamped?, changes)}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end

      other, _acc ->
        {:halt, {:error, "invalid write #{inspect(other, limit: 3)}"}}
    end)
    |> case do
      {:ok, written, changes} ->
        with {:ok, followed} <- url_followed(written, writes),
             do: {:ok, followed, Enum.reverse(changes)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp write_all(_view, other, _frame, _step),
    do: {:error, "invalid writes #{inspect(other, limit: 3)}"}

  defp write_direction(%{phase: phase} = frame) do
    cond do
      building_frame?(frame) -> :answer
      phase in [:request, :request_body] -> :request
      true -> :response
    end
  end

  # A step that handed back its scratch (`{:ok, inputs}`) has it adopted
  # (`adopt_all/4`); one that returned writes, or whose scratch is not the
  # exchange as the runner now holds it, has its writes written onto the
  # view `view_fun` makes.
  defp write_or_adopt(%{scratch: {view, log}}, _writes, frame, step, _view_fun),
    do: adopt_all(view, log, frame, step)

  # The view carries the exchange's documents (`with_json_docs/2`), so a
  # path write edits through the one kept for the body, a file's over the
  # file (`Plugin.Location.write/3`), and notes the edit's.
  defp write_or_adopt(_extras, writes, frame, step, view_fun),
    do:
      view_fun.()
      |> with_limits(frame)
      |> with_json_docs(frame)
      |> write_all(writes, frame, step)

  # The scratch is the exchange only when no pipeline call moved it on
  # under the step (`adopt_calls/2`): the step's writes then go on top of
  # what the calls left.
  defp adoptable(extras, nil), do: extras
  defp adoptable(extras, _calls), do: Map.delete(extras, :scratch)

  # Takes a step's scratch view (`Plugin.Inputs`) as the exchange after it,
  # in place of writing its writes a second time. The view is the one
  # the runner gave the step (`with_view/4`), written by
  # `Location.write/3` under the tenant's variable cap, so what is left to
  # check is what `write_all/4` checks beside the write: each logged write's
  # URL flag, phase and direction. The Changes record comes from the
  # views before and after each write, as `write_all/4` makes it, and the
  # `Host` header follows a moved authority (`url_followed/2`).
  defp adopt_all(final, log, %{phase: phase} = frame, step) do
    direction = write_direction(frame)
    writes_url? = writes_url?(step)
    stamped? = Map.get(frame.ex, :secrets, []) != []
    afters = Enum.map(tl(log), &elem(&1, 2)) ++ [final]

    log
    |> Enum.zip(afters)
    |> Enum.reduce_while({:ok, []}, fn {{location, value, before}, after_view}, {:ok, changes} ->
      with :ok <- url_allowed(location, writes_url?),
           :ok <- phase_allowed(location, phase),
           :ok <- Location.allowed(location, direction, :write) do
        {:cont, {:ok, change(location, value, {before, after_view}, stamped?, changes)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, changes} ->
        writes = Enum.map(log, fn {location, value, _before} -> {location, value} end)

        with {:ok, followed} <- url_followed(Map.delete(final, :tenant_vars), writes),
             do: {:ok, followed, Enum.reverse(changes)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp writes_url?(%{module: module} = step),
    do: StepKinds.flag(module, :writes_url?, Map.get(step, :opts), Map.get(step, :adapter))

  defp writes_url?(_step), do: false

  defp url_allowed(%{in: :url} = location, false),
    do:
      {:error,
       "the plugin does not write the #{Location.describe(location)} (it declares no writes_url: true)"}

  defp url_allowed(_location, _writes_url?), do: :ok

  # The `Host` header names where the request goes: a step that moved the
  # host or the port sends it with the new authority, in the client's
  # spelling, unless the step wrote `Host` itself. On a reverse site
  # `upstream.url` follows after the step (`refresh_upstream_url/1`).
  defp url_followed(view, writes) do
    moved? =
      Enum.any?(writes, fn
        {%{in: :url, name: part}, value} -> value != nil and part in [nil, "host", "port"]
        _other -> false
      end)

    follow_host(view, writes, moved?)
  end

  # Both doors key a head's headers in lower case; a head from elsewhere (a
  # test's request, a replay) has the names it spells otherwise indexed once
  # here, so every plugin finds a header by its lowered name
  # (`Location.with_header_names/1`).
  defp index_header_names(message), do: Location.with_header_names(message)

  # A message a plugin handed back whole: indexed again when its headers are
  # not the ones the runner indexed, so a plugin never keeps the index.
  defp reindexed(new, old) when is_map(new) and is_map(old) do
    if Map.get(new, :headers) == Map.get(old, :headers) and
         Map.get(new, :header_names) == Map.get(old, :header_names),
       do: new,
       else: Location.with_header_names(new)
  end

  defp reindexed(new, _old), do: new

  # The message's index of spelled header names, for the doors
  # (`Result.header_names`).
  defp header_names_of(message), do: Location.header_names(message) || %{}

  # The index stays inside the runner: what goes back to the door is the
  # message as the steps left it.
  defp unindexed(%{__struct__: _, private: %{header_names: _} = private} = message),
    do: %{message | private: Map.delete(private, :header_names)}

  defp unindexed(%{__struct__: _} = message), do: message
  defp unindexed(%{header_names: _} = message), do: Map.delete(message, :header_names)
  defp unindexed(message), do: message

  defp follow_host(view, _writes, false), do: {:ok, view}

  defp follow_host(%{request: request} = view, writes, true) do
    wrote_host? =
      Enum.any?(writes, fn
        {%{in: :request_headers, lower: "host"}, value} ->
          value != nil

        {%{in: :request_headers, name: name}, value}
        when is_binary(name) and byte_size(name) == 4 and value != nil ->
          HeaderUtils.lower?(name, "host")

        _other ->
          false
      end)

    if wrote_host? do
      {:ok, view}
    else
      # In the spelling the request has it. A Host the header cannot carry
      # fails the step as any refused write does.
      name = Location.header_key(request, "host")
      location = %{in: :request_headers, name: name, lower: "host"}
      Location.write(location, authority(request), view)
    end
  end

  # `host` or `host:port`, the port only when it is not the scheme's default.
  defp authority(request) do
    port = request.port || URI.default_port(request.scheme)

    if port != URI.default_port(request.scheme),
      do: "#{request.host}:#{port}",
      else: request.host
  end

  # One entry of the step's Changes record: where it wrote, how, and what
  # the location held before and after, nil for nothing there. A write that
  # left the location as it was (a removal of what is not there, a set to
  # the value it held) records nothing. Values are cut at
  # @change_value_bytes and carry secret references as written
  # (`WireSecrets.unstamp_term/1`); a body records its size, never its
  # content, which the exchange records once.
  @change_value_bytes 1_024

  defp change(location, value, {before, after_view}, stamped?, changes) do
    old = change_value(location, before, stamped?)

    new =
      case written_value(location, value, old) do
        {:ok, new} -> new |> unstamp(stamped?) |> cut_change_value()
        :read -> change_value(location, after_view, stamped?)
      end

    case {old, new} do
      {same, same} ->
        changes

      {old, new} ->
        [
          %{at: Location.to_settings(location), op: change_op(value), old: old, new: new}
          | changes
        ]
    end
  end

  # The value after a write to a header, a query parameter or a whole
  # variable is the one written, so it is not read back; a URL part, a
  # body, a path inside a value and an appended value are read, as the
  # write may have normalised them.
  @written_as_given [:request_headers, :response_headers, :query, :vars]

  defp written_value(%{in: kind} = location, value, old) when kind in @written_as_given do
    cond do
      Map.get(location, :path) not in [nil, []] -> :read
      value == :remove -> {:ok, nil}
      match?({:put_if_present, _}, value) and old == nil -> {:ok, nil}
      match?({:put_if_present, _}, value) -> {:ok, elem(value, 1)}
      match?({:append, _}, value) -> :read
      kind != :vars and not is_binary(value) -> :read
      true -> {:ok, value}
    end
  end

  defp written_value(_location, _value, _old), do: :read

  defp unstamp(value, true), do: WireSecrets.unstamp_term(value)
  defp unstamp(value, false), do: value

  defp change_op(:remove), do: "remove"
  defp change_op({:put_if_present, _value}), do: "set_if_present"
  defp change_op({:append, _value}), do: "append"
  defp change_op(_value), do: "set"

  defp change_value(%{in: kind}, view, _stamped?) when kind in [:request_body, :response_body] do
    case Map.get(view, kind) do
      nil -> nil
      body when is_binary(body) -> %{"bytes" => byte_size(body)}
      %JsonDoc{} = doc -> %{"bytes" => JsonDoc.size(doc)}
      body -> %{"bytes" => Body.size(Body.wrap(body))}
    end
  end

  defp change_value(location, view, stamped?) do
    case Location.read(location, view) do
      {:ok, value} when stamped? -> value |> WireSecrets.unstamp_term() |> cut_change_value()
      {:ok, value} -> cut_change_value(value)
      _missing_or_unreadable -> nil
    end
  end

  defp cut_change_value(value) when is_binary(value) and byte_size(value) > @change_value_bytes,
    do: cut_text(value)

  defp cut_change_value(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: value

  defp cut_change_value(value) do
    case Jason.encode(value) do
      {:ok, json} when byte_size(json) > @change_value_bytes -> cut_text(json)
      {:ok, _json} -> value
      {:error, _reason} -> inspect(value, limit: 20, printable_limit: @change_value_bytes)
    end
  end

  # At most @change_value_bytes, cut on a character boundary, the cut marked.
  defp cut_text(text) do
    prefix =
      Enum.find_value(@change_value_bytes..1//-1, "", fn bytes ->
        head = binary_part(text, 0, bytes)
        if String.valid?(head), do: head
      end)

    prefix <> "…"
  end

  defp with_changes(outcome, []), do: outcome
  defp with_changes(outcome, changes), do: Map.put(outcome, :written, changes)

  defp write_one(_location, nil, view, _direction, _phase), do: {:ok, view}

  defp write_one(location, value, view, direction, phase) do
    with :ok <- phase_allowed(location, phase),
         :ok <- Location.allowed(location, direction, :write) do
      case Location.write(location, value, view) do
        {:ok, view} -> {:ok, view}
        {:error, reason} -> {:error, "cannot write the #{Location.describe(location)}: #{reason}"}
      end
    end
  rescue
    error in [FunctionClauseError, KeyError] ->
      {:error, "invalid write location (#{Exception.message(error)})"}
  end

  # The request line is settled once the request head phase has run: the
  # codecs forward a body step's header writes, not a new target.
  defp phase_allowed(%{in: kind} = location, :request_body) when kind in [:url, :query],
    do:
      {:error,
       "a request body step cannot write the #{Location.describe(location)}: " <>
         "the request line is set before the body is read"}

  # The status line is settled once the response head phase has run.
  defp phase_allowed(%{in: :response_status} = location, :response_body),
    do:
      {:error,
       "a response body step cannot write the #{Location.describe(location)}: " <>
         "the status line is set before the body is read"}

  defp phase_allowed(_location, _phase), do: :ok

  # FR-096: the view a step's writes go into carries the variable cap, the
  # tenant's `body_inspect_max_bytes` with `Location.max_var_bytes/0` as
  # its floor (and the floor alone without a tenant). Only a step that
  # writes pays for the settings read.
  defp with_limits(view, frame) do
    limits = Map.get(view, :limits) || %{}
    Map.put(view, :limits, Map.put(limits, :var_bytes, var_bytes(tenant_of(frame))))
  end

  defp var_bytes(nil), do: Location.max_var_bytes()

  defp var_bytes(tenant_id),
    do: max(Settings.get_body_inspect_max_bytes(tenant_id), Location.max_var_bytes())

  # A step that wrote records the variables after it, when there are any.
  defp with_vars(outcome, vars) when map_size(vars) == 0, do: outcome
  defp with_vars(outcome, vars), do: Map.put(outcome, :vars, vars)

  # And the context it wrote (spec 063 C13), recorded, redacted and masked
  # as its variables are.
  defp with_context(outcome, context) when map_size(context) == 0, do: outcome
  defp with_context(outcome, context), do: Map.put(outcome, :context, context)

  # ── helpers ────────────────────────────────────────────────────────────

  defp describe_result(result) when is_tuple(result) do
    shape =
      result
      |> Tuple.to_list()
      |> Enum.map_join(", ", fn
        value when is_atom(value) -> inspect(value)
        value when is_binary(value) -> "<#{byte_size(value)} bytes>"
        value when is_map(value) -> "%{#{value |> Map.keys() |> Enum.map_join(", ", &inspect/1)}}"
        _value -> "_"
      end)

    "{" <> shape <> "}"
  end

  defp describe_result(result) when is_atom(result), do: inspect(result)
  defp describe_result(_result), do: "of another type"

  # A step that raised, threw or exited is a fault of the proxy or the
  # plugin, and the failure the pipeline records carries only the message
  # (`caught_message/3`): the stacktrace goes to the log here, at error
  # whatever the pipeline's failure log level, with the exchange and
  # trace ids the failure line carries.
  defp log_crash(step, frame, kind, reason, stacktrace) do
    identity = failure_identity(step, frame)

    Logger.error(
      "Pipeline #{inspect(identity.pipeline_name)} (#{identity.pipeline_id}) step " <>
        "#{Prepare.label(identity.path, identity.step_id, identity.plugin)} crashed in " <>
        "#{identity.phase} for exchange #{identity.exchange_id || "unknown"}:\n" <>
        LogSafe.crash(kind, reason, stacktrace),
      exch_id: identity.exchange_id,
      trace_id: Map.get(identity, :trace_id)
    )
  end

  # A raise reads as its message, as it always has; a throw or an exit says
  # which it was. Public for `Prepare`, which catches a plugin's `load/1`.
  @doc false
  def caught_message(:error, reason, stacktrace),
    do: :error |> Exception.normalize(reason, stacktrace) |> Exception.message()

  def caught_message(kind, reason, _stacktrace), do: "#{kind}: #{inspect(reason, limit: 5)}"

  # The exchange a failure belongs to. The request phase sees the request,
  # which carries it as `id` when the forwarder set one; later phases run
  # on the applied pipelines, whose execution data the engine built from
  # that request. Logger metadata is the last resort.
  defp exchange_id(%{phase: :request, msg: %{} = request}),
    do: Map.get(request, :id) || Logger.metadata()[:exch_id]

  defp exchange_id(frame) do
    case Map.get(frame.pipeline, :execution_data) do
      %{exchange_id: exchange_id} when not is_nil(exchange_id) -> exchange_id
      _ -> get_in(frame, [:ex, :request, :id]) || Logger.metadata()[:exch_id]
    end
  end

  # What a phase check knows besides the step (`asks_for?/3`): the callees
  # the run finds its Call steps among (`CallTargets.find/3`'s `callees`),
  # how deep in calls the check is, and the plugin settings Configuration
  # steps set (`skip_configured/1`), which may skip a step.
  defp needs_context(pipeline),
    do: %{
      callees: Map.get(pipeline, :callees),
      depth: 0,
      directives: Map.get(pipeline, :fill_directives)
    }

  # The callees a running step's run finds: its own, on the request
  # (`callee/3`).
  defp frame_callees(frame),
    do: %{targets: Map.get(frame.ex, :call_targets), drafts: Map.get(frame.ex, :called_drafts)}

  defp asks_for?(%{disabled: true}, _phase, _needs), do: false
  defp asks_for?(%{error: [_ | _]}, _phase, _needs), do: false
  defp asks_for?(%{module: nil}, _phase, _needs), do: false

  # A step a Configuration step skips for this exchange
  # (`Runner.Fill.skipping/2`) asks for no body: the proxy holds none for
  # it. It asks for the head phase of its side instead (its section is
  # walked on that side only), cheap, where the walk records it skipped,
  # so the execution says why it did not run. One whose body run is
  # skipped (`Runner.Fill.skipping_part/2`) asks for its head phase alone,
  # and holds no body either; one whose head run is skipped asks for the
  # body phase as well, where it runs.
  defp asks_for?(%{fill: %{}} = step, phase, %{directives: %{} = directives} = needs) do
    case Fill.skipping(step, directives) do
      nil ->
        case Fill.skipping_part(step, directives) do
          {:body, _key, _value} -> phase in [:request, :response] and runs_in?(step, phase, needs)
          _none_or_head -> runs_in?(step, phase, needs)
        end

      _skip ->
        phase in [:request, :response]
    end
  end

  defp asks_for?(step, phase, needs), do: runs_in?(step, phase, needs)

  defp runs_in?(step, phase, needs) when not is_map_key(step, :construct),
    do: runs_in?(with_construct(step), phase, needs)

  # A call asks for a phase when its callee does (looked up now: the callee
  # may change after the caller was prepared), at most as deep as calls go,
  # and for the body phase it follows the body step before it into
  # (`Prepare`'s `call_follows?`), which runs then even when nothing else
  # asks for it; it holds the body there only when its callee does
  # (`holds_body?/4`).
  defp runs_in?(%{construct: :call} = step, phase, needs) do
    callee_needs?(step, phase, needs) or
      (Map.get(needs, :holding?) != true and Map.get(step, :follows?) == true and
         phase in Map.get(step, :needs, []))
  end

  defp runs_in?(%{needs: needs}, phase, _needs), do: phase in needs

  defp runs_in?(step, phase, _needs),
    do: phase in StepKinds.requirements(step.module, step.opts, Map.get(step, :adapter))

  defp callee_needs?(_step, _phase, %{depth: depth}) when depth >= @max_call_depth, do: false

  defp callee_needs?(step, phase, needs) do
    case needs_callee(step, needs.callees) do
      {:ok, callee} ->
        # The callee's own Call steps find their callees as its run would:
        # among those it carries, else the ones this call was found among.
        inner = %{
          callees: Map.get(callee, :callees) || needs.callees,
          depth: needs.depth + 1,
          directives: Map.get(needs, :directives),
          holding?: Map.get(needs, :holding?)
        }

        # The nodes a call runs (`callee_nodes/2`), not the callee's own
        # flow: in a call its Implementation is on the caller's side, so
        # a step that writes the response there writes the request body
        # here and asks for that phase.
        callee
        |> callee_nodes(phase_side(phase))
        |> Node.steps_in()
        |> Enum.any?(&asks_for?(&1, phase, inner))

      :error ->
        false
    end
  end

  # The pipeline a call runs, for the phases it asks for, found as the run
  # finds it (`callee/3`): the one the step carries (`CallHarness`: a call
  # test's or a preview's pipeline, which need not be stored), else among
  # `callees` (the ones its pipeline carries, `CallTargets.with_callees/2`:
  # a test run's pipelines, a preview's drafts; or the run's own), else
  # the tenant's.
  @doc false
  def needs_callee(%{opts: %{callee: %{} = callee}}, _callees), do: {:ok, callee}

  def needs_callee(step, callees) do
    tenant_id =
      step
      |> Map.get(:contexts, %{})
      |> Map.values()
      |> Enum.find_value(&Map.get(&1, :tenant_id))

    CallTargets.find(callees, tenant_id, call_target(step))
  end

  defp log_failure(step, frame, %Error{} = error),
    do: log_failure(failure_identity(step, frame), error)

  # A streamed step fails after its walk is over (`stream_failure/3`), so
  # what the log names is taken from the step and its frame when the
  # filter is planned.
  defp failure_identity(step, frame) do
    %{
      plugin: step.plugin,
      step_id: Map.get(step, :id),
      path: Map.get(step, :path),
      pipeline_id: pipeline_id(frame.pipeline),
      pipeline_name: Map.get(frame.pipeline, :name) || Map.get(frame.pipeline, :pipeline_name),
      tenant_id: Map.get(frame.pipeline, :tenant_id),
      failure_log_level: Map.get(frame.pipeline, :failure_log_level),
      test_run?: Map.get(frame.ex, :test_run?) == true,
      phase: frame.phase,
      exchange_id: exchange_id(frame),
      trace_id: trace_hex(frame)
    }
  end

  # The exchange's trace for the failure line's metadata, as 32 hex
  # (`Proxy.TraceContext`): the request's trace, else its own id; in the
  # later phases from the execution data, which the engine built from it.
  defp trace_hex(frame) do
    case trace_of(frame) do
      trace when is_binary(trace) -> TraceContext.to_hex(trace)
      nil -> Logger.metadata()[:trace_id]
    end
  end

  defp trace_of(%{phase: :request, msg: %{} = request}),
    do: Map.get(request, :trace_id) || Map.get(request, :id)

  defp trace_of(frame) do
    case Map.get(frame.pipeline, :execution_data) do
      %{trace_id: trace} when is_binary(trace) ->
        trace

      %{exchange_id: exchange_id} when is_binary(exchange_id) ->
        exchange_id

      _ ->
        request = get_in(frame, [:ex, :request]) || %{}
        Map.get(request, :trace_id) || Map.get(request, :id)
    end
  end

  defp log_failure(step, %Error{} = error) do
    step
    |> failure_level(error.type)
    |> log_at(
      fn ->
        "Pipeline #{inspect(step.pipeline_name)} (#{step.pipeline_id}) " <>
          "step #{Prepare.label(step.path, step.step_id, step.plugin)} failed in #{step.phase} " <>
          "for exchange #{step.exchange_id || "unknown"}: #{error.type}: #{error.message}"
      end,
      exch_id: step.exchange_id,
      trace_id: Map.get(step, :trace_id)
    )

    :telemetry.execute(
      [:alternera, :pipelines, :step, :error],
      %{count: 1},
      %{
        plugin: step.plugin,
        step_id: step.step_id,
        path: step.path,
        pipeline_id: step.pipeline_id,
        tenant_id: step.tenant_id,
        phase: step.phase,
        error_type: error.type,
        exchange_id: step.exchange_id,
        test_run: Map.get(step, :test_run?) == true
      }
    )
  end

  # The level a pipeline's failures go to the log at (its
  # `failure_log_level`, default debug; nil for off): a failure is the
  # pipeline's outcome, recorded in its execution either way. A step that
  # crashed is a fault of the proxy, an error whatever the pipeline says.
  # A pipeline test run's failure (spec 067) is the test's result, shown
  # where the test runs: debug, whatever the pipeline says, even a crash.
  defp failure_level(%{test_run?: true}, _type), do: :debug
  defp failure_level(_pipeline, "crashed"), do: :error

  defp failure_level(pipeline, _type) do
    case Map.get(pipeline, :failure_log_level) || Map.get(pipeline, "failure_log_level") do
      "off" -> nil
      "info" -> :info
      "warning" -> :warning
      "error" -> :error
      _debug -> :debug
    end
  end

  defp log_at(level, message, metadata \\ [])
  defp log_at(nil, _message, _metadata), do: :ok
  defp log_at(level, message, metadata), do: Logger.log(level, message, metadata)

  defp record(frame, outcome), do: %{frame | outcomes: [outcome | frame.outcomes]}

  defp put_time(outcome, us) when is_integer(us), do: Map.put(outcome, :time_us, us)
  defp put_time(outcome, _none), do: outcome

  defp put_reductions(outcome, n) when is_integer(n), do: Map.put(outcome, :reductions, n)
  defp put_reductions(outcome, _none), do: outcome

  defp outcome(step, frame, outcome, summary, error) do
    base = %{
      plugin: step.plugin,
      outcome: outcome,
      summary: summary,
      error: error,
      path: Map.get(step, :path),
      section: frame.section,
      side: phase_side(frame.phase),
      phase: frame.phase
    }

    base =
      case step do
        %{id: step_id} when is_binary(step_id) -> Map.put(base, :id, step_id)
        _step -> base
      end

    case step do
      %{skipped: [_ | _] = skipped} -> Map.put(base, :skipped_entries, skipped)
      _step -> base
    end
  end

  @doc "A pipeline's id: `id` in the interpreted cache, `pipeline_id` in an older compiled payload."
  @spec pipeline_id(map()) :: String.t() | nil
  def pipeline_id(pipeline), do: PipelineHook.key(pipeline)

  defp pipeline_identity(pipeline) do
    %{
      tenant_id: Map.get(pipeline, :tenant_id),
      pipeline_id: pipeline_id(pipeline),
      pipeline_name: Map.get(pipeline, :name) || Map.get(pipeline, :pipeline_name),
      cache_version: Map.get(pipeline, :cache_version)
    }
  end
end
