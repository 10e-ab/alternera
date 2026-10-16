defmodule ReactiveProxy.Pipelines.Runner do
  @moduledoc """
  Runs a matched pipeline's steps. The only caller of plugin phases.

  ## Sections and the tree

  A pipeline has three sections (`Pipelines.Sections`): `on_receive` runs
  in the request phases (the request head, then the request body),
  `on_send` in the response phases, and `on_error` when an error no
  `try` caught reaches the pipeline. Each section is a tree of nodes
  (`Pipelines.Node`): plugin steps and the containers `choice` and `try`.
  The section a step sits in is its phase: a step's settings carry no
  `direction`, and `prepare/2` injects it for the plugins that take one
  (`directional: true` in `use ReactiveProxy.Plugin`).

  `prepare/2` turns the stored sections into prepared ones once — the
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

  In each phase the runner walks the section's tree depth first. A step
  runs in a phase when its plugin asks for it (`needs`); in a head phase
  every step of the section gets an outcome (`:skipped` when it runs in
  another phase), in a body phase only the steps that run there. For each
  step the runner checks, in order: disabled, unavailable, licensed, the
  pipeline's budget, then calls the phase, catching everything.

  A step's result is one of the contract's (`ReactiveProxy.Plugin`): the
  message changed (`:applied`), `{:skip, reason}`, `{:respond, answer,
  extras}` (the step answers the exchange: the walk ends with `:respond`)
  or `{:error, type, message}` (a failure of that type). A raise, a throw
  or an exit is a failure of type `crashed`; a result outside the contract
  (the reserved `{:halt, …}` included) is `invalid_result`; a write the
  phase may not make is `write_refused`. Every failure is logged with the
  pipeline, the step and the exchange and emitted as `[:reactive_proxy,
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

  An error no try caught goes to an On error section: the failing
  pipeline's, or else the nearest earlier applied pipeline's that has one
  (`handle_error/5`); an upstream failure has no failing pipeline and
  starts from the last applied pipeline (`upstream_failure/5`). On error
  runs in the phase the error happened in, with the error readable
  (`error.*`: its type, message and status, the failed step as `step`, a
  Request step's call and response as `request` and `response`); a
  Respond, a Fail and a phase-neutral step (`Plugin.neutral?/1`: it reads
  no body and writes only variables) run in that phase whichever it is,
  and any other step that cannot run in it is `:skipped`
  (`not_in_phase`). An answer from it answers the exchange; no answer, or
  a failure inside it, leaves the error, and the codec fails closed.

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
  exchange: the callee's section for the current phase (`on_receive` in
  the request phases, `on_send` in the response phases), on the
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
  step's (`merge_directives/1`).
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Pipelines.CallTargets
  alias ReactiveProxy.Pipelines.Matcher
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Runner.Error
  alias ReactiveProxy.Pipelines.Runner.Result
  alias ReactiveProxy.Pipelines.SecretParts
  alias ReactiveProxy.Pipelines.Sections
  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.Pipelines.StepOutputs
  alias ReactiveProxy.Pipelines.TenantVars
  alias ReactiveProxy.Pipelines.UnresolvedVariableError
  alias ReactiveProxy.Pipelines.WireSecrets
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Script.Sandbox
  alias ReactiveProxy.Proxy.ExchangeMetadata
  alias ReactiveProxy.Proxy.Streaming.H1Grammar
  alias ReactiveProxy.Proxy.Streaming.LocalAnswer
  alias ReactiveProxy.Proxy.TraceContext
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache

  require Body

  @phases [:request, :response, :request_body, :response_body]
  @default_timeout_ms 10_000
  @default_deadline_ms 10_000
  @max_timeout_ms 600_000
  @max_call_depth 8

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
          optional(:policy) => :fail | :continue,
          optional(:timeout_ms) => pos_integer(),
          optional(:description) => String.t() | nil,
          optional(:any_phase?) => boolean(),
          optional(:neutral?) => boolean(),
          optional(:stoppable?) => boolean(),
          optional(:disabled) => boolean()
        }

  @type prepared_node :: prepared_step() | map()

  @type prepared_sections :: %{
          on_receive: [prepared_node()],
          on_send: [prepared_node()],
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
          optional(:on_receive) => [prepared_node()],
          optional(:on_send) => [prepared_node()],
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
          optional(:phase_us) => phase_us()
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
  `Pipelines.StepOutputs`, which their dry runs write).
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

  # ── prepare ────────────────────────────────────────────────────────────

  @doc """
  Prepares stored sections for running: a map with `on_receive`,
  `on_send` and `on_error` (atom or string keys; a missing one is
  empty). `identity` names the pipeline, for the step contexts. Logs every
  step that cannot run.

  On error is prepared twice, once for each direction: it runs in the
  phase of the error it handles.

  A list is the flat step list pipelines had before sections: it is split
  by each step's `direction` (`Sections.split_flat/2`) and every step is
  given the `continue` policy, as the data migration stores it.
  """
  @spec prepare(map() | [map()] | nil, identity()) :: prepared_sections()
  def prepare(sections, identity \\ %{})
  def prepare(nil, identity), do: prepare(%{}, identity)

  def prepare(steps, identity) when is_list(steps),
    do: prepare(Sections.split_flat(steps, continue: true), identity)

  def prepare(sections, identity) when is_map(sections) do
    on_error = Sections.get(sections, :on_error)

    %{
      on_receive:
        prepare_section(Sections.get(sections, :on_receive), :on_receive, "request", identity),
      on_send: prepare_section(Sections.get(sections, :on_send), :on_send, "response", identity),
      on_error: %{
        request: prepare_section(on_error, :on_error, "request", identity),
        response: prepare_section(on_error, :on_error, "response", identity)
      }
    }
  end

  @doc """
  A pipeline with its sections prepared: the pipeline's stored
  `on_receive`, `on_send` and `on_error` replaced by `prepare/2`'s
  result. A pipeline whose sections are already prepared passes through.
  """
  @spec prepare_pipeline(map(), identity()) :: map()
  def prepare_pipeline(pipeline, identity) do
    if prepared?(pipeline) do
      pipeline
    else
      Map.merge(pipeline, prepare(Map.take(pipeline, Sections.keys()), identity))
    end
  end

  @doc "Whether a pipeline's sections are prepared (`prepare/2`)."
  @spec prepared?(map()) :: boolean()
  def prepared?(%{on_error: %{request: _, response: _}}), do: true
  def prepared?(_pipeline), do: false

  defp prepare_section(nodes, section, direction, identity) do
    ctx = %{section: section, direction: direction, identity: identity}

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
    end
  end

  defp prepare_node(other, path, ctx, body_seen?) do
    Logger.warning("Pipeline step is not an object: #{inspect(other)}")

    step =
      nil
      |> unavailable(nil, nil, nil, ["step is not an object"])
      |> Map.merge(%{path: path, section: ctx.section})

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
       disabled: Node.disabled?(node),
       waits?: waits?,
       branches: branches,
       otherwise: otherwise
     }, body_seen?}
  end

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
       disabled: Node.disabled?(node),
       steps: steps,
       catches: catches
     }, body_seen?}
  end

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
        policy: policy(node),
        timeout_ms: timeout_ms(node),
        description: node_get(node, "description")
      })
      |> stranded(ctx)

    {step, body_seen? or body_phase?(step, ctx.direction)}
  end

  @stranded_reason "the choice it is in waits for the body, and this step runs on the head"

  @doc "Why a step inside a choice that waits for the body does not run."
  @spec stranded_reason() :: String.t()
  def stranded_reason, do: @stranded_reason

  # A step inside a choice that waits for the body which cannot run in the
  # body phase (a Rewrite, a Configuration) would never run: it is recorded
  # skipped with the reason (`visit_step/2`). A save refuses it
  # (`SectionsCheck`); this covers one stored before.
  defp stranded(step, %{waiting: true, direction: direction}) do
    if Map.get(step, :needs, []) != [] and not body_phase?(step, direction),
      do: Map.put(step, :stranded, @stranded_reason),
      else: step
  end

  defp stranded(step, _ctx), do: step

  defp body_phase?(step, "request"), do: :request_body in Map.get(step, :needs, [])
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
    case Plugins.fetch(plugin_id) do
      {:ok, module} ->
        prepare_in(module, settings, path, ctx, step_id, body_seen?)

      :error ->
        Logger.warning(
          "Pipeline #{inspect(ctx.identity[:pipeline_name])} (#{ctx.identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, plugin_id)} uses plugin #{inspect(plugin_id)}, which is not installed; " <>
            "it will not run"
        )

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
  index of On receive) of the pipeline `identity` names. Tests call it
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
    path = if is_integer(position), do: "on_receive/#{position}", else: position
    section = path_section(path)
    ctx = %{section: section, direction: Map.get(settings, "direction"), identity: identity}

    module
    |> prepare_loaded(settings, path, ctx, step_id, false)
    |> Map.merge(%{
      path: path,
      section: section,
      policy: Keyword.get(opts, :policy, :fail),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    })
  end

  defp path_section("on_send" <> _rest), do: :on_send
  defp path_section("on_error" <> _rest), do: :on_error
  defp path_section(_path), do: :on_receive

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

          needs =
            module.requirements(opts)
            |> Enum.filter(&(&1 in exported))
            |> within_direction(ctx.direction)
            |> any_phase_needs(any_phase?, exported, ctx.direction, body_seen?)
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
              Map.new(context_phases, &{&1, context(identity, path, step_id, &1, ctx.section)}),
            needs: needs,
            exchange?: optional_flag(module, :exchange?, opts),
            keeps_request_body?: optional_flag(module, :keeps_request_body?, opts),
            any_phase?: any_phase?,
            neutral?: neutral?,
            stoppable?: optional_flag(module, :stoppable?, opts),
            run_in_task?: optional_flag(module, :run_in_task?, opts),
            body_handles?: optional_flag(module, :body_handles?, opts),
            # `true`, or `{:holds, reason}`: whether the step can filter its
            # body as it passes (`plan_body/3`).
            streams?: ReactiveProxy.Plugin.streams(module, opts),
            # Whether the step reads the tenant's variables: a reference in
            # a setting that takes one, or a name only known at run time.
            tenant_vars?:
              not TenantVars.none?(refs) or optional_flag(module, :tenant_vars?, opts),
            # The parts of the exchange the step can leave a stamped secret
            # reference in, so the exchange says so without a scan
            # (`SecretParts`, `note_secret_parts/2`).
            secret_parts: SecretParts.of(id, settings, ctx.direction, refs),
            call?: id == "call"
          }
          |> with_saved_output(module, step_id, identity)

        {:error, messages} ->
          Logger.warning(
            "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
              "step #{label(path, step_id, id)} has settings its plugin refuses: #{inspect(messages)}"
          )

          unavailable(id, step_id, module, feature, messages)
      end
    catch
      kind, reason ->
        message = caught_message(kind, reason, __STACKTRACE__)

        Logger.error(
          "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, id)} could not be prepared, it will not run: #{message}"
        )

        unavailable(id, step_id, module, feature, [
          "the plugin could not prepare its settings: #{message}"
        ])
    end
  end

  # The phases a section's direction runs in. On error is prepared once per
  # direction, so every step is prepared for one.
  defp within_direction(phases, "request"),
    do: Enum.filter(phases, &(&1 in [:request, :request_body]))

  defp within_direction(phases, "response"),
    do: Enum.filter(phases, &(&1 in [:response, :response_body]))

  defp within_direction(phases, _direction), do: phases

  # An any-phase step answers or fails where the walk reaches it. After a
  # step that needs the body it runs in the body phase, so it sees what the
  # body steps before it did; otherwise in the head phase.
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
  # pipeline saved for it (`Pipelines.StepOutputs`), which its dry run then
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
  # through `use ReactiveProxy.Plugin`) is loaded strictly.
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
      Logger.warning(
        "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
          "step #{label} has a stored entry its plugin cannot use; " <>
          "it is skipped and the rest of the step runs: #{entry}"
      )
    end)
  end

  # How a log line names a step: its path, its step id (or the plugin id
  # when it has none) and its plugin id: `on_receive/0 "transform-1" (transform)`.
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

  defp context(identity, path, step_id, phase, section) do
    context = %{
      tenant_id: Map.get(identity, :tenant_id),
      pipeline_id: Map.get(identity, :pipeline_id),
      pipeline_name: Map.get(identity, :pipeline_name),
      step: step_id || path,
      path: path,
      section: section,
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
  Every prepared plugin step of a pipeline's sections (On error's request
  preparation included), depth first. Containers are left out.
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

    Node.steps_in(
      List.wrap(Map.get(pipeline, :on_receive)) ++
        List.wrap(Map.get(pipeline, :on_send)) ++ on_error_steps
    )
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
    case Map.get(step, :streams?) || ReactiveProxy.Plugin.streams(step.module, step.opts) do
      true ->
        nil

      {:holds, reason} ->
        "step #{Map.get(step, :id) || Map.get(step, :path)} (#{step.plugin}): #{reason}"
    end
  end

  @doc """
  The prepared steps of the sections that run in the normal walk of
  `phase`'s side (`on_receive` for the request phases, `on_send` for
  the response phases), depth first.
  """
  @spec section_steps(map(), phase()) :: [prepared_step()]
  def section_steps(pipeline, phase) do
    pipeline |> section_nodes(phase) |> Node.steps_in()
  end

  defp section_nodes(pipeline, phase) when phase in [:request, :request_body],
    do: List.wrap(Map.get(pipeline, :on_receive))

  defp section_nodes(pipeline, phase) when phase in [:response, :response_body],
    do: List.wrap(Map.get(pipeline, :on_send))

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
      secrets: []
    }
  end

  def exchange(request) when is_map(request) do
    state = Map.get(request, :pipeline_state) || %{}

    %{
      vars: Map.get(request, :pipeline_vars) || %{},
      request: Map.drop(request, [:pipeline_vars, :pipeline_state, :pipeline_result]),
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
      secrets: Enum.uniq(Map.get(state, :secrets, []) ++ (Map.get(request, :secrets) || []))
    }
  end

  @doc """
  The outcome that ended the exchange's steps, or nil: `%{status:
  :respond | :error, answer, error, pipeline_id, step_id, handled_by}` as
  the last phase left it in the exchange.
  """
  @spec stop(map() | nil) :: map() | nil
  def stop(%{stop: stop}), do: stop
  def stop(_exchange), do: nil

  @doc """
  Whether a step of the applied pipelines reads the request body in a
  response phase (`c:ReactiveProxy.Plugin.keeps_request_body?/1`), so the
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
  (`c:ReactiveProxy.Plugin.exchange?/1`).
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
      Enum.any?(section_steps(pipeline, phase), &asks_for?(&1, phase))
    end)
  end

  # The directives that add to a tenant list rather than replace a value:
  # one pipeline must not cancel another's redaction.
  @union_directive_keys [
    :redact_headers,
    :redact_query_params,
    :redact_request_body,
    :redact_response_body
  ]

  @doc """
  Merges directives in order: the first to set a key wins, except the
  redaction lists, which are unioned, earlier entries first, without
  duplicates.
  """
  @spec merge_directives([map()]) :: map()
  def merge_directives(list) when is_list(list),
    do: Enum.reduce(list, %{}, &merge_two_directives(&2, &1))

  # `earlier` wins every key but the union keys.
  defp merge_two_directives(earlier, later) do
    Map.merge(later, earlier, fn
      key, later_list, earlier_list when key in @union_directive_keys ->
        Enum.uniq(earlier_list ++ later_list)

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
      new_frame(pipeline, :request, :on_receive, exchange)
      |> Map.put(:msg, request)

    {status, value, frame} = walk_request(pipeline, frame)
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

  defp walk_request(pipeline, frame), do: walk(List.wrap(Map.get(pipeline, :on_receive)), frame)

  defp finish(result, :cont, _value), do: result
  defp finish(result, :respond, answer), do: %{result | answer: answer}
  defp finish(result, :error, error), do: %{result | error: error}

  # The runner's state rides on the request between the pipelines of the
  # request phase and into the exchange (`exchange/1`).
  defp with_state(request, frame) do
    state = %{
      decisions: frame.ex.decisions,
      budgets: frame.ex.budgets,
      secrets: Map.get(frame.ex, :secrets, [])
    }

    Map.put(request, :pipeline_state, state)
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
  compiled modules: runs `pipeline`'s request phase and returns the
  request for the next pipeline, the applied pipeline and whether the
  cascade goes on (the pipeline is marked `continue` and its steps did not
  answer or fail).
  """
  @spec cascade_step(map(), map()) :: {map(), map(), boolean()}
  def cascade_step(pipeline, request) do
    result = run_request(pipeline, request)
    applied = applied(pipeline, result)
    {result.message, applied, Map.get(pipeline, :continue) == true and result.status == :cont}
  end

  @doc """
  Finishes the request-phase cascade: when the last applied pipeline's
  steps failed, runs On error (`handle_error/5`) in the request phase and
  records its outcomes on the pipeline that handled it. Returns the
  request (carrying `:pipeline_result` when the cascade answered or failed)
  and the applied pipelines.
  """
  @spec finish_cascade(map(), [map()]) :: {map(), [map()]}
  def finish_cascade(request, []), do: {request, []}

  def finish_cascade(request, applied) do
    last = List.last(applied)

    case Map.get(last, :result) do
      %{status: :error, error: error} ->
        candidates = Enum.reverse(applied)
        exchange = exchange(request)
        handled = handle_error(candidates, error, :request, request, exchange)
        applied = record_handler(applied, handled)
        summary = with_fail_closed_type(handled.summary, request, request, nil)
        {Map.put(request, :pipeline_result, summary), applied}

      %{status: :respond} = summary ->
        {Map.put(request, :pipeline_result, summary), applied}

      _cont ->
        {request, applied}
    end
  end

  # On error's outcomes go to the pipeline that ran it.
  defp record_handler(applied, %{handled_by: nil}), do: applied

  defp record_handler(applied, %{handled_by: handler_id, outcomes: outcomes}) do
    Enum.map(applied, fn pipeline ->
      if pipeline_id(pipeline) == handler_id,
        do: Map.update(pipeline, :step_outcomes, outcomes, &(&1 ++ outcomes)),
        else: pipeline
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

    run_phase(pipelines, :response, exchange, fn frame -> Map.put(frame, :msg, response) end)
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
  the phase for a body over a pipeline's `body_max_bytes` that the pipeline
  refuses (`over_limit: "refuse"`, `Streaming.BodyRewrite.refused/5`): in
  each pipeline whose id is in `ids`, every body step but an any-phase one
  fails with that error (`body_too_large`, status 413 or 502), so its
  policy, a try or On error decides what the client gets; every other
  pipeline runs as for `unheld:`.

  `body` is a binary or a `Pipelines.Body` handle, and the result's `body`
  (and the request body kept for the response) comes back in the form
  given. A file-backed body is read in the step's own process, never in
  the caller's (`invoke/4`), and comes back as the same handle when no
  step changed it. A step whose plugin says `body_handles?/1` gets its
  body and its view's bodies as `Pipelines.Body` handles, never read.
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

    result =
      run_phase(pipelines, phase, exchange, fn frame ->
        Map.merge(frame, %{
          body: Body.wrap(body),
          content_type: content_type,
          unheld: unheld,
          bodiless?: bodiless?,
          refused: refused
        })
      end)

    result = %{result | body: result.body |> client_body(phase) |> in_form(body)}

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
  stream (`ReactiveProxy.Plugin.streams/2`), and on the request side no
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

      Enum.any?(pipelines, &waiting_choice?(&1, phase)) ->
        {:hold, "a choice waits for the body"}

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
  waiting for the body is not counted), by its key (`stream_outcomes/2`).
  `{:error, failure}` when a filter cannot finish (a body that ended early).
  """
  @spec stream_finish([stream_filter()]) ::
          {binary(), %{term() => map()}} | {:error, stream_failure()}
  def stream_finish(filters) do
    filters
    |> Enum.reduce_while({[], <<>>}, fn filter, {summaries, input} ->
      with {mid, filter} <- feed(filter, input),
           {:ok, last, summary, finish_us} <- finish_filter(filter) do
        last = filter |> client_piece(last) |> IO.iodata_to_binary()

        summary =
          Map.merge(summary, %{
            bytes_in: filter.bytes_in,
            bytes_out: filter.bytes_out + byte_size(last),
            time_us: filter.time_us + finish_us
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

  # A streamed step's time is its filter's (`stream_init/2`, every chunk and
  # `stream_finish/1`), which replaces the time it took to plan.
  def stream_outcomes(%{stream_key: key} = outcome, summaries) do
    summary = Map.get(summaries, key, %{})

    outcome
    |> Map.delete(:stream_key)
    |> Map.update!(:summary, &Map.merge(&1, summary))
    |> put_time(Map.get(summary, :time_us))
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
    {us, result} = :timer.tc(fn -> filter.module.stream_chunk(input, filter.state) end)

    case result do
      {:ok, out, state} ->
        out = IO.iodata_to_binary(out)

        {out,
         %{
           filter
           | state: state,
             bytes_in: filter.bytes_in + byte_size(input),
             bytes_out: filter.bytes_out + byte_size(out),
             time_us: filter.time_us + us
         }}

      {:error, type, message} ->
        {:error, stream_failure(filter, type, message)}
    end
  end

  defp finish_filter(filter) do
    {us, result} = :timer.tc(fn -> filter.module.stream_finish(filter.state) end)

    case result do
      {:ok, last, summary} -> {:ok, last, summary, us}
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

  # The phases after the request head run over every applied pipeline in
  # cascade order, sharing the exchange.
  defp run_phase(pipelines, phase, exchange, init) do
    section = if phase in [:response, :response_body], do: :on_send, else: :on_receive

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
            |> new_frame(phase, section, acc.ex)
            |> Map.merge(%{msg: acc.msg, body: acc.body, content_type: acc.content_type})
            |> Map.merge(Map.take(acc, [:unheld, :bodiless?, :refused]))

          {status, value, frame} = walk(section_nodes(pipeline, phase), frame)

          acc = %{
            acc
            | msg: frame.msg,
              body: frame.body,
              content_type: frame.content_type,
              ex: put_frame_vars(frame.ex, frame),
              per: [Enum.reverse(frame.outcomes) | acc.per],
              status: status,
              value: value,
              failing: if(status != :cont, do: index)
          }

          {acc, status != :cont}
      end)

    per = Enum.reverse(acc.per)
    per = per ++ List.duplicate([], length(pipelines) - length(per))

    exchange = if phase == :response, do: %{acc.ex | response: acc.msg}, else: acc.ex

    result = %Result{
      status: acc.status,
      message: acc.msg,
      body: acc.body,
      content_type: acc.content_type,
      outcomes: per,
      exchange: exchange
    }

    case acc.status do
      :cont ->
        result

      :respond ->
        summary = phase_summary(:respond, acc.value, nil, Enum.at(pipelines, acc.failing), result)
        stop(%{result | answer: acc.value}, summary)

      :error ->
        candidates = pipelines |> Enum.take(acc.failing + 1) |> Enum.reverse()
        current = if phase == :response, do: acc.msg, else: acc.body
        handled = handle_error(candidates, acc.value, phase, current, exchange)
        per = add_handler_outcomes(per, pipelines, handled)
        result = %{result | outcomes: per}

        case handled.summary do
          %{status: :respond, answer: answer} = summary ->
            stop(%{result | status: :respond, answer: answer, error: acc.value}, summary)

          summary ->
            {request, failing} = phase_heads(phase, acc.msg, exchange)
            summary = with_fail_closed_type(summary, request, failing, acc.content_type)
            stop(%{result | error: acc.value}, summary)
        end
    end
  end

  # The request and the head of the message that failed, in a phase
  # `run_phase/4` runs (the request head's failures get theirs in
  # `finish_cascade/2`): the response head's own message, a body phase's
  # head from the exchange.
  defp phase_heads(:request_body, _msg, exchange), do: {exchange.request, exchange.request}
  defp phase_heads(:response, msg, exchange), do: {exchange.request, msg}
  defp phase_heads(:response_body, _msg, exchange), do: {exchange.request, exchange.response}

  # An error stop names the content type its fail-closed answer takes.
  defp with_fail_closed_type(%{status: :error} = summary, request, failing, content_type),
    do: Map.put(summary, :fail_closed_type, fail_closed_type(request, failing, content_type))

  defp with_fail_closed_type(summary, _request, _failing, _content_type), do: summary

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
    %{
      status: status,
      answer: answer,
      error: error,
      pipeline_id: pipeline && pipeline_id(pipeline),
      step_id: answering_step(List.flatten(result.outcomes)),
      handled_by: nil
    }
  end

  # The step that answered: the last Respond among `outcomes`, in order.
  defp answering_step(outcomes) do
    outcomes
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{outcome: :responded, id: id} -> id
      _ -> nil
    end)
  end

  defp add_handler_outcomes(per, _pipelines, %{handled_by: nil}), do: per

  defp add_handler_outcomes(per, pipelines, %{handled_by: handler_id, outcomes: outcomes}) do
    pipelines
    |> Enum.zip(per)
    |> Enum.map(fn {pipeline, outs} ->
      if pipeline_id(pipeline) == handler_id, do: outs ++ outcomes, else: outs
    end)
  end

  # ── On error ───────────────────────────────────────────────────────────

  @doc """
  Handles an error no try caught: runs the On error section of the first
  of `candidates` (the failing pipeline, then the earlier applied ones in
  reverse cascade order) that has one, in `phase`, on `current` (the
  request or response head, or the body in a body phase), with the error
  readable. Returns `%{summary, outcomes, handled_by}`: `summary` is the
  stop the codec acts on (`status: :respond` with the answer, or `:error`
  with the error: fail closed), `outcomes` On error's, `handled_by` the
  pipeline that ran it (nil when none has one).

  An error inside On error, or an On error that does not answer, leaves
  the original error.
  """
  @spec handle_error([map()], Error.t(), phase(), term(), exchange()) :: map()
  def handle_error(candidates, %Error{} = error, phase, current, exchange) do
    direction = if phase in [:request, :request_body], do: :request, else: :response

    case Enum.find(candidates, &(on_error_nodes(&1, direction) != [])) do
      nil ->
        %{summary: error_summary(error, nil), outcomes: [], handled_by: nil}

      handler ->
        run_on_error(handler, error, phase, direction, current, exchange)
    end
  end

  defp on_error_nodes(pipeline, direction) do
    case Map.get(pipeline, :on_error) do
      %{^direction => nodes} -> List.wrap(nodes)
      _none -> []
    end
  end

  defp run_on_error(handler, error, phase, direction, current, exchange) do
    exchange = normalize_exchange(exchange)
    budget_key = {pipeline_id(handler), :on_error}

    frame =
      handler
      |> new_frame(phase, :on_error, %{exchange | error: error})
      |> Map.merge(%{handler?: true, budget_key: budget_key})
      |> put_current(phase, current)

    {status, value, frame} = walk(on_error_nodes(handler, direction), frame)
    outcomes = Enum.reverse(frame.outcomes)
    handler_id = pipeline_id(handler)

    summary =
      case status do
        # `step_id` is On error's step that answered, not the step that
        # failed: that one is the error's own (`error.step_id`).
        :respond ->
          %{
            status: :respond,
            answer: value,
            error: error,
            pipeline_id: error.pipeline_id,
            step_id: answering_step(outcomes),
            handled_by: handler_id
          }

        :error ->
          Logger.error(
            "Pipeline #{inspect(Map.get(handler, :name))} (#{handler_id}) On error failed " <>
              "while handling #{error.type} from step #{inspect(error.step_id)}: " <>
              "#{value.type}: #{value.message}"
          )

          error_summary(error, handler_id)

        :cont ->
          error_summary(error, handler_id)
      end

    %{summary: summary, outcomes: outcomes, handled_by: handler_id}
  end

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
  An upstream failure reaches On error (FR-097): `type` is `connection`,
  `tls`, `timeout` or `unavailable`, `status` the status the proxy would
  answer with. On error runs in the response phase, starting from the last
  applied pipeline, with an empty response. Returns `{:respond, answer,
  handled}` when it answered, else `{:none, handled}`; `handled` as
  `handle_error/5` returns it (`outcomes`, `handled_by`).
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

    case handle_error(Enum.reverse(pipelines), error, :response, response, exchange) do
      %{summary: %{status: :respond, answer: answer}} = handled -> {:respond, answer, handled}
      handled -> {:none, handled}
    end
  end

  # ── the walk ───────────────────────────────────────────────────────────

  defp new_frame(pipeline, phase, section, exchange) do
    %{
      pipeline: pipeline,
      phase: phase,
      section: section,
      msg: nil,
      body: nil,
      content_type: nil,
      ex: normalize_exchange(exchange),
      directives: %{},
      outcomes: [],
      scope: pipeline_id(pipeline) || "",
      budget_key: pipeline_id(pipeline),
      deadline_ms: Map.get(pipeline, :deadline_ms) || @default_deadline_ms,
      handler?: false
    }
  end

  # `{status, value, frame}`: `:cont` (value nil), `:respond` (the answer)
  # or `:error` (the `Error`).
  defp walk([], frame), do: {:cont, nil, frame}

  defp walk([node | rest], frame) do
    case visit(node, frame) do
      {:cont, frame} -> walk(rest, frame)
      {:respond, answer, frame} -> {:respond, answer, frame}
      {:error, error, frame} -> {:error, error, frame}
    end
  end

  defp walk_result({:cont, _value, frame}), do: {:cont, frame}
  defp walk_result({:respond, answer, frame}), do: {:respond, answer, frame}
  defp walk_result({:error, error, frame}), do: {:error, error, frame}

  defp visit(%{type: :choice} = node, frame), do: visit_choice(node, frame)
  defp visit(%{type: :try} = node, frame), do: visit_try(node, frame)
  defp visit(step, frame), do: visit_step(step, frame)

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

    list |> walk(frame) |> walk_result()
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

    %{request: request, response: response, vars: frame_vars(frame), error: frame.ex.error}
  end

  defp visit_try(%{disabled: true} = node, frame),
    do: {:cont, record_container(frame, node, :disabled, %{})}

  defp visit_try(node, frame) do
    case walk(node.steps, frame) do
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
        handling = %{frame | ex: %{frame.ex | error: error}, handler?: true}

        case walk(handler.steps, handling) do
          {:cont, _value, frame} ->
            frame = restore(frame, saved)
            if handler.then == :propagate, do: {:error, error, frame}, else: {:cont, frame}

          {:respond, answer, frame} ->
            {:respond, answer, restore(frame, saved)}

          {:error, own_error, frame} ->
            {:error, own_error, restore(frame, saved)}
        end
    end
  end

  defp restore(frame, {error, handler?}),
    do: %{frame | ex: %{frame.ex | error: error}, handler?: handler?}

  defp record_container(frame, node, outcome, extra) do
    entry =
      Map.merge(
        %{
          id: node.id,
          path: node.path,
          section: frame.section,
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
            frame.section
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
      |> with_tenant_vars(step, frame)

    # Before the step's outcome: a step that failed half-way may have
    # written what it meant to.
    frame = note_secret_parts(frame, step, context)
    context = Map.put(context, :secrets, frame.ex.secrets)

    started = System.monotonic_time(:microsecond)
    {outcome, called_us} = step |> call_step(context, frame) |> pop_called_us()
    elapsed_us = System.monotonic_time(:microsecond) - started

    # A call step's callee charged its own steps to the same budget, and
    # so did the pipelines a script called (`pipeline.call`).
    charged_us = if Map.get(step, :call?) == true, do: 0, else: elapsed_us - called_us
    frame = charge(frame, charged_us)

    outcome
    |> charge_outcome(charged_us)
    |> overrun(step, frame, elapsed_us, timeout_ms, time_left_ms)
    |> settle(step, frame, time_left_ms < timeout_ms, charged_us)
  end

  # The request phase runs provisionally while `Pipelines.BodyMatch` decides
  # from the head whether the body must be read: its result may be thrown
  # away and the phase run again on the body (FR-057).
  defp provisional?(%{phase: :request, msg: %{body_match: :assumed}}), do: true
  defp provisional?(_frame), do: false

  defp pop_called_us({:applied, frame, %{called_us: us} = out}),
    do: {{:applied, frame, Map.delete(out, :called_us)}, us}

  defp pop_called_us(outcome), do: {outcome, 0}

  # The step's own time goes on its outcome (`time_us`) as well as off the
  # budget: what it charged, so a call step records 0 and the steps it
  # called record theirs, and a script's `pipeline.call`s are not counted
  # twice. Summing every outcome of an exchange therefore gives its step
  # time (`Pipelines.StepOutcomes.step_time/1`).
  defp charge_outcome({:applied, frame, out}, us),
    do: {:applied, charge(frame, us), Map.put(out, :time_us, us)}

  defp charge_outcome({:skip, frame, out}, us),
    do: {:skip, charge(frame, us), Map.put(out, :time_us, us)}

  defp charge_outcome({:respond, answer, frame, out}, us),
    do: {:respond, answer, charge(frame, us), Map.put(out, :time_us, us)}

  defp charge_outcome({:failed, error, frame}, us), do: {:failed, error, charge(frame, us)}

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

  defp settle({:failed, %Error{type: "timeout"} = error, _frame}, step, frame, true, us),
    do: fail_step(step, frame, %{error | type: "deadline"}, us)

  defp settle({:failed, error, _frame}, step, frame, _budget_bound?, us),
    do: fail_step(step, frame, error, us)

  # A failed step is logged, emitted and recorded; under `continue` the walk
  # goes on with the frame as it was before the step. `time_us` is the time
  # it ran, nil for a step that never started (the deadline was spent).
  defp fail_step(step, frame, %Error{} = error, time_us \\ nil) do
    log_failure(step, frame, error)

    out =
      step
      |> outcome(frame, :failed, %{}, error.message)
      |> Map.put(:error_type, error.type)
      |> put_time(time_us)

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
  # The body and the bodies in the step's view are `Pipelines.Body` handles
  # until here: they are read where the step runs (`run_materialized/3`),
  # and a file-backed one always runs the step in a task, so the exchange's
  # process never holds a spooled body. A step whose plugin says
  # `body_handles?/1` (the Request step) gets them as handles, unread: it
  # reads what it needs itself (`Plugins.Location.read/2`).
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
      Task.Supervisor.async_nolink(ReactiveProxy.TaskSupervisor, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        if heap, do: limit_heap(heap)
        run_caught(step, phase, args)
      end)

    case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:raised, kind, reason, stacktrace}} ->
        # Raised, thrown or exited in the task: re-raised here, so the
        # caller reports it as it reports an inline step's.
        :erlang.raise(kind, reason, stacktrace)

      {:ok, {:returned, result}} ->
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
      do: Sandbox.max_heap_words(size),
      else: nil
  end

  defp heap_limit_words(_step, _phase, _args), do: nil

  defp kept_request_bytes(:response_body, [_opts, %{view: %{request_body: body}}])
       when Body.is_body(body),
       do: Body.size(Body.wrap(body))

  defp kept_request_bytes(_phase, _rest), do: 0

  @doc """
  Calls a plugin's phase callback. A tenant-variable reference that does
  not resolve (`Pipelines.UnresolvedVariableError`, raised wherever the plugin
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
  # what the preview saves (`Pipelines.StepOutputs.entry/2`), and the
  # plugin's `record` leaves the extras. A dry-run step with a saved output
  # writes the saved writes, and its summary carries `saved_output`, what
  # the preview shows of it, stale when the call it resolves now differs.
  defp outside(result, %{side_effect?: true} = step, %{play?: true}),
    do: played(result, step)

  defp outside(result, %{side_effect?: true, saved: %{} = entry}, %{dry_run?: true} = context),
    do: with_saved(result, entry, Map.get(context, :tenant_id))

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

  defp with_saved({:cont, message, %{} = extras}, entry, tenant_id) do
    summary = Map.get(extras, :summary, %{})
    {writes, summary} = saved_writes(entry, summary, tenant_id)
    extras = Map.put(extras, :summary, summary)
    {:cont, message, if(writes == [], do: extras, else: Map.put(extras, :writes, writes))}
  end

  defp with_saved({:ok, body, %{} = summary}, entry, tenant_id) do
    {writes, summary} = saved_writes(entry, summary, tenant_id)
    if writes == [], do: {:ok, body, summary}, else: {:ok, body, summary, %{writes: writes}}
  end

  defp with_saved(result, _entry, _tenant_id), do: result

  defp saved_writes(entry, summary, tenant_id) do
    shown = StepOutputs.shown(entry, summary, tenant_id)

    case StepOutputs.writes(entry) do
      {:ok, writes} -> {writes, Map.put(summary, :saved_output, shown)}
      _not_kept -> {[], Map.put(summary, :saved_output, shown)}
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

  defp applied_head(step, frame, new_message, extras) do
    {frame, calls} = adopt_calls(frame, extras)

    step
    |> applied_head_writes(frame, new_message, extras)
    |> put_calls(calls)
  end

  defp applied_head_writes(step, frame, new_message, extras) do
    summary = Map.get(extras, :summary, %{})
    directives = merge_step_directives(extras, frame.directives, frame.phase)

    case Map.get(extras, :writes, []) do
      [] ->
        {:applied, %{frame | msg: new_message, directives: directives},
         outcome(step, frame, :applied, summary, nil)}

      writes ->
        case write_all(with_limits(head_view(frame, new_message), frame), writes, frame.phase) do
          {:ok, view} ->
            frame = from_head_view(%{frame | directives: directives}, view)
            applied = outcome(step, frame, :applied, summary, nil)
            {:applied, frame, with_vars(applied, view.vars)}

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
  end

  defp from_head_view(%{phase: :request} = frame, view),
    do: %{frame | msg: put_vars(view.request, view.vars)}

  defp from_head_view(%{phase: :response} = frame, view),
    do: %{frame | msg: view.response, ex: %{frame.ex | vars: view.vars}}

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
  # write resolves (`Pipelines.WireSecrets`).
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
  end

  # Planning a streamed body (`plan_body/4`): a step that streams adds its
  # filter, the first that holds marks the plan held, and every step after
  # that is skipped rather than run.
  defp call_body(step, context, %{ex: %{stream_plan: plan}} = frame) when is_list(plan),
    do: call_plan_body(step, context, frame, plan)

  defp call_body(step, _context, %{ex: %{stream_plan: {:hold, _reason}}} = frame),
    do: {:skip, frame, outcome(step, frame, :skipped, %{reason: "the body is held"}, nil)}

  # A body over the limit of a pipeline that refuses it: every body step of
  # that pipeline but an any-phase one fails with the refusal, so the step's
  # policy, a try or On error decides what the client gets. Every other
  # pipeline's steps run as for a body that was not held.
  defp call_body(step, context, %{refused: %{} = refused} = frame) do
    if refusing?(frame, refused) and Map.get(step, :any_phase?) != true,
      do:
        {:failed, step_error(step, frame, refused.type, refused.message, refused.status), frame},
      else: call_unheld(step, context, frame, Map.get(frame, :unheld))
  end

  # A body the codec could not hold: a step that answers or fails where the
  # walk reaches it runs, and so does a step that requires the body, unless
  # the message has none by the protocol; every other step is skipped.
  defp call_body(step, context, %{unheld: reason} = frame) when is_binary(reason),
    do: call_unheld(step, context, frame, reason)

  defp call_body(step, context, frame), do: call_held_body(step, context, frame)

  defp call_plan_body(step, context, frame, plan) do
    case Map.get(step, :streams?) || ReactiveProxy.Plugin.streams(step.module, step.opts) do
      true ->
        context =
          context
          |> Map.put(:content_type, frame.content_type)
          |> with_view(step, fn -> body_view(frame, nil) end)

        {us, started} =
          :timer.tc(fn -> apply_plugin(step.module, :stream_init, [step.opts, context]) end)

        planned(started, step, frame, plan, us)

      {:holds, reason} ->
        label = "step #{Map.get(step, :id) || Map.get(step, :path)} (#{step.plugin})"
        frame = put_stream_plan(frame, {:hold, "#{label}: #{reason}"})
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}
    end
  end

  # `init_us`: the time `stream_init/2` took, the first part of the step's
  # `time_us` (`stream_finish/1` adds the rest).
  defp planned({:ok, first, state}, step, frame, plan, init_us),
    do: plan_filter(step, frame, plan, first, state, init_us)

  defp planned({:ok, first, state, %{content_type: type}}, step, frame, plan, init_us) do
    case ReactiveProxy.Plugin.check_content_type(type) do
      :ok ->
        plan_filter(step, %{frame | content_type: type}, plan, first, state, init_us)

      {:error, reason} ->
        {:failed, step_error(step, frame, "invalid_content_type", reason), frame}
    end
  end

  defp planned({:error, type, message}, step, frame, _plan, _init_us),
    do: {:failed, step_error(step, frame, type, message), frame}

  defp planned({:skip, reason}, step, frame, _plan, _init_us),
    do: {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

  defp plan_filter(step, frame, plan, first, state, init_us) do
    filter = %{
      # Unique by construction: it ties the filter's summary back to its
      # outcome (`stream_outcomes/2`) whatever the step's path.
      key: make_ref(),
      module: step.module,
      first: first,
      state: state,
      bytes_in: 0,
      bytes_out: 0,
      time_us: init_us,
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
  holds no body (`run_body/6`'s `unheld:`): a step of the section runs in
  that phase and either requires the body (`requires_body?/2`) or answers or
  fails wherever the walk reaches it (Respond, Fail). With `bodiless: true`
  (the message has no body by the protocol) only the latter count.
  """
  @spec runs_unheld?([pipeline()], :request_body | :response_body, keyword()) :: boolean()
  def runs_unheld?(pipelines, phase, opts \\ [])

  def runs_unheld?(pipelines, phase, opts) when is_list(pipelines) do
    bodiless? = Keyword.get(opts, :bodiless, false) == true

    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(section_steps(pipeline, phase), fn step ->
        asks_for?(step, phase) and
          (Map.get(step, :any_phase?) == true or (not bodiless? and body_required?(step)))
      end) or waiting_choice?(pipeline, phase)
    end)
  end

  def runs_unheld?(_pipelines, _phase, _opts), do: false

  # Whether a section holds a choice that waits for the body: it is decided
  # only in the body phase, which must run for it (held or not) and cannot
  # stream past it.
  defp waiting_choice?(pipeline, phase) when phase in [:request_body, :response_body] do
    pipeline |> section_nodes(phase) |> Enum.any?(&waits_within?/1)
  end

  defp waiting_choice?(_pipeline, _phase), do: false

  defp waits_within?(%{type: :choice, waits?: true}), do: true

  defp waits_within?(%{type: :choice} = node),
    do: Enum.any?(Enum.flat_map(node.branches, & &1.steps) ++ node.otherwise, &waits_within?/1)

  defp waits_within?(%{type: :try} = node),
    do: Enum.any?(node.steps ++ Enum.flat_map(node.catches, & &1.steps), &waits_within?/1)

  defp waits_within?(_step), do: false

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

      {:ok, new_body, %{} = summary, %{} = extras}
      when Body.is_body(new_body) ->
        applied_body(step, frame, Body.wrap(new_body), summary, extras)

      {:skip, reason} ->
        {:skip, frame, outcome(step, frame, :skipped, %{reason: reason}, nil)}

      {:respond, answer, %{} = extras} ->
        responded(step, frame, answer, extras)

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
    case ReactiveProxy.Plugin.check_content_type(value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, "invalid_result", "invalid content type: #{reason}"}
    end
  end

  defp body_writes(step, frame, new_body, new_type, [], summary),
    do:
      {:ok, %{frame | body: new_body, content_type: new_type},
       outcome(step, frame, :applied, summary, nil)}

  defp body_writes(step, frame, new_body, new_type, writes, summary) do
    case write_all(with_limits(body_view(frame, new_body), frame), writes, frame.phase) do
      {:ok, view} ->
        ex = %{frame.ex | vars: view.vars, request: view.request, response: view.response}
        body = view |> Map.fetch!(body_key(frame.phase)) |> Body.wrap()
        frame = %{frame | body: body, content_type: new_type, ex: ex}
        applied = outcome(step, frame, :applied, summary, nil)
        {:ok, frame, with_vars(applied, view.vars)}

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
  and a one-line value, a binary body, and an optional content type
  (`ReactiveProxy.Plugin.check_content_type/1`). Returns the answer in the
  shape the codecs serve (`%{status, headers, body, content_type}`, headers
  a list), or `{:error, reason}`.
  """
  @spec check_answer(term()) :: {:ok, Result.answer()} | {:error, String.t()}
  def check_answer(%{status: status} = answer) when is_integer(status) and status in 100..599 do
    headers = answer |> Map.get(:headers, []) |> Enum.to_list()
    body = Map.get(answer, :body) || <<>>
    content_type = Map.get(answer, :content_type)

    with :ok <- check_headers(headers),
         :ok <- if(is_binary(body), do: :ok, else: {:error, "the body is not a binary"}),
         :ok <-
           if(is_nil(content_type),
             do: :ok,
             else: ReactiveProxy.Plugin.check_content_type(content_type)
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
      | outputs: present(Map.get(extra, :outputs)),
        header_vars: present(Map.get(extra, :header_vars)),
        request: present(Map.get(extra, :request)),
        response: present(Map.get(extra, :response))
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

  # ── pipeline calls ─────────────────────────────────────────────────────

  # A call step runs the callee's section for the current side on the
  # current message and exchange, one level deeper, on the caller's budget.
  defp call_pipeline(step, _context, frame) do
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
      case CallTargets.fetch(tenant_of(frame), callee_id) do
        {:ok, callee} ->
          run_callee(step, callee, frame, depth)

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

  # Whether this is the first phase the Call step runs in on this side of
  # the exchange: the callee's phase-neutral steps run then, and only then.
  # Kept with the choices' decisions, which outlive a phase.
  defp call_entry(step, section, frame) do
    key = "call-entry:#{section}:#{frame.scope}>#{Map.get(step, :path)}"

    case Map.fetch(frame.ex.decisions, key) do
      {:ok, phase} ->
        {phase == Atom.to_string(frame.phase), frame}

      :error ->
        decisions = Map.put(frame.ex.decisions, key, Atom.to_string(frame.phase))
        {true, %{frame | ex: %{frame.ex | decisions: decisions}}}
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

  defp tenant_of(frame) do
    Map.get(frame.pipeline, :tenant_id) ||
      get_in(frame, [:ex, :request, :tenant_id])
  end

  defp run_callee(step, callee, frame, depth) do
    section = if(frame.phase in [:request, :request_body], do: :on_receive, else: :on_send)
    {entry?, frame} = call_entry(step, section, frame)

    sub =
      %{
        frame
        | pipeline: callee,
          section: section,
          outcomes: [],
          scope: "#{frame.scope}>#{Map.get(step, :path)}",
          handler?: false,
          ex: %{frame.ex | call_depth: depth + 1}
      }
      |> Map.put(:call_entry?, entry?)

    {status, value, sub} = walk(section_nodes(callee, frame.phase), sub)

    calls = Enum.reverse(sub.outcomes)

    frame = %{
      frame
      | msg: sub.msg,
        body: sub.body,
        content_type: sub.content_type,
        directives: merge_directives([frame.directives, sub.directives]),
        ex: %{sub.ex | call_depth: depth}
    }

    summary = %{pipeline_id: pipeline_id(callee), pipeline_name: Map.get(callee, :name)}

    case status do
      :cont ->
        {:applied, frame, outcome(step, frame, :called, summary, nil) |> Map.put(:calls, calls)}

      :respond ->
        {:respond, value, frame,
         outcome(step, frame, :called, summary, nil) |> Map.put(:calls, calls)}

      :error ->
        # The callee's failure is the calling step's (FR-072); its outcomes
        # stay nested under the call.
        frame =
          record(
            frame,
            outcome(step, frame, :called, summary, value.message) |> Map.put(:calls, calls)
          )

        # Its type, message and status stay; it is the calling step's.
        error = %{value | step_id: Map.get(step, :id), pipeline_id: pipeline_id(frame.pipeline)}
        {:failed, error, frame}
    end
  end

  # ── pipeline.call from a script ────────────────────────────────────────

  # What a step's context offers for `pipeline.call` (`Plugins.Script`):
  # `run.(target, state, time_left_ms)` runs pipeline `target` (an id or a
  # name of the tenant) as a call step would, on the frame the step started
  # with plus what earlier calls wrote (`state`), within the step's time
  # left (the callee's steps see no more budget than that), and returns
  # `{reply, state}`; the
  # reply is `{:ok, %{view: view, current: current}}` (the exchange view
  # after the call and the phase's message or body, plus, in a body phase,
  # `content_type`, the body's as the callee left it) or `{:error, type,
  # message}`. The plugin hands the final state back as `:calls_state` in
  # its result's extras, and the step goes on from that frame.
  defp call_handler(%{call?: true}, _frame), do: nil

  defp call_handler(step, frame) do
    %{
      state: %{frame: frame, outs: [], called_us: 0},
      run: fn target, state, time_left_ms -> lua_call(step, target, state, time_left_ms) end
    }
  end

  defp lua_call(step, target, %{frame: frame} = state, time_left_ms) do
    started = System.monotonic_time(:microsecond)
    calling = Map.put(step, :opts, %{pipeline_id: target})
    budget = budget_left(frame)
    cap = min(budget, time_left_ms * 1000)

    result =
      calling
      |> call_pipeline(nil, put_budget(%{frame | outcomes: []}, cap))
      |> restore_budget(budget, cap)

    us = System.monotonic_time(:microsecond) - started
    state = %{state | called_us: state.called_us + us}

    case result do
      {:applied, sub, out} ->
        sub = %{sub | outcomes: frame.outcomes}
        {{:ok, call_view(sub)}, %{state | frame: sub, outs: [out | state.outs]}}

      {:respond, _answer, sub, out} ->
        sub = %{sub | outcomes: frame.outcomes}

        {{:error, "invalid_result",
          "pipeline #{inspect(target)} answered the request; a script's pipeline.call " <>
            "cannot answer (use a Call step)"}, %{state | frame: sub, outs: [out | state.outs]}}

      {:failed, error, sub} ->
        outs = Enum.reverse(sub.outcomes) ++ state.outs
        sub = %{sub | outcomes: frame.outcomes}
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
  defp adopt_calls(_frame, %{calls_state: %{frame: called, outs: outs, called_us: us}}),
    do: {called, {Enum.reverse(outs), us}}

  defp adopt_calls(frame, _extras), do: {frame, nil}

  defp put_calls(result, nil), do: result

  defp put_calls({:applied, frame, out}, {outs, us}),
    do: {:applied, frame, out |> Map.put(:calls, outs) |> Map.put(:called_us, us)}

  defp put_calls(result, _calls), do: result

  @doc """
  Runs pipeline `target` (an id, or a name of the tenant) of the
  exchange's tenant on `message` within `exchange`, as a call step does,
  in `phase`: the callee's On receive in the request phases, On send
  in the response phases. For Lua's `pipeline.call` (`Plugins.Script`).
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
      |> new_frame(phase, :on_receive, exchange)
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
            run_callee(step, callee, frame, depth)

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
  # phase's direction may write; the first refusal or failure is the
  # step's.
  defp write_all(view, writes, phase) when is_list(writes) do
    direction = if phase in [:request, :request_body], do: :request, else: :response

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

  defp write_all(_view, other, _phase), do: {:error, "invalid writes #{inspect(other, limit: 3)}"}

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
  defp licensed?(%{feature: feature}), do: ReactiveProxy.Licensing.feature_enabled?(feature)
  defp licensed?(%{module: module}), do: Plugins.licensed?(module)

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
    Logger.error(
      "Pipeline #{inspect(step.pipeline_name)} (#{step.pipeline_id}) " <>
        "step #{label(step.path, step.step_id, step.plugin)} failed in #{step.phase} " <>
        "for exchange #{step.exchange_id || "unknown"}: #{error.type}: #{error.message}",
      exch_id: step.exchange_id,
      trace_id: Map.get(step, :trace_id)
    )

    :telemetry.execute(
      [:reactive_proxy, :pipelines, :step, :error],
      %{count: 1},
      %{
        plugin: step.plugin,
        step_id: step.step_id,
        path: step.path,
        pipeline_id: step.pipeline_id,
        tenant_id: step.tenant_id,
        phase: step.phase,
        error_type: error.type,
        exchange_id: step.exchange_id
      }
    )
  end

  defp record(frame, outcome), do: %{frame | outcomes: [outcome | frame.outcomes]}

  defp put_time(outcome, us) when is_integer(us), do: Map.put(outcome, :time_us, us)
  defp put_time(outcome, _none), do: outcome

  defp outcome(step, frame, outcome, summary, error) do
    base = %{
      plugin: step.plugin,
      outcome: outcome,
      summary: summary,
      error: error,
      path: Map.get(step, :path),
      section: frame.section,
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
  def pipeline_id(pipeline), do: Map.get(pipeline, :id) || Map.get(pipeline, :pipeline_id)

  defp pipeline_identity(pipeline) do
    %{
      tenant_id: Map.get(pipeline, :tenant_id),
      pipeline_id: pipeline_id(pipeline),
      pipeline_name: Map.get(pipeline, :name) || Map.get(pipeline, :pipeline_name)
    }
  end
end
