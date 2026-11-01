defmodule AlterneraProxy.Pipelines.Runner do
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
  (`directional: true` in `use AlterneraProxy.Plugin`): `request` in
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
  works on the prepared form. A prepared step is

      %{plugin: plugin_id, id: String.t() | nil, path: String.t(),
        section: atom, module: module | nil, feature: atom | nil, opts: term,
        error: [String.t()] | nil, skipped: [String.t()],
        contexts: %{phase => context}, needs: [phase], disabled: boolean,
        policy: :fail | :continue, timeout_ms: pos_integer,
        any_phase?: boolean, stoppable?: boolean}

  and a prepared container `%{type: :choice | :try, id, path, disabled,
  …}` with its lists prepared the same way. Everything is plain data, so
  the compiler embeds it as a literal.

  Stored settings are loaded leniently (the plugin's `load/1`): an entry
  the plugin cannot use is skipped and named in `skipped`, logged once
  here, and every outcome of the step carries the names as
  `skipped_entries`. A disabled step is prepared as `disabled: true`
  without its plugin being looked up. A step whose plugin is not
  installed, refuses its settings, or whose `load/1` raised is prepared
  with an `error` and never runs (`:unavailable`).

  ## The walk

  In each phase the runner walks the side's tree depth first. A step
  runs in a phase when its plugin asks for it (`needs`); in a head phase
  every step of the side gets an outcome (`:skipped` when it runs in
  another phase), in a body phase only the steps that run there. For each
  step the runner checks, in order: disabled, unavailable, licensed, the
  pipeline's budget, then calls the phase, catching everything.

  A step's result is one of the contract's (`AlterneraProxy.Plugin`): the
  message changed (`:applied`), `{:skip, reason}`, `{:respond, answer,
  extras}` (the step answers the exchange: the walk ends with `:respond`)
  or `{:error, type, message}` (a failure of that type). A raise, a throw
  or an exit is a failure of type `crashed`; a result outside the contract
  (the reserved `{:halt, …}` included) is `invalid_result`; a write the
  phase may not make is `write_refused`. Every failure is logged with the
  pipeline, the step and the exchange and emitted as `[:alternera_proxy,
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
  Respond, a Fail and a phase-neutral step (`Plugin.neutral?/1`: it reads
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
  its context; Script uses it as its sandbox limit. A step that runs in
  the codec process (every plugin but Script) is not interrupted: when it
  took longer than its time it fails with `timeout` (or `deadline`) and
  its result is discarded.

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
  body phase runs it there. The callee's own match, On error and deadline
  do not apply; its failures are the calling step's, and the error keeps
  the callee's failed step as `step`. Its outcomes are
  nested under the calling step's (`calls`).

  ## Results

  `run_request/2`, `run_response/3` and `run_body/5` return a
  `Runner.Result`. Outcomes carry the step's `id`, its `path` and its
  `section`. A pipeline's directives merge earliest first, and
  `merge_directives/1` merges pipelines the same way, so the first step to
  set a key wins, except the redaction lists, which are the union of every
  step's, and `authorization_renewal`, which the last step to set it wins:
  it describes the `Authorization` value on the wire, which the last
  Authorize step wrote (`Proxy.AuthRenewal`).
  """

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PathParams
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Pipelines.SavedStepOutputs
  alias AlterneraProxy.Pipelines.SecretParts
  alias AlterneraProxy.Pipelines.Sections
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.CacheKey
  alias AlterneraProxy.Pipelines.Store.Delta
  alias AlterneraProxy.Pipelines.Store.Flight
  alias AlterneraProxy.Pipelines.Store.Limits, as: StoreLimits
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Pipelines.TenantVars
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Reductions
  alias AlterneraProxy.Plugin.Provisional.StepHeap
  alias AlterneraProxy.Plugin.StepOutputs
  alias AlterneraProxy.Plugin.Targets
  alias AlterneraProxy.Plugin.UnresolvedVariableError
  alias AlterneraProxy.Plugins.Script.Reads
  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.Proxy.Streaming.H1Grammar
  alias AlterneraProxy.Proxy.Streaming.LocalAnswer
  alias AlterneraProxy.Proxy.TraceContext
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  require Body

  @phases [:request, :response, :request_body, :response_body]
  @default_timeout_ms 10_000
  @default_deadline_ms 10_000
  @max_timeout_ms 600_000
  @max_call_depth 8
  # The iterations of a For each step its record keeps, beside the failed ones.
  @for_each_recorded_items 20
  # How much of a spooled body a preview's step trace keeps (`traced/1`).
  @trace_body_bytes 262_144

  @type phase :: :request | :response | :request_body | :response_body

  @type prepared_step :: %{
          required(:plugin) => String.t() | nil,
          required(:id) => String.t() | nil,
          required(:module) => module() | nil,
          required(:feature) => atom() | nil,
          required(:opts) => term(),
          required(:error) => [String.t()] | nil,
          required(:skipped) => [String.t()],
          required(:contexts) => %{optional(phase()) => map()},
          required(:needs) => [phase()],
          optional(:path) => String.t(),
          optional(:section) => atom(),
          optional(:side) => :request | :response,
          optional(:policy) => :fail | :continue,
          optional(:timeout_ms) => pos_integer(),
          optional(:description) => String.t() | nil,
          optional(:any_phase?) => boolean(),
          optional(:neutral?) => boolean(),
          optional(:follows?) => boolean(),
          optional(:stoppable?) => boolean(),
          optional(:disabled) => boolean()
        }

  @type prepared_node :: prepared_step() | map()

  @type prepared_pivot :: %{
          required(:kind) => :continue | :upstream,
          required(:id) => String.t() | nil,
          required(:path) => String.t(),
          required(:try_id) => String.t() | nil,
          required(:catches) => [map()] | nil,
          optional(:try_path) => String.t()
        }

  @type prepared_flow :: %{
          required(:request) => [prepared_node()],
          required(:pivot) => prepared_pivot() | nil,
          required(:response) => [prepared_node()],
          optional(:call) => %{request: [prepared_node()], response: [prepared_node()]}
        }

  @type prepared_sections :: %{
          flow: prepared_flow(),
          on_error: %{request: [prepared_node()], response: [prepared_node()]}
        }

  @type outcome :: %{
          required(:plugin) => String.t() | nil,
          required(:outcome) =>
            :applied
            | :unlicensed
            | :unavailable
            | :failed
            | :skipped
            | :disabled
            | :responded
            | :branched
            | :caught
            | :called,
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
  the call depth, the error a catch or On error handles, and `stop`, the
  outcome of a phase that ended the exchange's steps (an answer or an
  uncaught error, `Result.summary/2`), for the codec to act on.
  `path_params` holds the values each applied pipeline's path template
  matched, by pipeline id (`Pipelines.PathParams`).

  `answered_at` is the pipeline whose answer the exchange gives when a
  step, an Implementation of own steps or an On error answered on the
  request side: only the response sides of the pipelines outside it run
  on the answer, and its own After too when its Implementation made the
  answer (`answered_own`); a Respond in Before skips it. `building` is the response an Implementation of own steps is making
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
          optional(:decisions) => map(),
          optional(:budgets) => map(),
          optional(:call_depth) => non_neg_integer(),
          optional(:error) => Error.t() | nil,
          optional(:stop) => map() | nil,
          optional(:secrets) => [ExchangeMetadata.secret_part()],
          optional(:phase_us) => phase_us(),
          optional(:answered_at) => String.t() | nil,
          optional(:answered_own) => boolean(),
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
  the body); nothing written, and the flow fails `no_response`.
  """
  @type building :: %{
          pipeline_id: String.t() | nil,
          status: 100..599 | nil,
          headers: map(),
          body: binary() | nil,
          step_id: String.t() | nil,
          written?: boolean()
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
          optional(:step_outputs) => map() | nil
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

  @doc """
  Prepares a pipeline's stored steps for running: a map with the sections
  (`before`, `implementation`, `after`) and `on_error` (atom or string
  keys; a missing one is empty). `identity` names the pipeline, for the
  step contexts. Logs every step that cannot run.

  The result's `flow` is the runner's view of the sections
  (`Pipelines.Flow.split/1`): `request` is Before, prepared with the
  request direction, followed by the Implementation's own steps when it
  holds no pivot, prepared with the `answer` direction (they may write the
  response they make); `pivot` is the Implementation's Continue or
  Upstream as `%{kind, id, path, try_id, catches}` (`catches` are the
  catches of the Try around it, prepared for the response side, or nil),
  nil when it holds none; `response` is After, prepared with the response
  direction. Each node keeps the path of its stored position
  (`before/<index>/…`, `implementation/…`, `after/…`). `call` holds the
  three sections in order, the pivot left out, prepared once for each
  direction, for a Call step that runs the pipeline as a callee.

  On error is prepared twice, once for each direction: it runs in the
  phase of the error it handles.

  A map with one `flow` list (a pivot step in it) is cut into the
  sections first (`Flow.from_list/1`). A map in the shape before the
  sections (`on_receive`, `on_send`, `continue`: a pipeline built in
  memory by an older caller, an export read before it is imported) is
  prepared with its two lists as the two sides, keeping their paths
  (`on_receive/<index>`, `on_send/<index>`), around a Continue when it is
  marked `continue`, an Upstream otherwise, which no stored step stands
  for (its `id` is nil). A list, the flat step list pipelines had before
  sections, is split by each step's `direction` (`Sections.split_flat/2`)
  with every step given the `continue` policy, as the data migration
  stored it.
  """
  @spec prepare(map() | [map()] | nil, identity()) :: prepared_sections()
  def prepare(lists, identity \\ %{})
  def prepare(nil, identity), do: prepare(%{}, identity)

  def prepare(steps, identity) when is_list(steps),
    do: prepare(Sections.split_flat(steps, continue: true), identity)

  def prepare(lists, identity) when is_map(lists) do
    on_error = Flow.get(lists, :on_error)

    identity =
      identity
      |> Map.put_new(:cache_version, cache_version(lists))
      |> Map.put(:cache_containers, cache_containers(lists))

    flow =
      cond do
        Flow.sectioned?(lists) ->
          prepare_sections(lists, identity)

        is_list(Map.get(lists, :flow, Map.get(lists, "flow"))) ->
          lists
          |> Map.get(:flow, Map.get(lists, "flow"))
          |> Flow.from_list()
          |> prepare_sections(identity)

        Flow.legacy?(lists) ->
          prepare_legacy(lists, identity)

        true ->
          prepare_sections(%{}, identity)
      end

    %{
      flow: flow,
      on_error: %{
        request: prepare_section(on_error, :on_error, "request", identity),
        response: prepare_section(on_error, :on_error, "response", identity)
      },
      cache_version: identity.cache_version
    }
    |> with_step_reads(step_refs(lists))
    |> with_call_results()
  end

  # The version of a pipeline's steps its cache containers keep their own
  # entries under (spec 062 R4, Q2): a hash of the stored sections, so a
  # save that changes them leaves the old entries unreachable on every
  # instance, and the same steps give the same version wherever they are
  # prepared (the engine, the compiler, a call).
  defp cache_version(lists) do
    sections = if Flow.sectioned?(lists), do: Flow.sections(lists), else: lists
    sections |> :erlang.phash2(4_294_967_296) |> Integer.to_string(36)
  end

  # The pipeline's cache containers by id, for the Store steps that
  # invalidate one (`with_cache_target/2`). A response cache (a cache
  # around the Upstream step) keys its entries as `response_cache/3` and
  # `response_key/5` do: its own default key, and an Accept-Encoding
  # variant per entry (`response?`).
  defp cache_containers(lists) when is_map(lists) do
    for {node, _path} <- Node.flatten(stored_nodes(lists), ""),
        is_map(node) and Node.type(node) == :cache,
        id = Node.id(node),
        into: %{} do
      response? = Flow.pivot_cache?(node)

      {id,
       %{
         key: node_get(node, "key") || CacheKey.default(),
         store: node_get(node, "store"),
         response?: response?
       }}
    end
  end

  # A Store step's invalidate names a container of its own pipeline: it
  # gets the container's key template and store (`Plugins.Store`).
  defp with_cache_target(
         %{plugin: "store", opts: %{operation: :invalidate, cache: id} = opts} = step,
         identity
       ) do
    target =
      case Map.get(Map.get(identity, :cache_containers) || %{}, id) do
        nil ->
          nil

        %{store: store} = container when is_binary(store) and store != "" ->
          %{key: container.key, ref: {:named, store}, response?: container.response?}

        container ->
          case Map.get(identity, :pipeline_id) do
            nil ->
              nil

            pipeline ->
              %{
                key: container.key,
                ref: {:private, to_string(pipeline), Map.get(identity, :cache_version, "0"), id},
                response?: container.response?
              }
          end
      end

    %{step | opts: Map.put(opts, :cache_target, target)}
  end

  defp with_cache_target(step, _identity), do: step

  # The steps of the sections a call runs (`flow.call`) may each be the
  # last that produces a value, the call's result (`run_callee/4`): each
  # keeps its default output on the frame (`result?`), and a Request keeps
  # its body to give it (`keep_body?`). The flow's own sides are not
  # touched: outside a call nothing reads a result. This is safe because
  # `prepare_sections/2` prepares the `call` lists on their own; were they
  # ever to share prepared nodes with `request` or `response`, the marks
  # would reach those too.
  defp with_call_results(%{flow: %{call: %{} = call} = flow} = prepared) do
    nodes = &Enum.map(&1, fn node -> as_result(node) end)
    call = call |> update_present(:request, nodes) |> update_present(:response, nodes)
    %{prepared | flow: %{flow | call: call}}
  end

  defp with_call_results(prepared), do: prepared

  defp as_result(%{type: :choice} = node) do
    %{
      node
      | branches:
          Enum.map(node.branches, &%{&1 | steps: Enum.map(&1.steps, fn n -> as_result(n) end)}),
        otherwise: Enum.map(node.otherwise, &as_result/1)
    }
  end

  defp as_result(%{type: :try} = node) do
    %{
      node
      | steps: Enum.map(node.steps, &as_result/1),
        catches:
          Enum.map(node.catches, &%{&1 | steps: Enum.map(&1.steps, fn n -> as_result(n) end)})
    }
  end

  defp as_result(%{type: :cache} = node), do: %{node | steps: Enum.map(node.steps, &as_result/1)}

  defp as_result(%{plugin: "request", opts: %{} = opts} = step),
    do: %{step | opts: Map.put(opts, :keep_body?, true)} |> Map.put(:result?, true)

  defp as_result(%{plugin: _plugin} = step), do: Map.put(step, :result?, true)
  defp as_result(other), do: other

  # ── step outputs ───────────────────────────────────────────────────────

  # What the pipeline's steps read of each other's outputs
  # (`Plugin.StepOutputs`): `steps` locations, `${steps.…}` templates
  # and `step` conditions anywhere in its stored lists, and what its
  # scripts name (`Script.Reads`); `:all` when a script may reach any step.
  defp step_refs(lists) do
    scripts =
      lists
      |> stored_nodes()
      |> Node.steps_in()
      |> Enum.flat_map(fn step ->
        with "script" <- to_string(node_get(step, "plugin")),
             %{} = settings <- node_get(step, "settings"),
             source when is_binary(source) <- Map.get(settings, "source") do
          case source |> Reads.analyse() |> StepOutputs.script_refs() do
            {:ok, pairs} -> pairs
            :unknown -> [:all]
          end
        else
          _other -> []
        end
      end)

    StepOutputs.refs(StepOutputs.settings_refs(lists) ++ scripts)
  end

  defp stored_nodes(lists) when is_map(lists) do
    Enum.flat_map(lists, fn
      {_key, nodes} when is_list(nodes) -> nodes
      _other -> []
    end)
  end

  defp stored_nodes(lists) when is_list(lists), do: lists
  defp stored_nodes(_other), do: []

  # Each prepared step whose outputs a later step reads carries what is
  # read (`reads_of`, `StepOutputs.read_of/2`), so the runner keeps its
  # `body` and `outputs` only then; a Request whose body is read keeps it
  # (`keep_body?` in its options) instead of releasing it unread.
  defp with_step_reads(prepared, refs) when refs == %{}, do: prepared

  defp with_step_reads(%{flow: flow, on_error: on_error} = prepared, refs) do
    nodes = &reads_in_nodes(&1, refs)

    flow =
      flow
      |> update_present(:request, nodes)
      |> update_present(:response, nodes)
      |> update_present(:call, fn call ->
        call |> update_present(:request, nodes) |> update_present(:response, nodes)
      end)
      |> update_present(:pivot, fn
        %{catches: [_ | _] = catches} = pivot ->
          %{pivot | catches: Enum.map(catches, &%{&1 | steps: nodes.(&1.steps)})}

        pivot ->
          pivot
      end)

    %{
      prepared
      | flow: flow,
        on_error: %{request: nodes.(on_error.request), response: nodes.(on_error.response)}
    }
  end

  defp update_present(map, key, fun) do
    case map do
      %{^key => value} when not is_nil(value) -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp reads_in_nodes(nodes, refs) when is_list(nodes),
    do: Enum.map(nodes, &reads_in_node(&1, refs))

  defp reads_in_nodes(other, _refs), do: other

  defp reads_in_node(%{type: :choice} = node, refs) do
    %{
      node
      | branches: Enum.map(node.branches, &%{&1 | steps: reads_in_nodes(&1.steps, refs)}),
        otherwise: reads_in_nodes(node.otherwise, refs)
    }
  end

  defp reads_in_node(%{type: :try} = node, refs) do
    %{
      node
      | steps: reads_in_nodes(node.steps, refs),
        catches: Enum.map(node.catches, &%{&1 | steps: reads_in_nodes(&1.steps, refs)})
    }
  end

  defp reads_in_node(%{type: :cache} = node, refs),
    do: %{node | steps: reads_in_nodes(node.steps, refs)}

  defp reads_in_node(%{} = step, refs) do
    case StepOutputs.read_of(refs, Map.get(step, :id)) do
      nil ->
        step

      read ->
        step = Map.put(step, :reads_of, read)

        if step.plugin == "request" and is_map(step.opts) and StepOutputs.reads?(read, "body"),
          do: %{step | opts: Map.put(step.opts, :keep_body?, true)},
          else: step
    end
  end

  defp reads_in_node(other, _refs), do: other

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

  # A body step's `body` output is the body it returned, unless it gave its
  # own (a Script or a Transform writing elsewhere): taken only when a later
  # step reads it.
  defp body_output(extras, step, new_body) do
    values = Map.get(extras, :values) || %{}

    if not Map.has_key?(values, "body") and
         (StepOutputs.reads?(Map.get(step, :reads_of), "body") or Map.get(step, :result?) == true) and
         step.plugin != "request",
       do: Map.put(extras, :values, Map.put(values, "body", new_body)),
       else: extras
  end

  # A body a step returned as a handle is read: an output is a value.
  defp plain_values(values) do
    Map.new(values, fn
      {name, value} when is_tuple(value) ->
        {name, if(Body.is_body(value), do: Body.read(value), else: value)}

      pair ->
        pair
    end)
  end

  defp prepare_legacy(lists, identity) do
    get = fn key ->
      case Map.get(lists, key, Map.get(lists, Atom.to_string(key))) do
        list when is_list(list) -> list
        _none -> []
      end
    end

    continue? = Map.get(lists, :continue, Map.get(lists, "continue")) == true

    %{
      request: prepare_section(get.(:on_receive), :on_receive, "request", identity),
      pivot: %{
        kind: if(continue?, do: :continue, else: :upstream),
        id: nil,
        path: "implementation/pivot",
        try_id: nil,
        catches: nil
      },
      response: prepare_section(get.(:on_send), :on_send, "response", identity)
    }
  end

  defp prepare_sections(sections, identity) do
    before = Flow.get(sections, :before)
    implementation = Flow.get(sections, :implementation)
    after_nodes = Flow.get(sections, :after)
    %{pivot: pivot} = Flow.split(sections)

    own = if pivot, do: [], else: implementation
    quiet = quiet(identity)

    before_request = prepare_indexed(before, :before, :request, "request", identity)
    after_response = prepare_indexed(after_nodes, :after, :response, "response", identity)

    %{
      request:
        before_request ++ prepare_indexed(own, :implementation, :request, "answer", identity),
      pivot: pivot && prepare_pivot(hd(implementation), identity),
      response: after_response,
      call: %{
        request:
          before_request ++
            prepare_indexed(own, :implementation, :request, "request", quiet) ++
            prepare_indexed(after_nodes, :after, :request, "request", quiet),
        response:
          prepare_indexed(before, :before, :response, "response", quiet) ++
            prepare_indexed(own, :implementation, :response, "response", quiet) ++ after_response
      }
    }
  end

  defp quiet(identity), do: Map.put(identity, :quiet_prepare, true)

  # A section's nodes at their stored positions, all on one side. Their
  # `section` is `:flow` (the pipeline's steps, as against On error); the
  # path names the stored section.
  defp prepare_indexed(nodes, section, side, direction, identity) do
    ctx = %{section: :flow, side: side, direction: direction, identity: identity}
    name = Atom.to_string(section)

    {prepared, _body_seen?} =
      nodes
      |> Enum.with_index()
      |> Enum.map_reduce(false, fn {node, index}, body_seen? ->
        prepare_node(node, Node.child_path(name, nil, index), ctx, body_seen?)
      end)

    prepared
  end

  defp prepare_pivot(node, identity) do
    path = Node.child_path("implementation", nil, 0)

    cond do
      Flow.pivot?(node) ->
        %{kind: Flow.kind(node), id: Node.id(node), path: path, try_id: nil, catches: nil}

      Flow.pivot_cache?(node) ->
        [step] = node_get(node, "steps")

        %{
          kind: Flow.kind(step),
          id: Node.id(step),
          path: Node.child_path(path, "cache", 0),
          try_id: nil,
          catches: nil,
          cache: response_cache(node, path, identity)
        }

      true ->
        [inner] = node_get(node, "steps")
        ctx = %{section: :flow, side: :response, direction: "response", identity: identity}
        {try_node, _} = prepare_try(node, path, ctx, false)
        inner_path = Node.child_path(path, "try", 0)

        {step, step_path, cache} =
          if Flow.pivot_cache?(inner) do
            [step] = node_get(inner, "steps")

            {step, Node.child_path(inner_path, "cache", 0),
             response_cache(inner, inner_path, identity)}
          else
            {inner, inner_path, nil}
          end

        %{
          kind: Flow.kind(step),
          id: Node.id(step),
          path: step_path,
          try_id: Node.id(node),
          try_path: path,
          catches: try_node.catches
        }
        |> put_present(:cache, cache)
    end
  end

  @default_cache_statuses [200, 203, 204, 301, 404, 410]

  # A cache around the Upstream step (spec 062 S3, the response cache):
  # its settings as `visit_cache/2` reads a container's, and the response
  # rules (FR-030). It is never walked: the cascade looks it up where the
  # upstream would be called (`finish_cascade/2`), and the response head
  # decides whether the upstream's response is kept (`record_pivot/3`).
  defp response_cache(node, path, identity) do
    response = node_get(node, "response") || %{}
    get = fn key, atom, default -> Map.get(response, key, Map.get(response, atom, default)) end

    %{
      type: :cache,
      id: Node.id(node) || path,
      path: path,
      disabled: Node.disabled?(node) or node_get(node, "disabled") == true,
      waits?: false,
      key: node_get(node, "key") || CacheKey.default(),
      ttl: integer_setting(node_get(node, "ttl")),
      store: node_get(node, "store"),
      skip_lookup_when: List.wrap(node_get(node, "skip_lookup_when")),
      store_when: node_get(node, "store_when"),
      wait_ms: integer_setting(node_get(node, "wait_ms")),
      limits: cache_limits(node_get(node, "limits")),
      version: Map.get(identity, :cache_version) || "0",
      dry_run?: Map.get(identity, :dry_run?) == true,
      body_phase: nil,
      response: %{
        statuses: get.("statuses", :statuses, @default_cache_statuses),
        cache_authorized: get.("cache_authorized", :cache_authorized, false) == true,
        allow_set_cookie: get.("allow_set_cookie", :allow_set_cookie, false) == true,
        status_header: get.("status_header", :status_header, false) == true
      }
    }
  end

  @doc """
  A pipeline with its steps prepared: the pipeline's stored `flow` and
  `on_error` replaced by `prepare/2`'s result. A pipeline whose steps are
  already prepared passes through.
  """
  @spec prepare_pipeline(map(), identity()) :: map()
  def prepare_pipeline(pipeline, identity) do
    if prepared?(pipeline) do
      pipeline
    else
      stored = Map.take(pipeline, Flow.keys() ++ [:on_receive, :on_send, :continue])

      pipeline
      |> Map.drop([:on_receive, :on_send, :continue])
      |> Map.merge(prepare(stored, identity))
    end
  end

  @doc "Whether a pipeline's steps are prepared (`prepare/2`)."
  @spec prepared?(map()) :: boolean()
  def prepared?(%{flow: %{request: _, response: _}, on_error: %{request: _, response: _}}),
    do: true

  def prepared?(_pipeline), do: false

  @doc """
  The direction a step on `side` is prepared with: `"request"` in Before,
  `"answer"` for the Implementation's own steps (`side` `:request` with
  `own?` true, or `:implementation`), which may write the response they
  make, `"response"` in After; nil for On error and the pivot.
  """
  @spec side_direction(atom(), boolean()) :: String.t() | nil
  def side_direction(:implementation, _own?), do: "answer"
  def side_direction(:request, true), do: "answer"
  def side_direction(:request, _pivotless?), do: "request"
  def side_direction(:response, _pivotless?), do: "response"
  def side_direction(_side, _pivotless?), do: nil

  # The plugins whose step makes a response in an Implementation of own
  # steps: one that answers (Respond, Fail), a Script that names no place,
  # whose result goes to its own body, the response there, and a Request, a
  # Call or a Script whose To rows write the response
  # (`writes_response?/1`); without rows they only keep their outputs.
  @producing ~w(respond fail)
  @row_producing ~w(request call script)

  @doc """
  Whether a flow's nodes hold, at any depth, an enabled step that can make
  a response: one of the plugins that answer or produce (`@producing`).
  An Implementation of own steps and without one fails `no_response`
  (`Pipelines.FlowCheck` warns).
  """
  @spec produces_response?([map()]) :: boolean()
  def produces_response?(nodes) do
    nodes
    |> Node.without_inline()
    |> Node.steps_in(skip_disabled: true)
    |> Enum.any?(fn step ->
      plugin = to_string(Map.get(step, "plugin", Map.get(step, :plugin)))

      Step.enabled?(step) and
        (plugin in @producing or (plugin in @row_producing and writes_response?(step)))
    end)
  end

  @response_kinds ~w(response_body response_status response_headers)

  defp writes_response?(step) do
    settings = Map.get(step, "settings", Map.get(step, :settings)) || %{}

    script_default_body?(step, settings) or response_rows?(settings)
  end

  # A Script with neither `target` nor `targets` writes its own body: in
  # an Implementation of own steps, the response.
  defp script_default_body?(step, settings) do
    to_string(Map.get(step, "plugin", Map.get(step, :plugin))) == "script" and
      not Map.has_key?(settings, "target") and not Map.has_key?(settings, "targets")
  end

  defp response_rows?(settings) do
    rows =
      case Map.get(settings, "target") do
        %{} = to -> [%{"to" => to} | List.wrap(Map.get(settings, "targets"))]
        _none -> List.wrap(Map.get(settings, "targets"))
      end

    Enum.any?(rows, &match?(%{"to" => %{"in" => kind}} when kind in @response_kinds, &1))
  end

  defp prepare_section(nodes, section, direction, identity) do
    side = if direction == "response", do: :response, else: :request
    ctx = %{section: section, side: side, direction: direction, identity: identity}

    {prepared, _body_seen?} = prepare_list(nodes, Atom.to_string(section), nil, ctx, false)
    prepared
  end

  defp prepare_list(nodes, parent, segment, ctx, body_seen?) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.map_reduce(body_seen?, fn {node, index}, body_seen? ->
      prepare_node(node, Node.child_path(parent, segment, index), ctx, body_seen?)
    end)
  end

  defp prepare_list(_other, _parent, _segment, _ctx, body_seen?), do: {[], body_seen?}

  defp prepare_node(node, path, ctx, body_seen?) when is_map(node) do
    case Node.type(node) do
      :step -> prepare_tree_step(node, path, ctx, body_seen?)
      :choice -> prepare_choice(node, path, ctx, body_seen?)
      :try -> prepare_try(node, path, ctx, body_seen?)
      :cache -> prepare_cache(node, path, ctx, body_seen?)
    end
  end

  defp prepare_node(other, path, ctx, body_seen?) do
    Logger.warning("Pipeline step is not an object: #{inspect(other)}")

    step =
      nil
      |> unavailable(nil, nil, nil, ["step is not an object"])
      |> Map.merge(%{path: path, section: ctx.section, side: ctx.side})

    {step, body_seen?}
  end

  # A choice after a body step waits for the body (`waits?`): the head
  # phase passes it, the body phase decides it on the variables the body
  # steps before it wrote, as a Respond or Fail after a body step runs in
  # the body phase. Its branches are prepared knowing it (`ctx.waiting`),
  # so a step that only runs on the head is marked `stranded`. On error
  # runs in the one phase of the error: its choices never wait.
  defp prepare_choice(node, path, ctx, body_seen?) do
    waits? = body_seen? and ctx.section != :on_error
    ctx = if waits?, do: Map.put(ctx, :waiting, true), else: ctx

    {branches, body_seen?} =
      node
      |> node_get("branches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map_reduce(body_seen?, fn {branch, index}, seen ->
        {steps, seen} =
          prepare_list(node_get(branch, "steps"), path, "branch:#{index}", ctx, seen)

        {%{when: List.wrap(node_get(branch, "when")), steps: steps}, seen}
      end)

    {otherwise, body_seen?} =
      prepare_list(node_get(node, "otherwise"), path, "otherwise", ctx, body_seen?)

    {%{
       type: :choice,
       id: Node.id(node),
       path: path,
       section: ctx.section,
       side: ctx.side,
       disabled: Node.disabled?(node),
       waits?: waits?,
       branches: branches,
       otherwise: otherwise
     }, body_seen?}
  end

  # The steps an inline For each holds, prepared as a pipeline of their own
  # that the step's `callee/3` finds: the loop's iterations cannot tell it
  # from a saved one, and the marks of a called pipeline's lists are made
  # here as `prepare/2` makes them.
  defp with_inline_callee(%{opts: %{} = opts, error: nil} = step, node, path, ctx) do
    if Node.inline_loop?(node) do
      side = if ctx.direction == "response", do: :response, else: :request
      steps = node_get(node, "steps")
      identity = quiet(ctx.identity)

      inner = %{
        ctx
        | section: :flow,
          side: side,
          direction: Atom.to_string(side),
          identity: identity
      }

      {nodes, _body_seen?} = prepare_list(steps, path, "each", inner, false)

      callee =
        %{
          flow: %{request: nodes, pivot: nil, response: [], call: %{side => nodes}},
          on_error: %{request: [], response: []}
        }
        |> with_step_reads(step_refs(steps))
        |> with_call_results()
        |> Map.merge(%{
          id: Map.get(ctx.identity, :pipeline_id),
          name: Map.get(ctx.identity, :pipeline_name),
          tenant_id: Map.get(ctx.identity, :tenant_id),
          inline?: true
        })

      %{step | opts: Map.put(opts, :callee, callee)}
    else
      step
    end
  end

  defp with_inline_callee(step, _node, _path, _ctx), do: step

  defp prepare_try(node, path, ctx, body_seen?) do
    {steps, body_seen?} = prepare_list(node_get(node, "steps"), path, "try", ctx, body_seen?)

    {catches, body_seen?} =
      node
      |> node_get("catches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map_reduce(body_seen?, fn {handler, index}, seen ->
        {handler_steps, seen} =
          prepare_list(node_get(handler, "steps"), path, "catch:#{index}", ctx, seen)

        {%{
           errors: catch_errors(node_get(handler, "errors")),
           when: List.wrap(node_get(handler, "when")),
           steps: handler_steps,
           then:
             if(node_get(handler, "then") in ["propagate", :propagate],
               do: :propagate,
               else: :continue
             )
         }, seen}
      end)

    {%{
       type: :try,
       id: Node.id(node),
       path: path,
       section: ctx.section,
       side: ctx.side,
       disabled: Node.disabled?(node),
       steps: steps,
       catches: catches
     }, body_seen?}
  end

  # A cache container (spec 062 S2). Its steps are prepared as a try's
  # are; `body_phase` is the body phase of its side when a step in it runs
  # there: the fill ends in that phase, and the body is held for it. A key
  # that reads the body makes it wait for the body as a choice does
  # (`waits?`): decided in the body phase, its head-only steps stranded.
  defp prepare_cache(node, path, ctx, body_seen?) do
    key = node_get(node, "key") || CacheKey.default()
    waits? = CacheKey.reads_body?(key) and ctx.section != :on_error
    inner = if waits?, do: Map.merge(ctx, %{waiting: true, waiting_in: :cache}), else: ctx
    {steps, body_seen?} = prepare_list(node_get(node, "steps"), path, "cache", inner, body_seen?)
    {_head, body} = direction_phases(ctx.direction)

    body_phase =
      if waits? or Enum.any?(Node.steps_in(steps), &(body in Map.get(&1, :needs, []))),
        do: body

    {%{
       type: :cache,
       id: Node.id(node),
       path: path,
       section: ctx.section,
       side: ctx.side,
       disabled: Node.disabled?(node) or node_get(node, "disabled") == true,
       waits?: waits?,
       key: key,
       ttl: integer_setting(node_get(node, "ttl")),
       store: node_get(node, "store"),
       skip_lookup_when: List.wrap(node_get(node, "skip_lookup_when")),
       store_when: node_get(node, "store_when"),
       wait_ms: integer_setting(node_get(node, "wait_ms")),
       limits: cache_limits(node_get(node, "limits")),
       version: Map.get(ctx.identity, :cache_version) || "0",
       # A preview prepares its pipeline as a dry run (`identity/0`): its
       # caches look up, and write nothing, from the first node on.
       dry_run?: Map.get(ctx.identity, :dry_run?) == true,
       body_phase: body_phase,
       steps: steps
     }, body_seen?}
  end

  defp integer_setting(value) when is_integer(value) and value >= 0, do: value
  defp integer_setting(_value), do: nil

  defp cache_limits(%{} = limits) do
    for {key, value} <- limits,
        key = to_string(key),
        key in ~w(max_entries max_value_bytes max_bytes max_body_bytes spill_threshold_bytes),
        is_integer(value),
        into: %{},
        do: {key, value}
  end

  defp cache_limits(_none), do: %{}

  defp catch_errors(errors) when is_list(errors) do
    case Enum.map(errors, &to_string/1) do
      [] -> nil
      types -> if "*" in types, do: nil, else: types
    end
  end

  defp catch_errors(_errors), do: nil

  defp node_get(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))

  defp node_get(_other, _key), do: nil

  defp prepare_tree_step(node, path, ctx, body_seen?) do
    plugin_id = node["plugin"] || node[:plugin]
    settings = node["settings"] || node[:settings] || %{}
    step_id = Step.id(node)

    base =
      if Step.enabled?(node) do
        prepare_enabled(plugin_id, settings, path, ctx, step_id, body_seen?)
      else
        disabled(plugin_id, step_id)
      end

    step =
      base
      |> Map.merge(%{
        path: path,
        section: ctx.section,
        side: ctx.side,
        policy: policy(node),
        timeout_ms: timeout_ms(node),
        description: node_get(node, "description")
      })
      |> with_cache_target(ctx.identity)
      |> with_inline_callee(node, path, ctx)
      |> stranded(ctx)

    {step, body_seen? or body_phase?(step, ctx.direction)}
  end

  @stranded_reason "the choice it is in waits for the body, and this step runs on the head"
  @stranded_cache_reason "the cache it is in keys on the body, and this step runs on the head"

  @doc "Why a step inside a choice that waits for the body does not run."
  @spec stranded_reason() :: String.t()
  def stranded_reason, do: @stranded_reason

  # A step inside a choice that waits for the body which cannot run in the
  # body phase (a Rewrite, a Configuration) would never run: it is recorded
  # skipped with the reason (`visit_step/2`). A save refuses it
  # (`FlowCheck`); this covers one stored before.
  defp stranded(step, %{waiting: true, direction: direction} = ctx) do
    reason =
      if Map.get(ctx, :waiting_in) == :cache, do: @stranded_cache_reason, else: @stranded_reason

    if Map.get(step, :needs, []) != [] and not body_phase?(step, direction),
      do: Map.put(step, :stranded, reason),
      else: step
  end

  defp stranded(step, _ctx), do: step

  defp body_phase?(step, direction) when direction in ["request", "answer"],
    do: :request_body in Map.get(step, :needs, [])

  defp body_phase?(step, "response"), do: :response_body in Map.get(step, :needs, [])
  defp body_phase?(_step, _direction), do: false

  @doc "A stored step's error policy: `:continue` when it says so, `:fail` otherwise."
  @spec policy(map()) :: :fail | :continue
  def policy(node) when is_map(node) do
    if Map.get(node, "on_error", Map.get(node, :on_error)) in ["continue", :continue],
      do: :continue,
      else: :fail
  end

  @doc "A stored step's timeout in milliseconds, the default when it sets none."
  @spec timeout_ms(map()) :: pos_integer()
  def timeout_ms(node) when is_map(node) do
    case Map.get(node, "timeout_ms", Map.get(node, :timeout_ms)) do
      ms when is_integer(ms) and ms > 0 -> min(ms, @max_timeout_ms)
      _none -> @default_timeout_ms
    end
  end

  defp prepare_enabled(plugin_id, settings, path, ctx, step_id, body_seen?) do
    case PluginRegistry.fetch(plugin_id) do
      {:ok, module} ->
        prepare_in(module, settings, path, ctx, step_id, body_seen?)

      :error ->
        prepare_log(ctx.identity, :warning, fn ->
          "Pipeline #{inspect(ctx.identity[:pipeline_name])} (#{ctx.identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, plugin_id)} uses plugin #{inspect(plugin_id)}, which is not installed; " <>
            "it will not run"
        end)

        unavailable(plugin_id, step_id, nil, nil, [
          "plugin #{inspect(plugin_id)} is not installed"
        ])
    end
  end

  # A disabled step: its plugin is not looked up and its settings are not
  # loaded, so nothing about it is logged on a cache fill or a compile.
  defp disabled(plugin_id, step_id) do
    %{
      plugin: plugin_id,
      id: step_id,
      module: nil,
      feature: nil,
      opts: nil,
      error: nil,
      skipped: [],
      contexts: %{},
      needs: [],
      disabled: true
    }
  end

  @doc """
  Prepares one step of `module` with `settings` (as given: no direction is
  injected), with the step id `step_id`, at `position` (a path, or an
  index of the flow) of the pipeline `identity` names. Tests call it
  with a plugin the registry does not list. `opts`: `:policy` (`:fail`,
  the default, or `:continue`), `:timeout_ms`.

  `load/1` and `requirements/1` are the plugin's own code, run while a cache
  fills or a tenant compiles, so a raise, a throw or an exit there is logged
  and makes the step unavailable rather than taking the fill or the compile
  down with it.
  """
  @spec prepare_with(
          module(),
          map(),
          String.t() | non_neg_integer(),
          identity(),
          String.t() | nil,
          keyword()
        ) ::
          prepared_step()
  def prepare_with(module, settings, position, identity, step_id \\ nil, opts \\ []) do
    path = if is_integer(position), do: "before/#{position}", else: position
    section = path_section(path)
    direction = Map.get(settings, "direction")
    side = if direction == "response", do: :response, else: :request
    ctx = %{section: section, side: side, direction: direction, identity: identity}

    module
    |> prepare_loaded(settings, path, ctx, step_id, false)
    |> Map.merge(%{
      path: path,
      section: section,
      side: side,
      policy: Keyword.get(opts, :policy, :fail),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    })
  end

  defp path_section("on_error" <> _rest), do: :on_error
  defp path_section(_path), do: :flow

  defp prepare_in(module, settings, path, ctx, step_id, body_seen?) do
    settings =
      if directional?(module) and ctx.direction,
        do: Map.put(settings, "direction", ctx.direction),
        else: Map.delete(settings, "direction")

    prepare_loaded(module, settings, path, ctx, step_id, body_seen?)
  end

  defp directional?(module), do: Map.get(module.__plugin__(), :directional, false) == true

  defp prepare_loaded(module, settings, path, ctx, step_id, body_seen?) do
    meta = module.__plugin__()
    id = meta.id
    feature = meta.feature
    identity = ctx.identity

    try do
      case load(module, settings) do
        {:ok, opts, skipped} ->
          log_skipped(skipped, label(path, step_id, id), identity)
          exported = Enum.filter(@phases, &function_exported?(module, &1, 3))
          any_phase? = optional_flag(module, :any_phase?, opts)
          neutral? = not any_phase? and optional_flag(module, :neutral?, opts)
          follows? = not any_phase? and optional_flag(module, :follows?, opts)

          needs =
            module.requirements(opts)
            |> Enum.filter(&(&1 in exported))
            |> within_direction(ctx.direction)
            |> any_phase_needs(any_phase? or follows?, exported, ctx.direction, body_seen?)
            |> neutral_needs(neutral?, exported, ctx)

          # An any-phase step (Respond, Fail) may run in either phase of its
          # direction inside a catch or On error, and a phase-neutral one
          # there and in a called pipeline too; their contexts cover both.
          context_phases =
            if any_phase? or neutral?,
              do: Enum.uniq(needs ++ within_direction(exported, ctx.direction)),
              else: needs

          refs = var_refs(module, settings)

          %{
            plugin: id,
            id: step_id,
            module: module,
            feature: feature,
            opts: opts,
            error: nil,
            skipped: skipped,
            contexts:
              Map.new(
                context_phases,
                &{&1, context(identity, path, step_id, &1, {ctx.section, ctx.side})}
              ),
            needs: needs,
            exchange?: optional_flag(module, :exchange?, opts),
            keeps_request_body?: optional_flag(module, :keeps_request_body?, opts),
            any_phase?: any_phase?,
            neutral?: neutral?,
            # Placed in the body phase after the body step it reads, though
            # it reads no body itself (`holds_body?/2`).
            follows?: follows?,
            stoppable?: optional_flag(module, :stoppable?, opts),
            run_in_task?: optional_flag(module, :run_in_task?, opts),
            body_handles?: optional_flag(module, :body_handles?, opts),
            # `true`, or `{:holds, reason}`: whether the step can filter its
            # body as it passes (`plan_body/3`).
            streams?: AlterneraProxy.Plugin.streams(module, opts),
            # Whether the step reads the tenant's variables: a reference in
            # a setting that takes one, or a name only known at run time.
            tenant_vars?:
              not TenantVars.none?(refs) or optional_flag(module, :tenant_vars?, opts),
            # The parts of the exchange the step can leave a stamped secret
            # reference in, so the exchange says so without a scan
            # (`SecretParts`, `note_secret_parts/2`).
            secret_parts: SecretParts.of(id, settings, ctx.direction, refs),
            call?: id == "call",
            for_each?: id == "for_each"
          }
          |> with_saved_output(module, step_id, identity)

        {:error, messages} ->
          prepare_log(identity, :warning, fn ->
            "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
              "step #{label(path, step_id, id)} has settings its plugin refuses: #{inspect(messages)}"
          end)

          unavailable(id, step_id, module, feature, messages)
      end
    catch
      kind, reason ->
        message = caught_message(kind, reason, __STACKTRACE__)

        prepare_log(identity, :error, fn ->
          "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, id)} could not be prepared, it will not run: #{message}"
        end)

        unavailable(id, step_id, module, feature, [
          "the plugin could not prepare its settings: #{message}"
        ])
    end
  end

  # The phases a section's direction runs in. On error is prepared once per
  # direction, so every step is prepared for one.
  defp within_direction(phases, direction) when direction in ["request", "answer"],
    do: Enum.filter(phases, &(&1 in [:request, :request_body]))

  defp within_direction(phases, "response"),
    do: Enum.filter(phases, &(&1 in [:response, :response_body]))

  defp within_direction(phases, _direction), do: phases

  # An any-phase step answers or fails where the walk reaches it. After a
  # step that needs the body it runs in the body phase, so it sees what the
  # body steps before it did; otherwise in the head phase. A step that
  # follows (`follows?/1`: it reads a step output, reads no body, and writes
  # only variables or the response its Implementation makes) is placed the
  # same way, so it runs right after the body step before it and reads what
  # that step left. A head step that reads a body step's output and cannot
  # follow is refused when the pipeline is saved (`FlowCheck`).
  defp any_phase_needs(needs, false, _exported, _direction, _body_seen?), do: needs

  defp any_phase_needs(needs, true, exported, direction, body_seen?) do
    {head, body} = direction_phases(direction)

    cond do
      body in needs -> [body]
      body_seen? and body in exported -> [body]
      head in exported -> [head]
      true -> needs
    end
  end

  # A phase-neutral step (`Plugin.neutral?/1`: it reads no body and writes
  # only variables) runs in its head phase, as it always has, except inside
  # a choice that waits for the body, where the walk reaches it only in the
  # body phase: it runs there, after the body steps before the choice.
  defp neutral_needs(needs, false, _exported, _ctx), do: needs

  defp neutral_needs(needs, true, exported, %{waiting: true, direction: direction}) do
    {_head, body} = direction_phases(direction)
    if body in exported, do: [body], else: needs
  end

  defp neutral_needs(needs, true, _exported, _ctx), do: needs

  defp direction_phases("response"), do: {:response, :response_body}
  defp direction_phases(_request), do: {:request, :request_body}

  # A step that reaches outside (`side_effect?/0`) is marked so; in a
  # preview, unless it is the step being played, it carries the output the
  # pipeline saved for it (`Pipelines.SavedStepOutputs`), which its dry run then
  # writes.
  defp with_saved_output(step, module, step_id, identity) do
    if function_exported?(module, :side_effect?, 0) and module.side_effect?() == true do
      saved =
        case Map.get(identity, :step_outputs) do
          %{} = outputs when is_binary(step_id) and step_id != "" ->
            if played_step?(identity, step_id), do: nil, else: Map.get(outputs, step_id)

          _none ->
            nil
        end

      step
      |> Map.put(:side_effect?, true)
      |> then(&if(is_map(saved), do: Map.put(&1, :saved, saved), else: &1))
    else
      step
    end
  end

  # In a preview, a step that reaches outside and has no saved output
  # takes the output of the call it made on the recorded exchange, when the
  # preview found one (`Pipelines.ApiActions.recorded_outputs/4`): read from
  # the recording, nothing is sent. A called pipeline's steps find theirs
  # under its own id.
  #
  # A pipeline test run (spec 067) holds a list per step instead, one
  # output per call the step made, in order: each run of the step takes
  # the next (`call_ordinals`, kept with the runner's state across phases),
  # and a run with none left, or a step with no list at all, is
  # `{:missing, ordinal}`: the step fails `no_stub` rather than calling.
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
      %{} = entry -> {{:entry, entry}, frame}
      entries when is_list(entries) or test_run? -> next_output(entries, pipeline_id, step, frame)
      _none -> {:none, frame}
    end
  end

  defp recorded_output(_step, _context, frame), do: {:none, frame}

  # A test run's next output for the step, and the frame counting it.
  defp next_output(entries, pipeline_id, step, frame) do
    key = "#{pipeline_id}/#{step.id}"
    ordinals = Map.get(frame.ex, :call_ordinals) || %{}
    ordinal = Map.get(ordinals, key, 0)
    frame = %{frame | ex: Map.put(frame.ex, :call_ordinals, Map.put(ordinals, key, ordinal + 1))}

    case Enum.at(List.wrap(entries), ordinal) do
      %{} = entry -> {{:entry, entry}, frame}
      nil -> {{:missing, ordinal}, frame}
    end
  end

  defp with_recorded(step, {:entry, entry}), do: Map.put(step, :saved, entry)
  defp with_recorded(step, :none), do: step

  defp no_stub_error(step, frame, ordinal),
    do:
      step_error(
        step,
        frame,
        "no_stub",
        "the test has no answer for call #{ordinal + 1} of step #{Map.get(step, :id)}"
      )

  defp played_step?(identity, step_id),
    do: is_binary(step_id) and Map.get(identity, :run_step_id) == step_id

  # An optional plugin callback answering yes or no for the prepared
  # settings; false when the plugin does not define it.
  defp optional_flag(module, callback, opts) do
    function_exported?(module, callback, 1) and apply(module, callback, [opts]) == true
  end

  @doc """
  The tenant-variable references a step's stored `settings` hold in the
  settings its plugin says take them (`templates/1`), by kind.
  """
  @spec var_refs(module(), map()) :: TenantVars.refs() | :unknown
  def var_refs(module, settings) do
    if function_exported?(module, :templates, 1) do
      module.templates(settings) |> Enum.map(&elem(&1, 0)) |> TenantVars.refs_in()
    else
      %{plain: [], secret: []}
    end
  rescue
    # Unknown is not none: the step is given the variables, so a reference
    # in it still resolves (or fails) when it runs.
    error ->
      Logger.error(
        "Could not read the variable references of #{inspect(module)}'s settings: " <>
          "#{inspect(error.__struct__)}: #{Exception.message(error)}"
      )

      :unknown
  end

  # A module written against the contract before `load/1` existed (not
  # through `use AlterneraProxy.Plugin`) is loaded strictly.
  defp load(module, settings) do
    if function_exported?(module, :load, 1) do
      module.load(settings)
    else
      with {:ok, opts} <- module.init(settings), do: {:ok, opts, []}
    end
  end

  defp log_skipped([], _label, _identity), do: :ok

  defp log_skipped(skipped, label, identity) do
    Enum.each(skipped, fn entry ->
      prepare_log(identity, :warning, fn ->
        "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
          "step #{label} has a stored entry its plugin cannot use; " <>
          "it is skipped and the rest of the step runs: #{entry}"
      end)
    end)
  end

  # A pivotless flow's steps are prepared once more for each direction a
  # Call may run them in (`prepare/2`'s `call`); what those preparations
  # find was logged by the flow's own, or is only what a direction refuses
  # (a response target on the request side), which the step does not do
  # where it stands. They log nothing (`:quiet_prepare`).
  defp prepare_log(identity, level, message) do
    if Map.get(identity, :quiet_prepare) != true, do: Logger.log(level, message)
    :ok
  end

  # How a log line names a step: its path, its step id (or the plugin id
  # when it has none) and its plugin id: `flow/0 "transform-1" (transform)`.
  defp label(path, step_id, plugin_id) do
    "#{path} #{inspect(step_id || plugin_id)} (#{plugin_id})"
  end

  defp unavailable(id, step_id, module, feature, errors) do
    %{
      plugin: id,
      id: step_id,
      module: module,
      feature: feature,
      opts: nil,
      error: errors,
      skipped: [],
      contexts: %{},
      needs: []
    }
  end

  defp context(identity, path, step_id, phase, {section, side}) do
    context = %{
      tenant_id: Map.get(identity, :tenant_id),
      pipeline_id: Map.get(identity, :pipeline_id),
      pipeline_name: Map.get(identity, :pipeline_name),
      step: step_id || path,
      path: path,
      section: section,
      side: side,
      phase: phase
    }

    # A preview runs the steps on a recorded exchange (`Pipelines.Preview`):
    # a step with effects outside the exchange describes them instead, but
    # for the one step the preview plays, which runs for real.
    cond do
      Map.get(identity, :dry_run?) != true -> context
      played_step?(identity, step_id) -> Map.put(context, :play?, true)
      true -> Map.put(context, :dry_run?, true)
    end
  end

  # ── reading prepared pipelines ─────────────────────────────────────────

  @doc """
  Every prepared plugin step of a pipeline's flow (both sides and the
  catches of the Try around its pivot) and On error (both preparations),
  depth first. Containers are left out.
  """
  @spec steps(map()) :: [prepared_step()]
  def steps(pipeline) do
    on_error = Map.get(pipeline, :on_error)

    on_error_steps =
      case on_error do
        %{request: request, response: response} -> List.wrap(request) ++ List.wrap(response)
        list when is_list(list) -> list
        _none -> []
      end

    flow = prepared_flow(pipeline)
    catches = pivot_catches(pipeline) |> Enum.flat_map(&List.wrap(&1.steps))

    Node.steps_in(flow.request ++ flow.response ++ catches ++ on_error_steps)
  end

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
    case Enum.filter(section_steps(pipeline, phase), &asks_for?(&1, phase)) do
      [] ->
        nil

      steps ->
        holding =
          if phase == :request_body and keep_request_body?([pipeline]),
            do: "a response step reads the request body",
            else: Enum.find_value(steps, &holding_reason/1)

        if holding, do: %{holds: holding}, else: true
    end
  end

  defp holding_reason(step) do
    case Map.get(step, :streams?) || AlterneraProxy.Plugin.streams(step.module, step.opts) do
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
  def section_steps(pipeline, phase) do
    pipeline |> section_nodes(phase) |> Node.steps_in()
  end

  defp section_nodes(pipeline, phase) when phase in [:request, :request_body],
    do: prepared_flow(pipeline).request

  defp section_nodes(pipeline, phase) when phase in [:response, :response_body],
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
      error: nil,
      stop: nil,
      secrets: [],
      answered_at: nil,
      answered_own: false,
      building: nil,
      steps: %{},
      path_params: %{},
      context: %{},
      cascade: [],
      var_scopes: %{},
      var_owner: nil,
      test_run?: false,
      call_ordinals: %{},
      directives: %{}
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
          :pipeline_dry_run,
          :pipeline_recorded_outputs,
          :pipeline_called_drafts,
          :pipeline_store_scope,
          :pipeline_test_run,
          :pipeline_call_targets,
          :pipeline_trace_steps
        ]),
      # A dry run (the match tester's request): every step that reaches
      # outside says what it would do instead (`run_step_within/5`), in the
      # pipelines it calls too.
      dry_run?: Map.get(request, :pipeline_dry_run) == true,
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
      # A pipeline test run (spec 067): every step that reaches outside is
      # answered from the test's stubs, one per call in order
      # (`recorded_output/3`, `call_ordinals`), or fails `no_stub`; its
      # step failures log at debug (`failure_level/2`).
      test_run?: Map.get(request, :pipeline_test_run) == true,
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
      error: nil,
      stop: nil,
      # The parts the steps left a stamped secret reference in so far: the
      # request phase's ride its state; a Request step's call arrives with
      # its caller's (`ExchangeMetadata`, the door puts them on the request).
      # Both, since `[]` is truthy: neither may hide the other.
      secrets: Enum.uniq(Map.get(state, :secrets, []) ++ (Map.get(request, :secrets) || [])),
      answered_at: answered_at(Map.get(request, :pipeline_result)),
      answered_own: answered_own?(Map.get(request, :pipeline_result)),
      building: Map.get(state, :building),
      steps: Map.get(state, :steps, %{}),
      path_params: Map.get(state, :path_params, %{}),
      context: Map.get(state, :context, %{}),
      cascade: Map.get(state, :cascade, []),
      # Each pipeline's own variables (spec 063 S3): `vars` holds the
      # pipeline whose steps run (`var_owner`), `var_scopes` the others'
      # (`enter_vars/1`).
      var_scopes: Map.get(state, :var_scopes, %{}),
      var_owner: Map.get(state, :var_owner),
      # The directives set so far, across the pipelines: the forwarder reads
      # the merged ones when the pipelines are done, a step that acts while
      # they run reads these (`context.directives`).
      directives: Map.get(state, :directives, %{})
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

  @doc """
  The outcome that ended the exchange's steps, or nil: `%{status:
  :respond | :error, answer, error, pipeline_id, step_id, handled_by}` as
  the last phase left it in the exchange.
  """
  @spec stop(map() | nil) :: map() | nil
  defdelegate stop(exchange), to: PipelineHook

  @doc """
  Whether a step of the applied pipelines reads the request body in a
  response phase (`c:AlterneraProxy.Plugin.keeps_request_body?/1`), so the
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
  (`c:AlterneraProxy.Plugin.exchange?/1`).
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
  phase (`requirements/1`). A call step asks for every phase of its
  section's side (its callee is looked up when it runs).
  """
  @spec needs_phase?([pipeline()], :response | :request_body | :response_body) :: boolean()
  def needs_phase?(pipelines, phase) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(section_steps(pipeline, phase), &asks_for?(&1, phase)) or
        (phase == :response and response_cache?(pipeline))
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

  # The directives the last step to set them wins: what they describe is
  # the request as it leaves, which the last writer made.
  @last_wins_directive_keys [:authorization_renewal]

  @doc """
  Merges directives in order: the first to set a key wins, except the
  redaction lists, which are unioned, earlier entries first, without
  duplicates, and `authorization_renewal`, where the last wins.
  """
  @spec merge_directives([map()]) :: map()
  def merge_directives(list) when is_list(list),
    do: Enum.reduce(list, %{}, &merge_two_directives(&2, &1))

  # `earlier` wins every key but the union keys.
  defp merge_two_directives(earlier, later) do
    Map.merge(later, earlier, fn
      key, later_list, earlier_list when key in @union_directive_keys ->
        Enum.uniq(earlier_list ++ later_list)

      key, later_value, _earlier_value when key in @last_wins_directive_keys ->
        later_value

      _key, _later_value, earlier_value ->
        earlier_value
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
  @spec run_request(pipeline(), map()) :: Result.t()
  def run_request(pipeline, request) do
    exchange = exchange(request)
    request = Map.delete(request, :pipeline_state)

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
      message: request,
      directives: frame.directives,
      outcomes: Enum.reverse(frame.outcomes),
      exchange: %{
        frame.ex
        | request: Map.drop(request, [:pipeline_vars, :pipeline_state]),
          vars: frame_vars(frame)
      }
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
      written?: false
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
        [:steps, :path_params, :context, :cascade, :var_scopes, :call_ordinals, :directives],
        state,
        fn key, acc ->
          put_nonempty(acc, key, Map.get(frame.ex, key))
        end
      )

    state =
      if keep_var_owner?(frame.ex, request, state),
        do: Map.put(state, :var_owner, frame.ex.var_owner),
        else: state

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
  """
  @spec cascade_step(map(), map()) :: {map(), map(), boolean()}
  def cascade_step(pipeline, request) do
    request = request |> put_path_params(pipeline) |> put_cascade(pipeline)
    result = run_request(pipeline, request)
    applied = applied(pipeline, result)
    continue? = match?(%{kind: :continue}, pivot(pipeline)) and result.status == :cont
    {result.message, applied, continue?}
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

    * its steps failed: On error runs in the request phase
      (`handle_error/5`), innermost first and outward, and each handler's
      outcomes go to its pipeline;
    * its flow has no pivot: the response its steps made becomes the
      answer (`building_answer/2`), or the flow fails `no_response`, which
      On error handles; unless a step of its request side reads the
      request body, when the request body phase decides
      (`run_body/6`);
    * its pivot is Upstream and the request carries `no_upstream?` (the
      site has no upstream any more): the step fails `no_upstream`, logged.

  Returns the request (carrying `:pipeline_result` when the cascade
  answered or failed) and the applied pipelines.
  """
  @spec finish_cascade(map(), [map()]) :: {map(), [map()]}
  def finish_cascade(request, []), do: {request, []}

  def finish_cascade(request, applied) do
    last = List.last(applied)

    case Map.get(last, :result) do
      %{status: :error, error: error} ->
        fail_cascade(request, applied, error)

      %{status: :respond} = summary ->
        {Map.put(request, :pipeline_result, summary), applied}

      _cont ->
        finish_unanswered(request, applied, last)
    end
  end

  # The innermost pipeline's request side went on: its own Implementation
  # answers now unless a step of it reads the body; an Upstream on a site
  # that lost its upstream fails.
  defp finish_unanswered(request, applied, last) do
    cond do
      pivotless?(last) and not request_body_side?(last) ->
        case building_answer(exchange(request).building, last) do
          {:ok, summary} -> {Map.put(request, :pipeline_result, summary), applied}
          {:error, error} -> fail_cascade(request, applied, error)
        end

      match?(%{kind: :upstream}, pivot(last)) and Map.get(request, :no_upstream?) == true ->
        fail_cascade(request, applied, no_upstream_error(last))

      match?(%{kind: :upstream, cache: %{disabled: false}}, pivot(last)) ->
        look_up_response(request, applied, last)

      true ->
        {request, applied}
    end
  end

  defp fail_cascade(request, applied, error) do
    candidates = Enum.reverse(applied)
    exchange = exchange(request)
    handled = handle_error(candidates, error, :request, request, exchange)
    applied = record_handler(applied, handled)
    summary = with_fail_closed_type(handled.summary, request, request, nil)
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
  defp request_body_side?(pipeline),
    do: Enum.any?(section_steps(pipeline, :request_body), &asks_for?(&1, :request_body))

  @doc """
  The answer an Implementation of own steps made (`t:building/0`): `{:ok, stop}`
  with the status its steps wrote (200 when none), their headers and
  body; `{:error, error}` with `no_response` when they wrote nothing, or
  `invalid_result` when what they wrote is no answer (`check_answer/1`).
  """
  @spec building_answer(building() | nil, map()) :: {:ok, map()} | {:error, Error.t()}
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

  def building_answer(_none, pipeline) do
    no_response(pipeline)
  end

  defp header_value(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: header_text(value)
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
    |> run_phase(:response, exchange, fn frame -> Map.put(frame, :msg, response) end)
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
  the body is required (`body_required?/1`, Validate) runs with an empty
  body and `:unheld` in its context, and fails, so the error handling
  (its policy, a try, On error) decides what the client gets. A step that
  answers or fails wherever the walk reaches it (`any_phase?/1`: Respond,
  Fail) runs too: placed in the body phase because a body step comes before
  it, it would otherwise never run when there is no body to hold.

  `bodiless: true` with `unheld:` runs the phase for a message that has no
  body by the protocol (a 204, a 304, the response to a HEAD): only the
  any-phase steps run, since there is no body for a step that requires one
  to check.

  `refused: %{type:, message:, status:, pipelines: ids}` with `unheld:` runs
  the phase for a body the codec could not hold, in pipelines that refuse
  that (`over_limit` not `"bypass"`, `Streaming.BodyRewrite.unheld/5`): in
  each pipeline whose id is in `ids`, every step that holds the body
  (`holds_body?/2`) fails with that error (`body_too_large`, 413 or 502,
  for a size; `body_unavailable`, 502, for any other reason), so its
  policy, a try or On error decides what the client gets; the other steps,
  and every other pipeline, run as for `unheld:`.

  `cap: bytes` bounds the body each step leaves, as the hold bounds the
  body read: in a pipeline that refuses (`refuses_unheld?/1`) a step that
  leaves a larger body fails `body_too_large`.

  `body` is a binary or a `Plugin.Body` handle, and the result's `body`
  (and the request body kept for the response) comes back in the form
  given. A file-backed body is read in the step's own process, never in
  the caller's (`invoke/4`), and comes back as the same handle when no
  step changed it. A step whose plugin says `body_handles?/1` gets its
  body and its view's bodies as `Plugin.Body` handles, never read.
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
    exchange = fresh_phase(exchange)
    unheld = Keyword.get(opts, :unheld)
    bodiless? = Keyword.get(opts, :bodiless, false) == true
    refused = Keyword.get(opts, :refused)
    cap = Keyword.get(opts, :cap)

    result =
      run_phase(pipelines, phase, exchange, fn frame ->
        Map.merge(frame, %{
          body: Body.wrap(body),
          content_type: content_type,
          unheld: unheld,
          bodiless?: bodiless?,
          refused: refused,
          cap: cap
        })
      end)

    result = closing_fills(%{result | body: result.body |> client_body(phase) |> in_form(body)})

    exchange =
      if phase == :request_body and keep_request_body?(pipelines),
        do: %{result.exchange | request_body: result.body},
        else: result.exchange

    %{result | exchange: exchange}
  end

  # A response body goes to the client: a secret reference a step stamped
  # into it goes as the setting writes it, without the exchange's token
  # (`Pipelines.WireSecrets`); the codec sends this body and records it. A
  # body still in a file is one no step changed. A request body keeps its
  # stamps, which the upstream write resolves.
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
  defp fresh_phase(exchange), do: %{normalize_exchange(exchange) | stop: nil}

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
  stream (`AlterneraProxy.Plugin.streams/2`), and on the request side no
  response step may keep the request body (`keep_request_body?/1`).

  `{:stream, plan}` gives in `plan.filters` the steps' filters in walk
  order (`stream_start/1`, `stream_chunk/2`, `stream_finish/1`), in
  `plan.outcomes` their outcomes (`:streamed`, or `:skipped` for a step
  whose `stream_init/2` skipped; `stream_outcomes/2` adds what each filter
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

  defp plan_stream(pipelines, phase, exchange, content_type) do
    exchange = exchange |> fresh_phase() |> Map.put(:stream_plan, [])

    result =
      run_phase(pipelines, phase, exchange, fn frame ->
        Map.merge(frame, %{body: nil, content_type: content_type})
      end)

    {plan, exchange} = Map.pop(result.exchange, :stream_plan)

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
    filters
    |> Enum.reduce_while({[], <<>>}, fn filter, {done, input} ->
      case feed(filter, input) do
        {:error, _reason} = error ->
          {:halt, error}

        {mid, filter} ->
          out = IO.iodata_to_binary([filter.first, mid])

          filter = %{
            filter
            | first: [],
              bytes_out: filter.bytes_out + byte_size(out) - byte_size(mid)
          }

          {:cont, {[filter | done], out}}
      end
    end)
    |> then(fn
      {:error, _reason} = error -> error
      {done, out} -> {out, Enum.reverse(done)}
    end)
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
  def stream_chunk(filters, chunk) do
    filters
    |> Enum.reduce_while({[], chunk}, fn filter, {done, input} ->
      case feed(filter, input) do
        {:error, _reason} = error -> {:halt, error}
        {out, filter} -> {:cont, {[filter | done], out}}
      end
    end)
    |> then(fn
      {:error, _reason} = error -> error
      {done, out} -> {out, Enum.reverse(done)}
    end)
  end

  @doc """
  Finishes the filters: what goes out after the body (each filter's last
  piece, passed through the filters after it), and each filter's summary
  with the bytes it took and gave and `time_us`, the time spent in its
  plugin (`stream_init/2`, every `stream_chunk/2` and `stream_finish/1`;
  waiting for the body is not counted), and `reductions`, the same calls'
  reductions (`Plugin.Provisional.Reductions`), by its key (`stream_outcomes/2`).
  `{:error, failure}` when a filter cannot finish (a body that ended early).
  """
  @spec stream_finish([stream_filter()]) ::
          {binary(), %{term() => map()}} | {:error, stream_failure()}
  def stream_finish(filters) do
    filters
    |> Enum.reduce_while({[], <<>>}, fn filter, {summaries, input} ->
      with {mid, filter} <- feed(filter, input),
           {:ok, last, summary, finish} <- finish_filter(filter) do
        last = filter |> client_piece(last) |> IO.iodata_to_binary()

        summary =
          Map.merge(summary, %{
            bytes_in: filter.bytes_in,
            bytes_out: filter.bytes_out + byte_size(last),
            time_us: filter.time_us + finish.us,
            reductions: filter.reductions + finish.reductions
          })

        {:cont, {[{filter.key, summary} | summaries], mid <> last}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(fn
      {:error, _reason} = error -> error
      {summaries, out} -> {out, Map.new(summaries)}
    end)
  end

  @doc "The outcomes of `plan_body/4` with each streamed step's summary from `stream_finish/1`."
  @spec stream_outcomes(term(), %{term() => map()}) :: term()
  def stream_outcomes(outcomes, summaries) when is_list(outcomes),
    do: Enum.map(outcomes, &stream_outcomes(&1, summaries))

  # A streamed step's time and reductions are its filter's (`stream_init/2`,
  # every chunk and `stream_finish/1`), which replace what it took to plan.
  # The reductions go on the outcome, not into the plugin's summary.
  def stream_outcomes(%{stream_key: key} = outcome, summaries) do
    summary = Map.get(summaries, key, %{})

    outcome
    |> Map.delete(:stream_key)
    |> Map.update!(:summary, &Map.merge(&1, Map.delete(summary, :reductions)))
    |> put_time(Map.get(summary, :time_us))
    |> put_reductions(Map.get(summary, :reductions))
  end

  def stream_outcomes(%{steps: steps} = outcome, summaries) when is_list(steps),
    do: %{outcome | steps: stream_outcomes(steps, summaries)}

  def stream_outcomes(outcome, _summaries), do: outcome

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
        Reductions.measure(fn -> filter.module.stream_chunk(input, filter.state) end)
      end)

    case result do
      {:ok, out, state} ->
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

      {:error, type, message} ->
        {:error, stream_failure(filter, type, message)}
    end
  end

  defp finish_filter(filter) do
    {us, {reductions, result}} =
      :timer.tc(fn -> Reductions.measure(fn -> filter.module.stream_finish(filter.state) end) end)

    case result do
      {:ok, last, summary} -> {:ok, last, summary, %{us: us, reductions: reductions}}
      {:error, type, message} -> {:error, stream_failure(filter, type, message)}
    end
  end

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

        {pipeline, index}, {acc, false} ->
          frame =
            pipeline
            |> new_frame(phase, :flow, acc.ex)
            |> Map.merge(%{msg: acc.msg, body: acc.body, content_type: acc.content_type})
            |> Map.merge(Map.take(acc, [:unheld, :bodiless?, :refused, :cap]))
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
      message: acc.msg,
      body: acc.body,
      content_type: acc.content_type,
      outcomes: acc.per,
      exchange: acc.ex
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
            answered_own: answered_own?(summary)
        }

        stop(%{result | exchange: exchange}, summary)

      :error ->
        candidates = pipelines |> Enum.take(acc.failing + 1) |> Enum.reverse()

        body_opts =
          acc
          |> Map.take([:unheld, :bodiless?, :refused, :cap])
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
            exchange = %{result.exchange | answered_at: summary.handled_by, answered_own: false}
            stop(%{result | exchange: exchange}, summary)

          summary ->
            {request, failing} = phase_heads(phase, acc.msg, acc.ex)
            summary = with_fail_closed_type(summary, request, failing, acc.content_type)
            stop(%{result | error: acc.value}, summary)
        end
    end
  end

  # The end of the request side when its innermost pipeline has no pivot
  # and a step of it read the body: the response its steps made answers,
  # or the flow fails `no_response` (`finish_cascade/2` decides it on the
  # head otherwise).
  defp request_body_tail(%{status: :cont} = acc, pipelines) do
    last = List.last(pipelines)

    if last && pivotless?(last) do
      index = length(pipelines) - 1

      case building_answer(acc.ex.building, last) do
        {:ok, summary} ->
          %{acc | status: :respond, value: summary.answer, failing: index}
          |> Map.put(:summary, summary)

        {:error, error} ->
          %{acc | status: :error, value: error, failing: index}
      end
    else
      acc
    end
  end

  defp request_body_tail(acc, _pipelines), do: acc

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
      opts: Map.take(start, [:unheld, :bodiless?, :refused, :cap]),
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

    result = %Result{
      status: st.status,
      message: st.msg,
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
    do: %{status: answer.status, headers: Map.new(answer.headers), body: <<>>}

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
  defp walk_side(pipeline, st) do
    pipeline
    |> new_frame(st.phase, :flow, st.ex)
    |> Map.merge(%{msg: st.msg, body: st.body, content_type: st.content_type})
    |> Map.merge(st.opts)
    |> enter_vars()
    |> then(&walk(section_nodes(pipeline, st.phase), &1))
  end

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

        add_outcomes(st, index, [
          %{
            id: pivot.id,
            path: pivot.path,
            section: :flow,
            side: :response,
            phase: :response,
            plugin: Atom.to_string(pivot.kind),
            outcome: :applied,
            summary: %{status: Map.get(st.msg || %{}, :status)},
            error: nil,
            outputs: outputs
          }
        ])

      nil ->
        st
    end
  end

  defp record_pivot(st, _pipeline, _index), do: st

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
  The answer an exchange that fails closed on `error` sends
  (`Pipelines.ErrorAnswer`): at the `pipeline_error_detail` of the
  request's tenant, naming the request's id (the exchange's record id),
  in `content_type` (`fail_closed_type/3`). Every error stop carries it
  as `fail_closed_answer`.
  """
  @spec fail_closed_answer(Error.t(), map() | nil, String.t()) :: LocalAnswer.answer()
  def fail_closed_answer(%Error{} = error, request, content_type) do
    request = request || %{}
    level = Settings.get_pipeline_error_detail(Map.get(request, :tenant_id))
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
      own: own_answer?(answering)
    }
  end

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
  (`run_body/6`'s `unheld:`, `bodiless:`, `refused:` and `cap:`, as
  `:unheld`, `:bodiless?`, `:refused` and `:cap`): a handler's body steps
  are skipped, run or refused as the flow's are, and whether a handler
  refuses is its own pipeline's `over_limit` (`refuses_unheld?/1`). A
  refused step fails the handler, so its error goes on outward.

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
        | error: with_answer(error, request, failing, failing_type)
      })
      |> Map.merge(%{handler?: true, budget_key: budget_key})
      |> Map.merge(handler_body_opts(handler, body_opts))
      |> put_current(phase, current)
      |> enter_vars()

    {status, value, frame} = walk(on_error_nodes(handler, direction), frame)
    outcomes = Enum.reverse(frame.outcomes)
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
    exchange = Map.put(normalize_exchange(exchange), :response, response)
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
        trace = %{phase: frame.phase, before: before, after: after_view}

        put_result_frame(result, %{
          after_frame
          | outcomes: [Map.put(latest, :trace, trace) | rest]
        })

      _none ->
        result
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
  # it or entering a branch; a catch decides at once, in its one phase.
  defp visit_choice(%{waits?: true} = _node, %{handler?: false} = frame)
       when frame.phase in [:request, :response],
       do: {:cont, frame}

  defp visit_choice(node, frame) do
    # `fresh_scope/2` clears a call's decisions by this key's shape.
    key = {frame.scope, node.id || node.path}

    {branch, frame} =
      case Map.fetch(frame.ex.decisions, key) do
        {:ok, branch} ->
          {branch, frame}

        :error ->
          branch = decide(node, frame)
          frame = %{frame | ex: %{frame.ex | decisions: Map.put(frame.ex.decisions, key, branch)}}
          {branch, record_container(frame, node, :branched, %{branch: branch_label(branch)})}
      end

    list =
      case branch do
        index when is_integer(index) -> node.branches |> Enum.at(index) |> Map.get(:steps, [])
        :otherwise -> node.otherwise
        nil -> []
      end

    list |> walk_nodes(frame) |> walk_result()
  end

  defp branch_label(index) when is_integer(index), do: index
  defp branch_label(:otherwise), do: "otherwise"
  defp branch_label(nil), do: nil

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

        case walk_nodes(handler.steps, handling) do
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
    end
  end

  defp restore(frame, {error, handler?}),
    do: %{frame | ex: %{frame.ex | error: error}, handler?: handler?}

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

  defp visit_cache(%{waits?: true} = _node, %{handler?: false} = frame)
       when frame.phase in [:request, :response],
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
      case CacheKey.resolve(node.key, key_data(node, frame, tenant)) do
        :unresolved ->
          Store.count_bypass(store_tenant, ref)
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
    dry_run? =
      store_dry_run?(
        frame.ex,
        Map.get(frame.ex, :dry_run?) == true or Map.get(node, :dry_run?) == true
      )

    if node.skip_lookup_when != [] and
         Matcher.node_matches?(node.skip_lookup_when, subject(frame)) do
      Store.count_bypass(target.tenant, target.ref)
      fill = new_fill(target, nil, "bypass", "skip_lookup")

      if dry_run?,
        do: dry_bypass(node, frame, target),
        else: cache_decided(node, frame, {:fill, fill}, target)
    else
      case Store.lookup(target.tenant, target.ref, target.entry_key) do
        {:ok, %{kind: :cache} = entry} ->
          cache_decided(node, frame, {:hit, entry}, target)

        _miss when dry_run? ->
          dry_bypass(node, frame, target)

        _miss ->
          join_flight(node, frame, target)
      end
    end
  end

  # A dry run (a preview, the match tester) reads real entries, but never
  # writes one nor leads a flight others would wait on (FR-047).
  defp dry_bypass(node, frame, target),
    do:
      cache_decided(node, frame, {:bypass, "dry_run"}, Map.put(target, :skipped_write, "dry_run"))

  defp join_flight(node, frame, target) do
    flight_key = {target.tenant, target.ref, target.entry_key}
    leader = {self(), exchange_id(frame) || make_ref()}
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

    key = shown_key(target)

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
  defp shown_key(%{key: nil}), do: nil

  defp shown_key(%{tenant: tenant, ref: {:named, _name} = ref, key: key}),
    do: if(StoreLimits.secret?(tenant, ref), do: "[secret]", else: key)

  defp shown_key(%{key: key}), do: key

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
        if(String.contains?(node.key, "{{"),
          do: TenantVars.scope(tenant, TenantVars.environment(frame.pipeline))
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
    cache_outcome(frame, node, "bypass", %{key: shown_key(fill), reason: reason})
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
    ref = response_cache_ref(cache, last)
    decision_key = {pipeline_id(last) || "", {:cache, cache.id}}

    {decision, info} = response_decision(cache, request, ex, last, tenant, ref)

    outcome = response_cache_outcome(cache, decision, info)
    applied = List.update_at(applied, -1, &put_cache_outcome(&1, outcome))

    case decision do
      {:hit, entry} ->
        summary = %{
          status: :respond,
          answer: hit_answer(entry, cache),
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

  defp response_cache_ref(%{store: store}, _pipeline) when is_binary(store) and store != "",
    do: {:named, store}

  defp response_cache_ref(cache, pipeline) do
    case pipeline_id(pipeline) do
      id when is_binary(id) -> {:private, id, cache.version, cache.id}
      _none -> nil
    end
  end

  defp response_decision(cache, request, ex, last, tenant, ref) do
    method = request |> Map.get(:method, "GET") |> to_string() |> String.upcase()
    headers = Map.get(request, :headers) || %{}

    cond do
      is_nil(tenant) or is_nil(ref) ->
        {{:bypass, "unavailable"}, %{}}

      method not in ["GET", "HEAD"] ->
        {{:bypass, "method"}, %{}}

      not cache.response.cache_authorized and
          HeaderUtils.get_header_case_insensitive(headers, "authorization") != nil ->
        {{:bypass, "authorization"}, %{}}

      true ->
        case response_key(cache, request, ex, last, tenant) do
          :unresolved ->
            Store.count_bypass(store_tenant(ex, tenant), ref)
            {{:bypass, "key_unresolved"}, %{}}

          {:ok, key} ->
            look_up_response_key(cache, request, ex, %{
              tenant: store_tenant(ex, tenant),
              ref: ref,
              key: key,
              entry_key: CacheKey.entry_key(ref, cache.id, key)
            })
        end
    end
  end

  # The key, with the request's `Accept-Encoding` after it (A4): a body
  # kept compressed never reaches a client that did not ask for it. A
  # line break, which no header value holds, keeps the two apart; a Store
  # step's invalidate removes every variant by the part before it
  # (`Plugins.Store`).
  defp response_key(cache, request, ex, last, tenant) do
    data = %{
      request: Map.drop(request, [:pipeline_vars, :pipeline_state, :pipeline_result]),
      vars: Map.get(request, :pipeline_vars) || %{},
      steps: Map.get(ex.steps || %{}, top_scope_key(last), %{}),
      input: nil,
      path_params: Map.get(request, :path_params) || %{},
      body: nil,
      tenant_vars:
        if(String.contains?(cache.key, "{{"),
          do: TenantVars.scope(tenant, TenantVars.environment(last))
        )
    }

    encodings = accept_encoding(Map.get(request, :headers) || %{})
    CacheKey.resolve(cache.key <> "\n${accept_encoding}", data, %{"accept_encoding" => encodings})
  end

  # The codings a client accepts, in a stable form: lower case, each with
  # its parameters, sorted.
  defp accept_encoding(headers) do
    case HeaderUtils.get_header_case_insensitive(headers, "accept-encoding") do
      nil ->
        ""

      value ->
        value
        |> String.downcase()
        |> String.split(",")
        |> Enum.map(&String.replace(&1, ~r/\s+/, ""))
        |> Enum.reject(&(&1 == ""))
        |> Enum.sort()
        |> Enum.join(",")
    end
  end

  # A HEAD may be answered from an entry, never fill one: its response has
  # no body, and under a key without `${method}` a GET would get that
  # empty body (FR-033).
  defp look_up_response_key(cache, request, ex, target) do
    # A dry run looks up only; a HEAD is answered from an entry but never
    # fills one (`:dry_run` and `:head` stand for what a miss may not do).
    limit =
      cond do
        store_dry_run?(ex, Map.get(ex, :dry_run?) == true or cache.dry_run?) -> :dry_run
        request |> Map.get(:method, "GET") |> to_string() |> String.upcase() == "HEAD" -> :head
        true -> nil
      end

    if skip_lookup?(cache, request) do
      Store.count_bypass(target.tenant, target.ref)
      no_lookup(limit, cache, target)
    else
      with {:ok, %{kind: :response} = entry} <-
             Store.lookup(target.tenant, target.ref, target.entry_key),
           {:ok, entry} <- ResponseFill.pin(entry, target.tenant) do
        {{:hit, entry}, target}
      else
        _miss_or_gone -> response_miss(limit, cache, request, target)
      end
    end
  end

  defp skip_lookup?(%{skip_lookup_when: []}, _request), do: false

  defp skip_lookup?(cache, request) do
    subject = %{
      request: request,
      response: nil,
      vars: Map.get(request, :pipeline_vars) || %{},
      steps: %{},
      input: nil,
      error: nil
    }

    Matcher.node_matches?(cache.skip_lookup_when, subject)
  end

  # `skip_lookup_when` held: the response is fetched again and kept.
  defp no_lookup(:dry_run, _cache, target),
    do: {{:bypass, "dry_run"}, Map.put(target, :skipped_write, "dry_run")}

  defp no_lookup(:head, _cache, target), do: {{:bypass, "head"}, target}

  defp no_lookup(nil, cache, target),
    do: {{:response_fill, response_fill(cache, target, nil, "skip_lookup")}, target}

  defp response_miss(:dry_run, _cache, _request, target),
    do: {{:bypass, "dry_run"}, Map.put(target, :skipped_write, "dry_run")}

  defp response_miss(:head, _cache, _request, target) do
    Store.count_bypass(target.tenant, target.ref)
    {{:bypass, "head"}, target}
  end

  defp response_miss(nil, cache, request, target),
    do: join_response_flight(cache, request, target)

  defp join_response_flight(cache, request, target) do
    flight_key = {target.tenant, target.ref, target.entry_key}
    leader = {self(), Map.get(request, :id) || make_ref()}
    wait_ms = cache.wait_ms || Store.settings(target.tenant).cache_wait_ms
    wait_ms = Flight.wait_ms(wait_ms, nil)

    case Flight.join(flight_key, leader, wait_ms, lead_ms: max(wait_ms, @default_deadline_ms * 6)) do
      :lead ->
        {{:response_fill, response_fill(cache, target, {flight_key, leader}, nil)}, target}

      {:hit, entry} ->
        case ResponseFill.pin(entry, target.tenant) do
          {:ok, entry} ->
            {{:hit, entry}, target}

          :gone ->
            Store.count_bypass(target.tenant, target.ref)
            {{:bypass, "aborted"}, target}
        end

      :go ->
        Store.count_bypass(target.tenant, target.ref)
        {{:bypass, "aborted"}, target}

      :wait_timeout ->
        Store.count_bypass(target.tenant, target.ref)
        {{:bypass, "wait_timeout"}, target}
    end
  end

  defp response_fill(cache, target, flight, reason),
    do: %{
      tenant: target.tenant,
      ref: target.ref,
      key: target.key,
      entry_key: target.entry_key,
      flight: flight,
      reason: reason,
      ttl: cache.ttl,
      limits: cache.limits,
      cache_id: cache.id,
      active?: false
    }

  defp response_cache_outcome(cache, decision, info) do
    {status, reason, age} =
      case decision do
        {:hit, entry} ->
          {"hit", nil, Map.get(entry, :age_s, 0)}

        {:response_fill, %{reason: reason}} ->
          {if(reason, do: "bypass", else: "miss"), reason, nil}

        {:bypass, reason} ->
          {"bypass", reason, nil}
      end

    cache_info =
      %{status: status, key: shown_key(Map.put_new(info, :key, nil)), age_s: age, reason: reason}
      |> Map.merge(Map.take(info, [:skipped_write]))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    %{
      id: cache.id,
      path: cache.path,
      section: :flow,
      side: :request,
      phase: :request,
      plugin: nil,
      type: :cache,
      outcome: cache_status(status),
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

  # A stored response as an answer: its status, its headers as they came
  # (their case kept), its body (a binary, or the file `ResponseFill.pin/2`
  # linked for this hit, which the door streams and releases) and its
  # trailers, with `Age` (FR-032) and, when the container asks,
  # `X-Cache-Status`.
  defp hit_answer(%{value: value} = entry, cache) do
    headers = Enum.map(Map.get(value, "headers", []), fn [name, header] -> {name, header} end)
    age = [{"Age", Integer.to_string(Map.get(entry, :age_s, 0))}]
    # Lower case, as the miss and bypass go out: a header a pipeline adds
    # to the upstream's head goes out under its lower-case name
    # (`Streaming.ResponsePipelineTransforms`).
    status_header = if cache.response.status_header, do: [{"x-cache-status", "hit"}], else: []

    %{
      status: Map.fetch!(value, "status"),
      headers: drop_headers(headers, ["age", "x-cache-status"]) ++ age ++ status_header,
      body: Map.get(value, "body", <<>>),
      trailers:
        Enum.map(Map.get(value, "trailers", []), fn [name, trailer] -> {name, trailer} end),
      content_type: nil
    }
  end

  defp drop_headers(headers, names),
    do: Enum.reject(headers, fn {name, _value} -> String.downcase(to_string(name)) in names end)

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

    case response_refusal(cache, response, st) do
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

  defp response_refusal(cache, response, st) do
    headers = Map.get(response, :headers) || %{}

    response_rule_refusal(cache, Map.get(response, :status), headers) ||
      store_when_refusal(cache, response, st)
  end

  defp store_when_refusal(%{store_when: nil}, _response, _st), do: nil

  defp store_when_refusal(cache, response, st) do
    subject = %{
      request: st.ex.request,
      response: response,
      vars: st.ex.vars,
      steps: %{},
      input: nil,
      error: nil
    }

    unless Matcher.node_matches?(cache.store_when, subject), do: "store_when_false"
  end

  defp response_rule_refusal(cache, status, headers) do
    type = HeaderUtils.get_header_case_insensitive(headers, "content-type") || ""

    cond do
      status == 206 ->
        "partial_content"

      status not in cache.response.statuses ->
        "status"

      String.starts_with?(String.downcase(type), "text/event-stream") ->
        "event_stream"

      not cache.response.allow_set_cookie and
          HeaderUtils.get_header_case_insensitive(headers, "set-cookie") != nil ->
        "set_cookie"

      true ->
        nil
    end
  end

  defp put_st_decision(st, key, decision),
    do: %{st | ex: %{st.ex | decisions: Map.put(st.ex.decisions, key, decision)}}

  defp put_cache_status(st, %{response: %{status_header: true}}, status),
    do: put_status_header(st, status)

  defp put_cache_status(st, _cache, _status), do: st

  # Named as a hit's (`hit_answer/2`): one spelling whatever the status.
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
    for {_key, {:response_fill, %{active?: true} = fill}} <- decisions, do: fill
  end

  def response_fills(_exchange), do: []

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
  def abandon_response_fills(%{decisions: decisions}) when is_map(decisions) do
    for {_key, {:response_fill, %{flight: {flight_key, leader}}}} <- decisions,
        do: Flight.abandon(flight_key, leader)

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

  defp visit_step(%{error: [_ | _] = errors} = step, frame) do
    frame =
      if head_phase?(frame),
        do: record(frame, outcome(step, frame, :unavailable, %{}, Enum.join(errors, "; "))),
        else: frame

    {:cont, frame}
  end

  defp visit_step(step, frame) do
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
        if licensed?(step),
          do: run_step(step, context, frame),
          else: {:cont, record(frame, outcome(step, frame, :unlicensed, %{}, nil))}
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
      Map.get(frame, :iteration?) == true and phase_free?(step) ->
        step_context(step, phase, frame)

      # A called pipeline's phase-neutral step runs in the first phase its
      # Call step runs in for the exchange (`run_callee/4`), once.
      Map.get(frame, :call_entry?) == true and Map.get(step, :neutral?) == true and
          is_map_key(Map.get(step, :contexts, %{}), phase) ->
        step_context(step, phase, frame)

      true ->
        nil
    end
  end

  # A step that runs in whichever phase of its side a catch or On error
  # handles the error in: one that answers or fails (Respond, Fail) and one
  # that reads no body and writes only variables (`Plugin.neutral?/1`).
  defp phase_free?(step),
    do: Map.get(step, :any_phase?) == true or Map.get(step, :neutral?) == true

  defp step_needs(%{needs: needs}), do: needs

  defp step_needs(%{module: module, opts: opts}) when is_atom(module) and not is_nil(module),
    do: Enum.filter(module.requirements(opts), &function_exported?(module, &1, 3))

  defp step_needs(_step), do: []

  defp step_context(step, phase, frame) do
    case Map.get(step, :contexts) do
      %{^phase => context} ->
        context

      _ ->
        if function_exported?(step.module, phase, 3) do
          context(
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

    if budget_us <= 0 do
      error =
        step_error(step, frame, "deadline", "the pipeline's deadline was spent before this step")

      fail_step(step, frame, error)
    else
      run_step_within(step, context, frame, timeout_ms, budget_us)
    end
  end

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

  defp run_step_ready(step, context, frame, timeout_ms, time_left_ms, dry_run?) do
    context =
      context
      |> Map.merge(%{
        time_left_ms: time_left_ms,
        call_depth: Map.get(frame.ex, :call_depth, 0),
        body_max_bytes: Map.get(frame.pipeline, :body_max_bytes),
        error: frame.ex.error,
        call_pipeline: call_handler(step, frame),
        provisional?: provisional?(frame),
        dry_run?: dry_run?
      })
      |> with_store_scope(frame.ex)
      |> with_tenant_vars(step, frame)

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

    reductions = Reductions.now()
    started = System.monotonic_time(:microsecond)
    {outcome, called} = step |> call_step(context, frame) |> pop_called()
    elapsed_us = System.monotonic_time(:microsecond) - started
    reductions = Reductions.now() - reductions

    # A call step's callee charged its own steps to the same budget, and
    # so did the pipelines a script called (`pipeline.call`). Their
    # reductions are their steps' too.
    {charged_us, own_reductions} =
      if Map.get(step, :call?) == true or Map.get(step, :for_each?) == true,
        do: {0, 0},
        else: {elapsed_us - called.us, max(reductions - called.reductions, 0)}

    frame = charge(frame, charged_us)
    spent = %{us: charged_us, reductions: own_reductions}

    outcome
    |> charge_outcome(spent)
    |> overrun(step, frame, elapsed_us, timeout_ms, time_left_ms)
    |> settle(step, frame, time_left_ms < timeout_ms, spent)
  end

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

  defp put_spent(out, %{us: us, reductions: reductions}),
    do: out |> Map.put(:time_us, us) |> Map.put(:reductions, reductions)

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

  defp settle({:failed, %Error{type: "timeout"} = error, _frame}, step, frame, true, spent),
    do: fail_step(step, frame, %{error | type: "deadline"}, spent)

  defp settle({:failed, error, _frame}, step, frame, _budget_bound?, spent),
    do: fail_step(step, frame, error, spent)

  # A failed step is logged, emitted and recorded; under `continue` the walk
  # goes on with the frame as it was before the step. `spent` is the time it
  # ran and its reductions, nil for a step that never started (the deadline
  # was spent).
  defp fail_step(step, frame, %Error{} = error, spent \\ nil) do
    log_failure(step, frame, error)

    # The time a failed step waited on its calls stays outbound time
    # (`StepOutcomes.outbound_time/1`).
    summary = if error.outbound_us, do: %{outbound_us: error.outbound_us}, else: %{}

    out =
      step
      |> outcome(frame, :failed, summary, error.message)
      |> Map.put(:error_type, error.type)
      |> then(&if(spent, do: put_spent(&1, spent), else: &1))

    frame = record(frame, out)

    if Map.get(step, :policy, :fail) == :continue,
      do: {:cont, frame},
      else: {:error, error, frame}
  end

  defp step_error(step, frame, type, message, status \\ nil) do
    Error.new(type, message,
      step_id: Map.get(step, :id),
      pipeline_id: pipeline_id(frame.pipeline),
      status: status,
      step: failed_step(step, frame)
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

  defp call_step(%{call?: true} = step, context, frame), do: call_pipeline(step, context, frame)
  defp call_step(%{for_each?: true} = step, context, frame), do: for_each(step, context, frame)

  defp call_step(step, context, frame) when frame.phase in [:request, :response],
    do: call_head(step, context, frame)

  defp call_step(step, context, frame), do: call_body(step, context, frame)

  # ── head phases ────────────────────────────────────────────────────────

  # A step that waits on I/O (`run_in_task?/1`, the Request step) runs in a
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
  # process never holds a spooled body. A step whose plugin says
  # `body_handles?/1` (the Request step) gets them as handles, unread: it
  # reads what it needs itself (`Plugin.Location.read/2`).
  defp invoke(step, phase, args, context) do
    heap = heap_limit_words(step, phase, args)

    if Map.get(step, :run_in_task?) == true or heap != nil or holds_file?(args),
      do: invoke_in_task(step, phase, args, context, heap),
      else: run_materialized(step, phase, args)
  end

  # The plugin's call on its arguments read into binaries. A body step that
  # returns the very body it was given hands back the handle it came as, so
  # a spooled body no step changed is never copied back.
  defp run_materialized(%{body_handles?: true} = step, phase, [body | rest])
       when phase in [:request_body, :response_body],
       do: apply_plugin(step.module, phase, [Body.wrap(body) | rest])

  defp run_materialized(%{body_handles?: true} = step, phase, args),
    do: apply_plugin(step.module, phase, args)

  defp run_materialized(step, phase, [body | rest])
       when phase in [:request_body, :response_body] do
    read = materialize(body)

    step.module
    |> apply_plugin(phase, [read | Enum.map(rest, &materialize_context(&1, body, read))])
    |> same_body(read, body)
  end

  defp run_materialized(step, phase, args),
    do: apply_plugin(step.module, phase, Enum.map(args, &materialize_context(&1, nil, nil)))

  defp materialize(body) when is_tuple(body), do: Body.read(body)
  defp materialize(body), do: body

  defp materialize_context(%{view: %{} = view} = context, body, read),
    do: %{context | view: materialize_view(view, body, read)}

  defp materialize_context(other, _body, _read), do: other

  # The view's bodies read too; the step's own body, which the view carries
  # as well, only once.
  defp materialize_view(view, body \\ nil, read \\ nil) do
    Enum.reduce([:request_body, :response_body], view, fn key, view ->
      case Map.get(view, key) do
        ^body when is_tuple(body) -> Map.put(view, key, read)
        held when is_tuple(held) -> Map.put(view, key, Body.read(held))
        _ -> view
      end
    end)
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

    task =
      Task.Supervisor.async_nolink(AlterneraProxy.TaskSupervisor, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        if heap, do: limit_heap(heap)
        outcome = run_caught(step, phase, args)
        # The step's reductions were spent here, and a Script's sandbox
        # reported its own to this process, not to the one measuring.
        {Reductions.now(), outcome}
      end)

    case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
      {:ok, {reductions, {:raised, kind, reason, stacktrace}}} ->
        # Raised, thrown or exited in the task: re-raised here, so the
        # caller reports it as it reports an inline step's.
        Reductions.add_elsewhere(reductions)
        :erlang.raise(kind, reason, stacktrace)

      {:ok, {reductions, {:returned, result}}} ->
        Reductions.add_elsewhere(reductions)
        result

      {:exit, :killed} when heap != nil ->
        mib = div(heap * :erlang.system_info(:wordsize), 1_048_576)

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

  defp run_caught(step, phase, args) do
    {:returned, run_materialized(step, phase, args)}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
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

  defp heap_limit_words(%{plugin: "script"}, _phase, _args), do: nil

  # Sized from every body the step will hold: its own and, for a response
  # step that reads the exchange, the request body kept for the response.
  defp heap_limit_words(_step, phase, [body | rest])
       when phase in [:request_body, :response_body] and Body.is_body(body) do
    size = Body.size(Body.wrap(body)) + kept_request_bytes(phase, rest)

    if size > BodyStorage.inline_threshold(),
      do: StepHeap.max_words(size),
      else: nil
  end

  defp heap_limit_words(_step, _phase, _args), do: nil

  defp kept_request_bytes(:response_body, [_opts, %{view: %{request_body: body}}])
       when Body.is_body(body),
       do: Body.size(Body.wrap(body))

  defp kept_request_bytes(_phase, _rest), do: 0

  @doc """
  Calls a plugin's phase callback. A tenant-variable reference that does
  not resolve (`Plugin.UnresolvedVariableError`, raised wherever the plugin
  resolves it) is the step's failure of type `unresolved_variable`, not a
  crash. Every step call goes through it, inline or in a task.
  """
  @spec apply_plugin(module(), atom(), list()) :: term()
  def apply_plugin(module, phase, args) do
    apply(module, phase, args)
  rescue
    error in UnresolvedVariableError -> {:error, UnresolvedVariableError.type(), error.message}
  end

  # ── steps that reach outside, in a preview ─────────────────────────────

  # The step a preview plays ran for real: its summary carries `played`,
  # what the preview saves (`Pipelines.SavedStepOutputs.entry/2`), and the
  # plugin's `record` leaves the extras. A dry-run step with a saved output
  # writes the saved writes, and its summary carries `saved_output`, what
  # the preview shows of it, stale when the call it resolves now differs.
  defp outside(result, %{side_effect?: true} = step, %{play?: true}),
    do: played(result, step)

  defp outside(
         result,
         %{side_effect?: true, saved: %{} = entry} = step,
         %{dry_run?: true} = context
       ),
       do: with_saved(result, entry, step, Map.get(context, :tenant_id))

  defp outside(result, _step, _context), do: result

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

  defp with_saved(result, _entry, _step, _tenant_id), do: result

  # A saved output replays into the step's current To rows (FR-073): from
  # the response its call got (`record`), as the rows now say, so a row
  # changed since the call writes where it now points. A record whose body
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
         %{plugin: "request", opts: %{targets: rows}}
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
    context = with_view(context, step, fn -> head_view(frame, message) end)

    result =
      step
      |> invoke(frame.phase, [message, step.opts, context], context)
      |> outside(step, context)

    case result do
      {:cont, %{} = new_message} ->
        {:applied, %{frame | msg: new_message}, outcome(step, frame, :applied, %{}, nil)}

      {:skip, reason} when is_binary(reason) or is_atom(reason) ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

      {:cont, %{} = new_message, %{} = extras} ->
        applied_head(step, frame, new_message, extras)

      {:respond, answer, %{} = extras} ->
        responded(step, frame, answer, extras)

      {:return, value} ->
        returned(step, frame, value)

      {:error, type, message} ->
        {:failed, plugin_error(step, frame, type, message, nil), frame}

      {:error, type, message, status} ->
        {:failed, plugin_error(step, frame, type, message, status), frame}

      other ->
        {:failed,
         step_error(step, frame, "invalid_result", "invalid result #{inspect(other, limit: 5)}"),
         frame}
    end
  catch
    kind, reason ->
      {:failed, step_error(step, frame, "crashed", caught_message(kind, reason, __STACKTRACE__)),
       frame}
  end

  # A Return step (`Plugins.Return`): the walk stops with its value, the
  # result of the call the pipeline runs in (`run_callee/4`). A spooled
  # body stays a handle, unread: `call_result/5` reads it only where a row
  # needs the value, within the cap (`read_result/3`), as any result.
  defp returned(step, frame, value) do
    value = with {:inline, body} <- value, do: body

    {:return, value, %{frame | last_value: value},
     outcome(step, frame, :applied, %{returned: true}, nil)}
  end

  defp applied_head(step, frame, new_message, extras) do
    {frame, calls} = adopt_calls(frame, extras)

    step
    |> applied_head_writes(frame, new_message, extras)
    |> keep_values(step, extras)
    |> put_calls(calls)
  end

  defp applied_head_writes(step, frame, new_message, extras) do
    summary = Map.get(extras, :summary, %{})
    directives = merge_step_directives(extras, frame.directives, frame.phase)
    # What the later steps read, the response phases' Request steps too.
    seen = merge_step_directives(extras, Map.get(frame.ex, :directives, %{}), frame.phase)
    frame = %{frame | directives: directives, ex: Map.put(frame.ex, :directives, seen)}

    case Map.get(extras, :writes, []) do
      [] ->
        {:applied, %{frame | msg: new_message}, outcome(step, frame, :applied, summary, nil)}

      writes ->
        case write_all(with_limits(head_view(frame, new_message), frame), writes, frame) do
          {:ok, view} ->
            written = new_context(frame.ex, view)

            frame =
              frame
              |> from_head_view(view)
              |> note_building(frame, step)

            applied = outcome(step, frame, :applied, summary, nil)
            {:applied, frame, applied |> with_vars(view.vars) |> with_context(written)}

          {:error, reason} ->
            {:failed, step_error(step, frame, "write_refused", reason), frame}
        end
    end
  end

  # Earlier steps' directives win (`merge_directives/1`). Only the request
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

  # Only a step that says it uses the exchange (`exchange?/1`) gets the
  # view, so no other step pays for building it.
  defp with_view(context, %{exchange?: true}, view_fun),
    do: Map.put(context, :view, put_view_vars(view_fun.(), context))

  defp with_view(context, _step, _view_fun), do: context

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
          |> TenantVars.scope(TenantVars.environment(frame.pipeline))
          |> TenantVars.with_token(secret_token(frame))
          |> TenantVars.for_step()
        )
    end
  end

  defp with_tenant_vars(context, _step, _frame), do: context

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
    |> with_building(frame)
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
  end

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
    if refusing?(frame, refused) and holds_body?(step, frame.phase),
      do:
        {:failed, step_error(step, frame, refused.type, refused.message, refused.status), frame},
      else: call_unheld(step, context, frame, Map.get(frame, :unheld))
  end

  # A body the codec could not hold: a step that answers or fails where the
  # walk reaches it runs, and so does a step that requires the body, unless
  # the message has none by the protocol; every other step is skipped.
  defp call_body(step, context, %{unheld: reason} = frame) when is_binary(reason),
    do: call_unheld(step, context, frame, reason)

  defp call_body(step, context, frame),
    do: step |> call_held_body(context, frame) |> within_cap(step, frame)

  # The hold's cap bounds every body a step leaves, as it bounds the body
  # read (`run_body/6`'s `cap:`): in a pipeline that refuses a body over
  # it (`over_limit` not `"bypass"`) a step that leaves a larger one fails
  # `body_too_large`, so its policy, a try or On error decides what the
  # client gets. In a pipeline that bypasses, the codec sends the original
  # body on (`Streaming.BodyRewrite`). The step has run by then: the walk
  # goes on from the frame before it, dropping what it wrote to the
  # exchange, but not what it did outside (a call it made).
  defp within_cap({:applied, %{body: body}, _out} = result, step, %{cap: cap} = frame)
       when is_integer(cap) do
    if Body.size(body) > cap and refuses_unheld?(frame.pipeline) do
      side = if frame.phase == :request_body, do: :request, else: :response

      {:failed,
       step_error(
         step,
         frame,
         "body_too_large",
         "the #{side} body this step left is #{Body.size(body)} bytes, over the #{cap}-byte cap",
         if(side == :request, do: 413, else: 502)
       ), frame}
    else
      result
    end
  end

  defp within_cap(result, _step, _frame), do: result

  defp call_plan_body(step, context, frame, plan) do
    case Map.get(step, :streams?) || AlterneraProxy.Plugin.streams(step.module, step.opts) do
      true ->
        context =
          context
          |> Map.put(:content_type, frame.content_type)
          |> with_view(step, fn -> body_view(frame, nil) end)

        {us, {reductions, started}} =
          :timer.tc(fn ->
            Reductions.measure(fn ->
              apply_plugin(step.module, :stream_init, [step.opts, context])
            end)
          end)

        planned(started, step, frame, plan, %{us: us, reductions: reductions})

      {:holds, reason} ->
        label = "step #{Map.get(step, :id) || Map.get(step, :path)} (#{step.plugin})"
        frame = put_stream_plan(frame, {:hold, "#{label}: #{reason}"})
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}
    end
  end

  # `init`: the time and reductions `stream_init/2` took, the first part of
  # the step's `time_us` and `reductions` (`stream_finish/1` adds the rest).
  defp planned({:ok, first, state}, step, frame, plan, init),
    do: plan_filter(step, frame, plan, first, state, init)

  defp planned({:ok, first, state, %{content_type: type}}, step, frame, plan, init) do
    case AlterneraProxy.Plugin.check_content_type(type) do
      :ok ->
        plan_filter(step, %{frame | content_type: type}, plan, first, state, init)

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

    out =
      step |> outcome(frame, :streamed, %{}, nil) |> Map.put(:stream_key, filter.key)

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

  defp refusing?(frame, %{pipelines: ids}), do: pipeline_id(frame.pipeline) in ids
  defp refusing?(_frame, _refused), do: false

  defp call_unheld(step, context, frame, nil), do: call_held_body(step, context, frame)

  defp call_unheld(step, context, frame, reason) do
    cond do
      phase_free?(step) ->
        call_held_body(step, context, frame)

      body_required?(step) and Map.get(frame, :bodiless?) != true ->
        call_held_body(step, Map.put(context, :unheld, reason), frame)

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
  Whether `step` holds `phase`'s body (`:request_body` or
  `:response_body`): it runs in that phase on the body, so it cannot run
  when the proxy does not hold it. A step that answers or fails wherever
  the walk reaches it (Respond, Fail), a phase-neutral one (it reads no
  body and writes only variables) and one that follows the body step
  before it (`follows?`) do not. A step that streams the body counts: it
  runs only where the body is held or streamed, never on a body not held.
  """
  @spec holds_body?(map(), :request_body | :response_body) :: boolean()
  def holds_body?(step, phase) when phase in [:request_body, :response_body] do
    asks_for?(step, phase) and not phase_free?(step) and Map.get(step, :follows?) != true
  end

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
      Enum.any?(section_steps(pipeline, phase), &holds_body?(&1, phase))
    end)
  end

  @doc """
  Whether any step of `pipelines`' section for `phase` (`:request_body` or
  `:response_body`) runs in that phase and requires the body
  (`body_required?/1`): the codec then runs the phase for a body it could
  not hold (`run_body/6`'s `unheld:`) instead of skipping it.
  """
  @spec requires_body?([pipeline()], :request_body | :response_body) :: boolean()
  def requires_body?(pipelines, phase) when is_list(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(section_steps(pipeline, phase), &(asks_for?(&1, phase) and body_required?(&1)))
    end)
  end

  def requires_body?(_pipelines, _phase), do: false

  @doc """
  Whether the body phase `phase` of `pipelines` must run although the codec
  holds no body (`run_body/6`'s `unheld:`): a step of the side runs in
  that phase and either requires the body (`requires_body?/2`) or answers or
  fails wherever the walk reaches it (Respond, Fail). With `bodiless: true`
  (the message has no body by the protocol) only the latter count. On the
  request side it must also run when the innermost pipeline's flow has no
  pivot and a step of it runs there: the phase makes its answer (or fails
  it `no_response`), and nothing else would.
  """
  @spec runs_unheld?([pipeline()], :request_body | :response_body, keyword()) :: boolean()
  def runs_unheld?(pipelines, phase, opts \\ [])

  def runs_unheld?(pipelines, phase, opts) when is_list(pipelines) do
    bodiless? = Keyword.get(opts, :bodiless, false) == true

    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(section_steps(pipeline, phase), fn step ->
        asks_for?(step, phase) and
          (Map.get(step, :any_phase?) == true or (not bodiless? and body_required?(step)))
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
  defp waits_within?(%{type: :cache} = node), do: Enum.any?(node.steps, &waits_within?/1)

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

  defp body_required?(%{module: module, opts: opts}) do
    Code.ensure_loaded?(module) and function_exported?(module, :body_required?, 1) and
      module.body_required?(opts) == true
  end

  defp body_required?(_step), do: false

  defp call_held_body(step, context, frame) do
    body = frame.body || {:inline, <<>>}

    # The prepared context is a literal shared by every exchange; the
    # content type is this message's, as the earlier steps left it.
    context =
      context
      |> Map.put(:content_type, frame.content_type)
      |> with_view(step, fn -> body_view(frame, body) end)

    result =
      step |> invoke(frame.phase, [body, step.opts, context], context) |> outside(step, context)

    case result do
      {:ok, new_body, %{} = summary} when Body.is_body(new_body) ->
        {:applied, %{frame | body: Body.wrap(new_body)},
         outcome(step, frame, :applied, summary, nil)}
        |> keep_values(step, body_output(%{}, step, new_body))

      {:ok, new_body, %{} = summary, %{} = extras}
      when Body.is_body(new_body) ->
        applied_body(step, frame, Body.wrap(new_body), summary, extras)

      {:skip, reason} ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

      {:respond, answer, %{} = extras} ->
        responded(step, frame, answer, extras)

      {:return, value} ->
        returned(step, frame, value)

      {:error, type, message} ->
        {:failed, plugin_error(step, frame, type, message, nil), frame}

      {:error, type, message, status} ->
        {:failed, plugin_error(step, frame, type, message, status), frame}

      other ->
        # The shape only: a result holds the body, which is never logged.
        {:failed,
         step_error(step, frame, "invalid_result", "invalid result #{describe_result(other)}"),
         frame}
    end
  catch
    kind, reason ->
      {:failed, step_error(step, frame, "crashed", caught_message(kind, reason, __STACKTRACE__)),
       frame}
  end

  # A step that set a content type or wrote other locations: the content
  # type is kept when it is one header value, and the writes when every
  # one is allowed and succeeds; otherwise the step fails, leaving body,
  # type and exchange as they stood.
  defp applied_body(step, frame, new_body, summary, extras) do
    {frame, calls} = adopt_calls(frame, extras)

    step
    |> applied_body_writes(frame, new_body, summary, extras)
    |> keep_values(step, body_output(extras, step, new_body))
    |> put_calls(calls)
  end

  defp applied_body_writes(step, frame, new_body, summary, extras) do
    with {:ok, new_type} <- extra_content_type(Map.get(extras, :content_type), frame.content_type),
         {:ok, frame, outcome} <-
           body_writes(step, frame, new_body, new_type, Map.get(extras, :writes, []), summary) do
      {:applied, frame, outcome}
    else
      {:error, type, reason} -> {:failed, step_error(step, frame, type, reason), frame}
    end
  end

  defp extra_content_type(nil, content_type), do: {:ok, content_type}

  defp extra_content_type(value, _content_type) do
    case AlterneraProxy.Plugin.check_content_type(value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, "invalid_result", "invalid content type: #{reason}"}
    end
  end

  defp body_writes(step, frame, new_body, new_type, [], summary),
    do:
      {:ok, %{frame | body: new_body, content_type: new_type},
       outcome(step, frame, :applied, summary, nil)}

  defp body_writes(step, frame, new_body, new_type, writes, summary) do
    case write_all(with_limits(body_view(frame, new_body), frame), writes, frame) do
      {:ok, view} ->
        context = new_context(frame.ex, view)
        response = if building_frame?(frame), do: frame.ex.response, else: view.response

        ex =
          put_context(
            %{frame.ex | vars: view.vars, request: view.request, response: response},
            frame,
            view
          )

        body = view |> Map.fetch!(body_key(frame.phase)) |> Body.wrap()

        written =
          %{frame | body: body, content_type: new_type, ex: ex}
          |> building_from_view(view)
          |> note_building(frame, step)

        applied = outcome(step, written, :applied, summary, nil)
        {:ok, written, applied |> with_vars(view.vars) |> with_context(context)}

      {:error, reason} ->
        {:error, "write_refused", reason}
    end
  end

  defp body_key(:request_body), do: :request_body
  defp body_key(:response_body), do: :response_body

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
  (`AlterneraProxy.Plugin.check_content_type/1`). Returns the answer in the
  shape the codecs serve (`%{status, headers, body, content_type}`, headers
  a list), or `{:error, reason}`.
  """
  @spec check_answer(term()) :: {:ok, Result.answer()} | {:error, String.t()}
  def check_answer(%{status: status} = answer) when is_integer(status) and status in 100..599 do
    headers = answer |> Map.get(:headers, []) |> Enum.to_list()
    body = Map.get(answer, :body) || <<>>
    content_type = Map.get(answer, :content_type)

    with :ok <- check_headers(headers),
         :ok <- if(Body.is_body(body), do: :ok, else: {:error, "the body is not a binary"}),
         :ok <-
           if(is_nil(content_type),
             do: :ok,
             else: AlterneraProxy.Plugin.check_content_type(content_type)
           ) do
      {:ok,
       %{
         status: status,
         headers: Enum.map(headers, fn {name, value} -> {to_string(name), to_string(value)} end),
         body: body,
         content_type: content_type
       }}
    end
  end

  def check_answer(%{status: status}),
    do: {:error, "status #{inspect(status)} is not in 100..599"}

  def check_answer(_answer), do: {:error, "an answer is a map with a status"}

  defp check_headers(headers) do
    Enum.reduce_while(headers, :ok, fn
      {name, value}, :ok when (is_binary(name) or is_atom(name)) and is_binary(value) ->
        cond do
          not H1Grammar.token?(to_string(name)) ->
            {:halt, {:error, "header name #{inspect(name)} is not a token"}}

          String.match?(value, ~r/[\x00-\x08\x0A-\x1F\x7F]/) ->
            {:halt, {:error, "header #{name} holds a line break or a control character"}}

          String.downcase(to_string(name)) in ["content-length", "transfer-encoding"] ->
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
        outbound_us: Map.get(extra, :outbound_us)
    }
  end

  defp plugin_error(step, frame, type, message, status) do
    type = to_string(type)
    type = if Error.valid_type?(type), do: type, else: "failed"
    status = if is_integer(status) and status in 100..599, do: status
    step_error(step, frame, type, to_string(message), status)
  end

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
    with nil <- Map.get(Map.get(frame.ex, :call_targets) || %{}, callee_id),
         :error <- CallTargets.draft(Map.get(frame.ex, :called_drafts), callee_id) do
      CallTargets.fetch(tenant_of(frame), callee_id)
    else
      %{} = callee -> {:ok, callee}
      {:ok, draft} -> {:ok, draft}
    end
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

  defp callee_nodes(callee, side) do
    case prepared_flow(callee) do
      %{call: %{^side => nodes}} -> nodes
      flow -> if side == :request, do: flow.request, else: flow.response
    end
  end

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

  # The tenant whose store a read or write uses: a pipeline test run's
  # scoped tenant (spec 067, `Store.Scope`), else the tenant's own.
  defp store_tenant(ex, tenant), do: Map.get(ex, :store_scope) || tenant

  # Whether a store write is skipped: a dry run's is, unless the run has a
  # private store of its own to write to (a pipeline test run).
  defp store_dry_run?(ex, dry_run?), do: dry_run? and is_nil(Map.get(ex, :store_scope))

  # A step of a pipeline test run reads and writes the run's private store
  # (`Plugins.Store`, Lua `store.*`).
  defp with_store_scope(context, ex) do
    case Map.get(ex, :store_scope) do
      nil -> context
      scoped -> Map.put(context, :store_tenant, scoped)
    end
  end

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

    {status, value, sub} = walk_nodes(callee_nodes(callee, side), sub)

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
    summary = %{
      pipeline_id: pipeline_id(callee),
      pipeline_name: Map.get(callee, :name),
      pipeline_revision: Map.get(callee, :revision)
    }

    case status do
      :cont ->
        call_result(step, frame, sub.last_value, summary, {calls, inputs})

      :return ->
        call_result(step, frame, value, summary, {calls, inputs})

      :respond ->
        {:respond, value, frame,
         outcome(step, frame, :called, summary, nil) |> with_calls({calls, inputs})}

      :error ->
        # The callee's failure is the calling step's (FR-072); its outcomes
        # stay nested under the call.
        frame =
          record(
            frame,
            outcome(step, frame, :called, summary, value.message) |> with_calls({calls, inputs})
          )

        # Its type, message and status stay; it is the calling step's.
        error = %{value | step_id: Map.get(step, :id), pipeline_id: pipeline_id(frame.pipeline)}
        {:failed, error, frame}
    end
  end

  # A For each step (`Plugins.ForEach`): the callee once per element, each
  # a call of its own (`call_seq`) as a script's `pipeline.call` is, under
  # a budget capped at the step's time. Only the exchange comes back from
  # an iteration: the frame's message, body and last value stay the
  # caller's, so no iteration sees what another did to them.
  defp for_each(step, context, frame) do
    case for_each_start(step, context, frame) do
      {:ok, callee, items, inputs} ->
        budget = budget_left(frame)
        cap = min(budget, context.time_left_ms * 1000)
        run = %{callee: callee, inputs: inputs, step_bound?: cap < budget, count: length(items)}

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
         :ok <- for_each_count(items, step.opts.max_items) do
      {:ok, callee, items, inputs}
    else
      {:callee, :error} ->
        {:error, "not_found", "pipeline #{call_target(step)} is not enabled or does not exist"}

      {:error, type, message} ->
        {:error, type, message}

      {:error, message} ->
        {:error, "input_error", message}
    end
  end

  defp for_each_items(items) when is_list(items), do: {:ok, items}

  defp for_each_items(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, items} when is_list(items) -> {:ok, items}
      {:ok, _other} -> {:error, "invalid_items", "each holds JSON that is not an array"}
      {:error, _reason} -> {:error, "invalid_items", "each holds text that is not JSON"}
    end
  end

  defp for_each_items(nil), do: {:error, "invalid_items", "each read nothing"}
  defp for_each_items(_other), do: {:error, "invalid_items", "each did not read an array"}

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
      {Enum.reverse(acc.outs), run.inputs},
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
    %{
      pipeline_id: pipeline_id(run.callee),
      pipeline_name: Map.get(run.callee, :name),
      pipeline_revision: Map.get(run.callee, :revision),
      items: run.count,
      failed: failed
    }
  end

  # A Call step's outcome holds the called pipeline's outcomes (`calls`)
  # and the inputs it gave it after binding (`inputs`, none when it gave
  # none): the preview of the called pipeline starts its fields from them
  # (`PreviewInputs.parameters/2`); the record cuts and redacts them as a
  # step's variables (`StepOutcomes`, `StepVars`). A For each's `inputs` are
  # the ones its iterations share, without the element, which that preview
  # leaves out (`PreviewInputs`): an iteration's own outcome has them all.
  defp with_calls(outcome, {calls, inputs}) do
    outcome = Map.put(outcome, :calls, calls)
    if inputs == %{}, do: outcome, else: Map.put(outcome, :inputs, inputs)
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

        # The only scoped keys are a choice's (`visit_choice/2`), a cache
        # container's (`visit_cache/2`, `{scope, {:cache, id}}`, matched
        # above) and a call's entry (`call_entry/3`); a new kind of
        # decision keyed by scope must be added above, or a call keeps it
        # from an earlier run.
        _other ->
          false
      end)

    %{sub | ex: %{Map.put(sub.ex, :steps, steps) | decisions: decisions}}
  end

  defp fresh_scope(sub, false = _entry?), do: sub

  # The call's result is the Call step's `body` output (kept for the steps
  # that read it, `keep_values/3`), written where its To rows say; among an
  # Implementation's own steps, without rows, as the response body
  # (`Plugins.Call`). No result writes nothing.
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
    do: String.contains?(String.downcase(type), "json")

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
  defp call_handler(%{call?: true}, _frame), do: nil
  defp call_handler(%{for_each?: true}, _frame), do: nil

  defp call_handler(step, frame) do
    %{
      state: %{frame: frame, outs: [], called_us: 0, called_reductions: 0},
      run: fn target, state, time_left_ms -> lua_call(step, target, state, time_left_ms) end
    }
  end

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

  # Read here: the caller is a script, in the process its step runs in
  # (`invoke/4`).
  defp call_view(frame) do
    body = frame.body || {:inline, <<>>}

    %{
      view: materialize_view(body_view(frame, body)),
      current: Body.read(body),
      content_type: frame.content_type
    }
  end

  # The frame after the pipelines a script called, the step's own result
  # applied on it; their outcomes nest under the step.
  defp adopt_calls(
         _frame,
         %{
           calls_state: %{frame: called, outs: outs, called_us: us, called_reductions: reductions}
         }
       ),
       do: {called, {Enum.reverse(outs), us, reductions}}

  defp adopt_calls(frame, _extras), do: {frame, nil}

  defp put_calls(result, nil), do: result

  defp put_calls({:applied, frame, out}, {outs, us, reductions}),
    do:
      {:applied, frame,
       out
       |> Map.put(:calls, outs)
       |> Map.put(:called_us, us)
       |> Map.put(:called_reductions, reductions)}

  defp put_calls(result, _calls), do: result

  @doc """
  Runs pipeline `target` (an id, or a name of the tenant) of the
  exchange's tenant on `message` within `exchange`, as a call step does,
  in `phase`: the callee's flow, in the direction of the phase's side.
  For Lua's `pipeline.call` (`Plugins.Script`).
  Returns a `Runner.Result` (`message` or `body` as the callee left it,
  `exchange` with what it wrote).
  """
  @spec call(String.t(), String.t() | nil, phase(), term(), exchange()) :: Result.t()
  def call(target, tenant_id, phase, current, exchange) do
    exchange = normalize_exchange(exchange)
    depth = Map.get(exchange, :call_depth, 0)

    caller = %{id: Map.get(exchange, :caller_pipeline_id), tenant_id: tenant_id}

    frame =
      caller
      |> new_frame(phase, :flow, exchange)
      |> Map.merge(%{budget_key: Map.get(exchange, :budget_key, caller.id)})
      |> put_current(phase, current)

    step = %{
      id: Map.get(exchange, :caller_step_id),
      plugin: "script",
      path: Map.get(exchange, :caller_path)
    }

    outcome =
      if depth >= @max_call_depth do
        {:failed,
         step_error(
           step,
           frame,
           "depth_exceeded",
           "pipeline calls nest deeper than #{@max_call_depth}"
         ), frame}
      else
        case CallTargets.fetch(tenant_id, target) do
          {:ok, callee} ->
            run_callee(step, callee, frame, depth, %{})

          :error ->
            {:failed,
             step_error(
               step,
               frame,
               "not_found",
               "pipeline #{inspect(target)} is not enabled or does not exist"
             ), frame}
        end
      end

    result =
      case outcome do
        {:applied, frame, out} ->
          %Result{
            status: :cont,
            message: frame.msg,
            body: frame.body,
            outcomes: [out],
            exchange: frame.ex
          }

        {:respond, answer, frame, out} ->
          %Result{
            status: :respond,
            answer: answer,
            message: frame.msg,
            body: frame.body,
            outcomes: [out],
            exchange: frame.ex
          }

        {:failed, error, frame} ->
          %Result{
            status: :error,
            error: error,
            message: frame.msg,
            body: frame.body,
            outcomes: Enum.reverse(frame.outcomes),
            exchange: frame.ex
          }
      end

    %{result | body: in_form(result.body, current)}
  end

  # ── writes ─────────────────────────────────────────────────────────────

  # Writes `writes` in order onto `view`, each checked against what the
  # phase's direction may write (an Implementation of own steps
  # writes as `:answer`: the response it makes too); the first refusal or
  # failure is the step's.
  defp write_all(view, writes, %{phase: phase} = frame) when is_list(writes) do
    direction =
      cond do
        building_frame?(frame) -> :answer
        phase in [:request, :request_body] -> :request
        true -> :response
      end

    Enum.reduce_while(writes, {:ok, view}, fn
      {location, value}, {:ok, view} ->
        case write_one(location, value, view, direction, phase) do
          {:ok, view} -> {:cont, {:ok, view}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      other, _acc ->
        {:halt, {:error, "invalid write #{inspect(other, limit: 3)}"}}
    end)
  end

  defp write_all(_view, other, _frame), do: {:error, "invalid writes #{inspect(other, limit: 3)}"}

  defp write_one(_location, nil, view, _direction, _phase), do: {:ok, view}

  # The request line is settled once the request head phase has run: the
  # codecs forward a body step's header writes, not a new target.
  defp write_one(%{in: :query} = location, _value, _view, _direction, :request_body),
    do:
      {:error,
       "a request body step cannot write the #{Location.describe(location)}: " <>
         "the request line is set before the body is read"}

  # The status line is settled once the response head phase has run.
  defp write_one(%{in: :response_status} = location, _value, _view, _direction, :response_body),
    do:
      {:error,
       "a response body step cannot write the #{Location.describe(location)}: " <>
         "the status line is set before the body is read"}

  defp write_one(location, value, view, direction, _phase) do
    with :ok <- Location.allowed(location, direction, :write) do
      case Location.write(location, value, view) do
        {:ok, view} -> {:ok, view}
        {:error, reason} -> {:error, "cannot write the #{Location.describe(location)}: #{reason}"}
      end
    end
  rescue
    error in [FunctionClauseError, KeyError] ->
      {:error, "invalid write location (#{Exception.message(error)})"}
  end

  # FR-096: the view a step's writes go into carries the variable cap, the
  # tenant's `body_inspect_max_bytes` with `Location.max_var_bytes/0` as
  # its floor (and the floor alone without a tenant). Only a step that
  # writes pays for the settings read.
  defp with_limits(view, frame),
    do: Map.put(view, :limits, %{var_bytes: var_bytes(tenant_of(frame))})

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

  # A raise reads as its message, as it always has; a throw or an exit says
  # which it was.
  defp caught_message(:error, reason, stacktrace),
    do: :error |> Exception.normalize(reason, stacktrace) |> Exception.message()

  defp caught_message(kind, reason, _stacktrace), do: "#{kind}: #{inspect(reason, limit: 5)}"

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

  # The plugin's feature is read at prepare time, so a step whose plugin has
  # no gate costs no registry call. A gated step asks `Licensing` on every
  # run, so a licence change applies to the next request.
  defp licensed?(%{feature: nil}), do: true
  defp licensed?(%{feature: feature}), do: AlterneraProxy.Licensing.feature_enabled?(feature)
  defp licensed?(%{module: module}), do: PluginRegistry.licensed?(module)

  defp asks_for?(%{disabled: true}, _phase), do: false
  defp asks_for?(%{error: [_ | _]}, _phase), do: false
  defp asks_for?(%{module: nil}, _phase), do: false

  # A call asks for a phase when its callee does (looked up now: the callee
  # may change after the caller was prepared), at most as deep as calls go.
  defp asks_for?(%{call?: true} = step, phase),
    do: callee_needs?(step, phase, Process.get(:runner_needs_depth, 0))

  defp asks_for?(%{needs: needs}, phase), do: phase in needs

  defp asks_for?(step, phase) do
    function_exported?(step.module, phase, 3) and phase in step.module.requirements(step.opts)
  end

  defp callee_needs?(_step, _phase, depth) when depth >= @max_call_depth, do: false

  defp callee_needs?(step, phase, depth) do
    with tenant_id when is_binary(tenant_id) <-
           step
           |> Map.get(:contexts, %{})
           |> Map.values()
           |> Enum.find_value(&Map.get(&1, :tenant_id)),
         {:ok, callee} <- CallTargets.fetch(tenant_id, call_target(step)) do
      Process.put(:runner_needs_depth, depth + 1)

      try do
        needs_phase?([callee], phase)
      after
        Process.put(:runner_needs_depth, depth)
      end
    else
      _ -> false
    end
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
          "step #{label(step.path, step.step_id, step.plugin)} failed in #{step.phase} " <>
          "for exchange #{step.exchange_id || "unknown"}: #{error.type}: #{error.message}"
      end,
      exch_id: step.exchange_id,
      trace_id: Map.get(step, :trace_id)
    )

    :telemetry.execute(
      [:alternera_proxy, :pipelines, :step, :error],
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
      pipeline_name: Map.get(pipeline, :name) || Map.get(pipeline, :pipeline_name)
    }
  end
end
