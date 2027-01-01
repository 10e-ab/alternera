defmodule Alternera.Pipelines.Runner.Prepare do
  @moduledoc """
  Turns a pipeline's stored lists into the prepared form `Pipelines.Runner`
  walks. Called once per pipeline, by the interpreted cache
  (`Pipelines.Engine`), the compiler (`Pipelines.Compiler`, which embeds
  the result as a literal), a pipeline call's target (`Pipelines.CallTargets`)
  and the editor's checks; `Runner.prepare/2` and the other public
  functions of this module are reachable from `Runner` by the same names.

  A prepared step is

      %{plugin: plugin_id, id: String.t() | nil, path: String.t(),
        section: atom, module: module | nil, opts: term,
        error: [String.t()] | nil, skipped: [String.t()],
        contexts: %{phase => context}, needs: [phase], disabled: boolean,
        policy: :fail | :continue, timeout_ms: pos_integer,
        any_phase?: boolean, stoppable?: boolean}

  and a prepared container `%{type: :choice | :try, id, path, disabled,
  …}` with its lists prepared the same way. Everything is plain data, so
  the compiler embeds it as a literal. A step's side is its section: its
  settings carry no `direction`, and `prepare/2` injects it for the
  plugins that take one (`directional: true` in `use Alternera.Plugin`):
  `request` in Before, `answer` among the Implementation's own steps (they
  may write the response they make), `response` in After
  (`side_direction/2`).

  Stored settings are loaded leniently (the plugin's `load/1`): an entry
  the plugin cannot use is skipped and named in `skipped`, logged once
  here, and every outcome of the step carries the names as
  `skipped_entries`. A disabled step is prepared as `disabled: true`
  without its plugin being looked up. A step whose plugin is not
  installed, refuses its settings, or whose `load/1` raised is prepared
  with an `error` and never runs (`:unavailable`).

  `prepare/2` also collects what the pipeline's steps read of each
  other's outputs (`step_refs/1`, `with_step_reads/2`), so the runner
  keeps only the outputs a later step reads, and marks the steps a
  `choice` or a cache strands on the head (`stranded_reason/0`).

  Nothing here runs a step. The runtime's reading of the prepared form
  (its scopes, contexts and recorded outputs) stays in `Runner`.
  """

  require Logger
  alias Alternera.JsonSchema
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Fill
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SchemaRegistry.Closure
  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.Sections
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepAnalysis
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.Store.CacheKey
  alias Alternera.Pipelines.Store.ResponseLookup
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.VarRefs
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Signature
  alias Alternera.Plugin.StepOutputs

  @type phase :: :request | :response | :request_body | :response_body

  @type prepared_step :: %{
          required(:plugin) => String.t() | nil,
          required(:id) => String.t() | nil,
          required(:module) => module() | nil,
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
          required(:flow) => prepared_flow(),
          required(:on_error) => %{request: [prepared_node()], response: [prepared_node()]},
          optional(:cache_version) => String.t(),
          optional(:handle_steps) => %{request: boolean(), response: boolean()}
        }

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
  @spec prepare(map() | [map()] | nil, Runner.identity()) :: prepared_sections()
  def prepare(lists, identity \\ %{})
  def prepare(nil, identity), do: prepare(%{}, identity)

  def prepare(steps, identity) when is_list(steps),
    do: prepare(Sections.split_flat(steps, continue: true), identity)

  def prepare(lists, identity) when is_map(lists),
    do: with_schema_lookup(identity, &prepare_lists(lists, &1))

  defp prepare_lists(lists, identity) do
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
      cache_version: identity.cache_version,
      handle_steps: %{
        request: handle_steps?(flow.request),
        response: handle_steps?(flow.response)
      }
    }
    |> with_step_reads(step_refs(lists))
    |> with_call_results()
  end

  # Whether a flow side has a step that takes its body as a handle
  # (`body_handles?`): without one the side's pipeline is never all-handle
  # (`Runner.handles_only?/2`), which the codec then learns per exchange
  # from this flag alone, with no walk of the steps.
  defp handle_steps?(nodes),
    do: nodes |> Node.steps_in() |> Enum.any?(&(Map.get(&1, :body_handles?) == true))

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
        is_map(node),
        StepAnalysis.response_cache?(Node.step_kind(node)) or Node.type(node) == :cache,
        id = Node.id(node),
        into: %{} do
      # A Response cache step keeps its key and store in its settings.
      response_settings = StepAnalysis.response_cache_settings(node)
      response_step? = response_settings != nil
      source = response_settings || Node.with_settings_inline(node)

      {id,
       %{
         key: node_get(source, "key") || CacheKey.default(),
         store: node_get(source, "store"),
         response?: response_step? or Flow.pivot_cache?(node)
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
  # keeps its default output on the frame (`result?`), which the runner
  # hands a step as every output read (`context.outputs_read`), so a
  # Request keeps its body to give it. The flow's own sides are not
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

  defp as_result(%{type: type} = node) when type in [:cache, :throttle, :circuit_breaker],
    do: %{node | steps: Enum.map(node.steps, &as_result/1)}

  defp as_result(%{plugin: _plugin} = step), do: Map.put(step, :result?, true)
  defp as_result(other), do: other

  # ── what the steps read of each other ─────────────────────────────────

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
        case step |> StepAnalysis.reads() |> StepOutputs.script_refs() do
          {:ok, pairs} -> pairs
          :unknown -> [:all]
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
  # `body` and `outputs` only then, and tells the step so
  # (`context.outputs_read`): a Request whose body is read keeps it instead
  # of releasing it unread.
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

  defp reads_in_node(%{type: type} = node, refs)
       when type in [:cache, :throttle, :circuit_breaker],
       do: %{node | steps: reads_in_nodes(node.steps, refs)}

  defp reads_in_node(%{} = step, refs) do
    case StepOutputs.read_of(refs, Map.get(step, :id)) do
      nil ->
        step

      read ->
        Map.put(step, :reads_of, read)
    end
  end

  defp reads_in_node(other, _refs), do: other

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

  # A phase-neutral step after a body step runs after it, in the body
  # phase (`neutral_follows?/3`), unless a step that stays on the head
  # reads what it writes: then it stays on the head too, so that step
  # still reads it. Which variables those are is known only once the
  # sides are prepared, so a preparation that finds a head step reading
  # one it did not hold for is redone, quietly, until none is found, and
  # then once more for real. Most pipelines are prepared once.
  @no_held %{request: MapSet.new(), response: MapSet.new()}

  defp prepare_sections(sections, identity) do
    hold(&prepare_sections(sections, &1, &2), &more_held/2, identity, @no_held)
  end

  # `once` prepared with what `more` finds held, redone (quietly) until it
  # finds no more, then once more with `identity`.
  defp hold(once, more, identity, held) do
    prepared = once.(identity, held)

    case more.(prepared, held) do
      nil -> prepared
      more_held -> once.(identity, settle_held(once, more, quiet(identity), more_held))
    end
  end

  defp settle_held(once, more, identity, held) do
    case more.(once.(identity, held), held) do
      nil -> held
      more_held -> settle_held(once, more, identity, more_held)
    end
  end

  # The variables the head steps marked `runs_before` read, per side, with
  # those already held; nil when they add none.
  defp more_held(prepared, held) do
    found = %{
      request: head_reads(prepared.request ++ prepared.call.request),
      response: head_reads(prepared.response ++ prepared.call.response)
    }

    if MapSet.subset?(found.request, held.request) and
         MapSet.subset?(found.response, held.response),
       do: nil,
       else: %{
         request: MapSet.union(held.request, found.request),
         response: MapSet.union(held.response, found.response)
       }
  end

  defp head_reads(steps) do
    for step <- Node.steps_in(steps),
        var <- Map.get(step, :head_reads, []),
        into: MapSet.new(),
        do: var
  end

  defp prepare_sections(sections, identity, held) do
    before = Flow.get(sections, :before)
    implementation = Flow.get(sections, :implementation)
    after_nodes = Flow.get(sections, :after)
    %{pivot: pivot} = Flow.split(sections)

    own = if pivot, do: [], else: implementation
    quiet = quiet(identity)
    # The pivot is dialed on the request head, so a phase-neutral step
    # whose variable it reads stays there (`neutral_follows?/3`).
    # An Implementation with a pivot holds it alone (in a Try or a cache).
    pivot_reads = if pivot, do: VarRefs.reads(implementation), else: []
    start = nothing_passed(pivot_reads, held.request)
    start_response = nothing_passed([], held.response)

    # One side's sections run as one list, so each starts from what the
    # ones before it passed: a step of the Implementation that reads what a
    # Before body step wrote waits for it in the body phase.
    {before_request, passed} =
      prepare_indexed(before, :before, :request, "request", identity, start)

    {own_answer, _passed} =
      prepare_indexed(own, :implementation, :request, "answer", identity, passed)

    {own_request, called} =
      prepare_indexed(own, :implementation, :request, "request", quiet, passed)

    {after_request, _passed} =
      prepare_indexed(after_nodes, :after, :request, "request", quiet, called)

    {after_response, _passed} =
      prepare_indexed(after_nodes, :after, :response, "response", identity, start_response)

    {before_response, passed} =
      prepare_indexed(before, :before, :response, "response", quiet, start_response)

    {own_response, passed} =
      prepare_indexed(own, :implementation, :response, "response", quiet, passed)

    {called_after, _passed} =
      prepare_indexed(after_nodes, :after, :response, "response", quiet, passed)

    %{
      request: before_request ++ own_answer,
      pivot: pivot && prepare_pivot(hd(implementation), identity),
      response: after_response,
      call: %{
        request: before_request ++ own_request ++ after_request,
        response: before_response ++ own_response ++ called_after
      }
    }
  end

  defp quiet(identity), do: Map.put(identity, :quiet_prepare, true)

  # A section's nodes at their stored positions, all on one side. Their
  # `section` is `:flow` (the pipeline's steps, as against On error); the
  # path names the stored section.
  # Returns them with what the walk passed, for the section after it.
  defp prepare_indexed(nodes, section, side, direction, identity, passed) do
    ctx = %{section: :flow, side: side, direction: direction, identity: identity}
    name = Atom.to_string(section)

    nodes
    |> Enum.with_index()
    |> Enum.map_reduce(passed, fn {node, index}, passed ->
      prepare_node(node, Node.child_path(name, nil, index), ctx, passed)
    end)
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
        {try_node, _} = prepare_try(node, path, ctx, nothing_passed())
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
    node = Node.with_settings_inline(node)
    key = node_get(node, "key") || CacheKey.default()
    response = node_get(node, "response") || %{}
    get = fn key, atom, default -> Map.get(response, key, Map.get(response, atom, default)) end

    %{
      type: :cache,
      id: Node.id(node) || path,
      path: path,
      disabled: Node.disabled?(node),
      waits?: false,
      key: key,
      key_template: ResponseLookup.key_template(key),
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
  @spec prepare_pipeline(map(), Runner.identity()) :: map()
  def prepare_pipeline(pipeline, identity) do
    if prepared?(pipeline) do
      pipeline
    else
      stored = Map.take(pipeline, Flow.keys() ++ [:on_receive, :on_send, :continue])

      with_schema_lookup(identity, fn identity ->
        pipeline
        |> Map.drop([:on_receive, :on_send, :continue])
        |> Map.merge(prepare(stored, identity))
        |> with_parameter_schemas(identity)
      end)
    end
  end

  # One read of the registry for a whole pipeline prepared on its own (a
  # pipeline test's matched pipelines and callees, a preview's), as the
  # engine reads one for a whole list: `SchemaRegistry.with_snapshot/3`,
  # which reads nothing unless a step, parameter or definition names a
  # schema, and then the stored bodies and the active release's pins once.
  # A lookup already given (the engine's, an outer prepare's) is kept.
  defp with_schema_lookup(%{schema_lookup: _lookup} = identity, fun), do: fun.(identity)

  defp with_schema_lookup(%{tenant_id: tenant_id} = identity, fun) when is_binary(tenant_id) do
    SchemaRegistry.with_snapshot(
      tenant_id,
      Map.get(identity, :schemas, :live),
      &fun.(Map.put(identity, :schema_lookup, &1))
    )
  end

  defp with_schema_lookup(identity, fun), do: fun.(identity)

  @doc """
  `pipeline` with its `parameters`' schemas resolved
  (`prepare_parameters/2`), when it has any.
  """
  @spec with_parameter_schemas(map(), Runner.identity()) :: map()
  def with_parameter_schemas(pipeline, identity) do
    case Map.get(pipeline, :parameters, Map.get(pipeline, "parameters")) do
      [_ | _] = parameters ->
        key = if Map.has_key?(pipeline, :parameters), do: :parameters, else: "parameters"
        Map.put(pipeline, key, prepare_parameters(parameters, identity))

      _none ->
        pipeline
    end
  end

  @doc """
  A declaration (`Pipelines.Declarations`) with each `json` parameter's
  `schema` resolved as a step's is (`SchemaRegistry`): a stored name, or a
  schema written in that refers to the registry, becomes the
  self-contained schema `Declarations.bind/3` checks the value against. A
  schema that does not resolve leaves `schema_error`, which makes binding
  fail with `input_error`, and is logged.
  """
  @spec prepare_parameters([map()], Runner.identity()) :: [map()]
  def prepare_parameters(parameters, identity) when is_list(parameters) do
    if Enum.any?(parameters, &registry_schema?/1) do
      lookup = schema_lookup(identity)
      Enum.map(parameters, &resolve_parameter(&1, lookup, identity))
    else
      parameters
    end
  end

  def prepare_parameters(parameters, _identity), do: parameters

  defp registry_schema?(parameter) do
    case Declarations.schema_of(parameter) do
      nil -> false
      schema -> JsonSchema.registry_references(schema) != []
    end
  end

  defp resolve_parameter(parameter, lookup, identity) do
    with true <- registry_schema?(parameter),
         schema = Declarations.schema_of(parameter),
         {:error, reason} <- Closure.resolve(schema, lookup) do
      prepare_log(identity, :warning, fn ->
        "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
          "parameter #{parameter["name"]}: its schema could not be read: #{reason}"
      end)

      parameter |> Map.put("schema", schema) |> Map.put("schema_error", reason)
    else
      false -> parameter
      {:ok, resolved} -> Map.put(parameter, "schema", resolved)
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

  @doc """
  Whether a flow's nodes hold, at any depth, an enabled step that can make
  a response: one whose plugin says so for its settings
  (`Plugin.Provisional.Analysis.produces_response?/1`, read through
  `StepAnalysis.produces_response?/1`): Respond and Fail, which answer, a
  Script that names no place (its result goes to its own body, the
  response there), and a Request, Call or Script step whose To rows write
  the response; without rows they only keep their outputs. An
  Implementation of own steps and without one fails `no_response`
  (`Pipelines.FlowCheck` warns).

  `callee_answers` says whether the pipeline a Call step names answers: a
  call runs the callee's own Implementation steps on this message, so a
  Respond there answers here too (`Pipelines.CallAnswers`). Without it no
  callee does.
  """
  @spec produces_response?([map()], (String.t() -> boolean())) :: boolean()
  def produces_response?(nodes, callee_answers \\ fn _id -> false end) do
    nodes
    |> Node.without_inline()
    |> Node.steps_in(skip_disabled: true)
    |> Enum.any?(fn step ->
      Step.enabled?(step) and
        (StepAnalysis.produces_response?(step) or callee_answers?(step, callee_answers))
    end)
  end

  defp callee_answers?(step, callee_answers) do
    case call_target_id(step) do
      nil -> false
      id -> callee_answers.(id) == true
    end
  end

  @doc """
  The pipeline a Call step names, trimmed as `Constructs.Call.init/1` trims
  it; nil for any other step.
  """
  @spec call_target_id(map()) :: String.t() | nil
  def call_target_id(step) do
    with "call" <- to_string(Node.step_kind(step)),
         id when is_binary(id) <- Map.get(Node.settings(step), "pipeline_id"),
         id when id != "" <- String.trim(id) do
      id
    else
      _other -> nil
    end
  end

  # A section of its own (On receive, On send, On error) holds a
  # phase-neutral step on the head as `prepare_sections/2` does.
  defp prepare_section(nodes, section, direction, identity) do
    more = fn prepared, held ->
      found = head_reads(prepared)
      if MapSet.subset?(found, held), do: nil, else: MapSet.union(held, found)
    end

    hold(&prepare_section(nodes, section, direction, &1, &2), more, identity, MapSet.new())
  end

  defp prepare_section(nodes, section, direction, identity, held) do
    side = if direction == "response", do: :response, else: :request
    ctx = %{section: section, side: side, direction: direction, identity: identity}

    {prepared, _passed} =
      prepare_list(nodes, Atom.to_string(section), nil, ctx, nothing_passed([], held))

    prepared
  end

  defp prepare_list(nodes, parent, segment, ctx, passed) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.map_reduce(passed, fn {node, index}, passed ->
      prepare_node(node, Node.child_path(parent, segment, index), ctx, passed)
    end)
  end

  defp prepare_list(_other, _parent, _segment, _ctx, passed), do: {[], passed}

  defp prepare_node(node, path, ctx, passed) when is_map(node) do
    case Node.type(node) do
      :step ->
        prepare_tree_step(node, path, ctx, passed)

      :choice ->
        prepare_choice(node, path, ctx, passed)

      :try ->
        prepare_try(node, path, ctx, passed)

      :cache ->
        prepare_cache(Node.with_settings_inline(node), path, ctx, passed)

      guard when guard in [:throttle, :circuit_breaker] ->
        prepare_guard(Node.with_settings_inline(node), guard, path, ctx, passed)

      :around ->
        # The save check refuses an around whose plugin holds nothing.
        Logger.error("Pipeline around container names no holding plugin: #{inspect(node)}")
        {unavailable_at(path, ctx, "around names no plugin that holds its steps"), passed}
    end
  end

  defp prepare_node(other, path, ctx, passed) do
    Logger.warning("Pipeline step is not an object: #{inspect(other)}")
    {unavailable_at(path, ctx, "step is not an object"), passed}
  end

  defp unavailable_at(path, ctx, reason) do
    nil
    |> unavailable(nil, nil, [reason])
    |> Map.merge(%{path: path, section: ctx.section, side: ctx.side})
  end

  # A choice after a body step waits for the body (`waits?`): the head
  # phase passes it, the body phase decides it on the variables the body
  # steps before it wrote, as a Respond or Fail after a body step runs in
  # the body phase. Its branches are prepared knowing it (`ctx.waiting`),
  # so a step that only runs on the head is marked `stranded`. On error
  # runs in the one phase of the error, and an inline For each in the one
  # of its loop: their choices never wait (`one_phase?/1`).
  defp prepare_choice(node, path, ctx, passed) do
    waits? = passed.body_seen? and not one_phase?(ctx)
    ctx = if waits?, do: Map.put(ctx, :waiting, true), else: ctx

    {branches, passed} =
      node
      |> node_get("branches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map_reduce(passed, fn {branch, index}, seen ->
        {steps, seen} =
          prepare_list(node_get(branch, "steps"), path, "branch:#{index}", ctx, seen)

        {%{when: List.wrap(node_get(branch, "when")), steps: steps, name: branch_name(branch)},
         seen}
      end)

    {otherwise, passed} =
      prepare_list(node_get(node, "otherwise"), path, "otherwise", ctx, passed)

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
     }, passed}
  end

  # What a run record calls a branch beside its place (`branch_name` on a
  # choice's `branched` entry): its description, else its id, else nil.
  defp branch_name(branch) when is_map(branch) do
    case Step.description(branch) do
      nil ->
        case node_get(branch, "id") do
          id when is_binary(id) and id != "" -> id
          _none -> nil
        end

      description ->
        description
    end
  end

  defp branch_name(_branch), do: nil

  # The steps an inline scope holds, prepared as a pipeline of their own
  # that the step's `callee/3` finds: the loop's iterations, or the async
  # run, cannot tell it from a saved one, and the marks of a called
  # pipeline's lists are made here as `prepare/2` makes them. A loop's
  # steps run in the caller's phase, on the side the loop stands on; an
  # Async's run on its own exchange's request, wherever the step stands.
  defp with_inline_callee(%{opts: %{} = opts, error: nil} = step, node, path, ctx) do
    if Node.inline_scope?(node) do
      side = inline_side(node, ctx)
      steps = node_get(node, "steps")
      identity = quiet(ctx.identity)

      # A For each runs its steps in one phase (`Runner`'s
      # `for_each_item/5`), so nothing in them waits for the body. An
      # Async's run is an exchange of its own, walked phase by phase.
      inner =
        %{
          ctx
          | section: :flow,
            side: side,
            direction: Atom.to_string(side),
            identity: identity
        }
        |> Map.put(:one_phase?, Node.step_kind(node) == "for_each")
        |> Map.delete(:waiting)
        |> Map.delete(:waiting_in)

      {nodes, _passed} =
        prepare_list(steps, path, Node.inline_segment(node), inner, nothing_passed())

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

  defp inline_side(node, ctx),
    do:
      Node.inline_side(
        Node.step_kind(node),
        if(ctx.direction == "response", do: :response, else: :request)
      )

  defp prepare_try(node, path, ctx, passed) do
    {steps, passed} = prepare_list(node_get(node, "steps"), path, "try", ctx, passed)

    {catches, passed} =
      node
      |> node_get("catches")
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.map_reduce(passed, fn {handler, index}, seen ->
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
     }, passed}
  end

  # A cache container (spec 062 S2). Its steps are prepared as a try's
  # are; `body_phase` is the body phase of its side when a step in it runs
  # there: the fill ends in that phase, and the body is held for it. A key
  # that reads the body makes it wait for the body as a choice does
  # (`waits?`): decided in the body phase, its head-only steps stranded.
  defp prepare_cache(node, path, ctx, passed) do
    key = node_get(node, "key") || CacheKey.default()
    waits? = CacheKey.reads_body?(key) and not one_phase?(ctx)
    inner = if waits?, do: Map.merge(ctx, %{waiting: true, waiting_in: :cache}), else: ctx
    {steps, passed} = prepare_list(node_get(node, "steps"), path, "cache", inner, passed)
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
       disabled: Node.disabled?(node),
       waits?: waits?,
       key: key,
       key_template: CacheKey.compile(key),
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
     }, passed}
  end

  # A Throttle or Circuit breaker (`Pipelines.Guards`). Its steps are
  # prepared as a try's are; the container gates no phase itself, so it
  # never waits. `guard` is what the runner hands the steps inside: the
  # state's tenant and name (the container's own when it names none) and
  # its settings with their defaults.
  defp prepare_guard(node, kind, path, ctx, passed) do
    {steps, passed} =
      prepare_list(node_get(node, "steps"), path, Atom.to_string(kind), ctx, passed)

    identity = ctx.identity

    name =
      case node_get(node, "name") do
        name when is_binary(name) and name != "" ->
          name

        _none ->
          "#{Map.get(identity, :pipeline_id)}/#{Node.id(node) || path}"
      end

    {%{
       type: kind,
       id: Node.id(node),
       path: path,
       section: ctx.section,
       side: ctx.side,
       disabled: Node.disabled?(node),
       guard: %{
         kind: kind,
         tenant_id: Map.get(identity, :tenant_id),
         name: name,
         settings: Guards.settings(kind, node)
       },
       wrapper: guard_wrapper(kind, node, name, Map.get(identity, :tenant_id)),
       steps: steps
     }, passed}
  end

  # The container is its kind's around plugin (`Plugin.CallAdapter`),
  # prepared from the container's settings with the name resolved
  # here, and entered around each outbound call inside it. The save check
  # passed the settings, so a refusal here is the plugin and the check
  # disagreeing: the container then refuses every call rather than letting
  # them through ungated. A plugin that is not installed, or is turned off
  # (`PluginSwitches`), is refused the same way. The container form has no exchange
  # (`CallAdapter.enter_all/2` gives `call/3` empty inputs), so a plugin
  # whose signature reads, resolves or writes anything of it cannot be a
  # container's: it is refused the same way.
  defp guard_wrapper(kind, node, name, tenant_id) do
    settings =
      for key <- Guards.setting_keys(kind),
          value = node_get(node, key),
          value != nil,
          into: %{},
          do: {key, value}

    settings = Map.put(settings, "name", name)

    plugin_id = Node.around_plugin(kind)

    with {:ok, module} <- PluginRegistry.fetch(plugin_id),
         :ok <- switched_on(plugin_id, tenant_id),
         :ok <- without_exchange(module, settings),
         {:ok, opts} <- module.init(settings) do
      {module, opts}
    else
      error ->
        Logger.error(
          "[Prepare] the #{kind} container #{inspect(Node.id(node))} has no plugin to enter: " <>
            inspect(error)
        )

        {Alternera.Pipelines.Guards.Unprepared, kind}
    end
  end

  # A container whose plugin is turned off (`PluginSwitches`) is prepared
  # as one whose plugin is not installed: it refuses every call inside it.
  defp switched_on(plugin_id, tenant_id) do
    case PluginSwitches.off_reason(plugin_id, tenant_id) do
      nil -> :ok
      reason -> {:error, "plugin #{inspect(plugin_id)} is #{PluginSwitches.reason_text(reason)}"}
    end
  end

  # A container has no exchange: its plugin may neither touch one (its
  # signature) nor ask for one (`exchange: true`, `CallAdapter.flag/4`).
  defp without_exchange(module, settings) do
    if CallAdapter.flag(module, :exchange?, %{}, CallAdapter.extras(module, settings)),
      do: {:error, "#{inspect(module)} reads or writes the exchange, which a container has not"},
      else: :ok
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

  defp prepare_tree_step(node, path, ctx, passed) do
    plugin_id = Node.step_kind(node)
    settings = Node.settings(node)
    step_id = Step.id(node)

    base =
      if Step.enabled?(node) do
        prepare_enabled(plugin_id, settings, path, Map.put(ctx, :node, node), step_id, passed)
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
      |> runs_before(node, ctx, passed)

    {step, passed_step(passed, step, node, ctx)}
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

  # Whether the steps `ctx` prepares run in one phase only, where nothing
  # waits for the body: On error's, in the error's phase, and an inline For
  # each's, in its loop's.
  defp one_phase?(ctx), do: ctx.section == :on_error or Map.get(ctx, :one_phase?) == true

  # What a section's walk has passed so far: whether a step of the body phase
  # is among it, and which of them run there alone or are Calls
  # (`body_steps`, their ids or paths, in list order: a step that checks
  # the head where it stands, `checks_head`, runs in both phases and is
  # not one), and the variables written where a head step cannot see them,
  # by a step of the body phase or in a choice that waits. A Call counts as a
  # body step but writes on the head, where it runs when its callee does,
  # unless it follows into the body phase (`call_follows?/2`). Of the late
  # variables, `fixed_vars` are those no step can be held on the head to
  # write (`soft?/4`), and `body_ids` are the ids of the steps placed in
  # the body phase: a Call that reads either follows.
  # `pinned` are the variables the pivot reads and `held` those a step that
  # stays on the head reads (`prepare_sections/2`): a phase-neutral step
  # after a body step that writes one stays on the head for it
  # (`neutral_follows?/3`).
  defp nothing_passed(pinned \\ [], held \\ MapSet.new()) do
    %{
      body_seen?: false,
      late_vars: MapSet.new(),
      fixed_vars: MapSet.new(),
      body_ids: MapSet.new(),
      body_steps: [],
      pinned: MapSet.new(pinned),
      held: held
    }
  end

  defp passed_step(passed, step, node, ctx) do
    body? = body_phase?(step, ctx.direction)
    late? = Map.get(ctx, :waiting) == true or (body? and not head_call?(step, ctx.direction))
    writes = MapSet.new(VarRefs.writes([node]))
    id = Map.get(step, :id)

    %{
      passed
      | body_seen?: passed.body_seen? or body?,
        body_steps:
          if(body? and body_only?(step, ctx.direction),
            do: passed.body_steps ++ [id || step.path],
            else: passed.body_steps
          ),
        body_ids: put_if(passed.body_ids, body? and is_binary(id), [id]),
        late_vars: put_if(passed.late_vars, late?, writes),
        fixed_vars:
          put_if(passed.fixed_vars, late? and not soft?(step, node, ctx, passed), writes)
    }
  end

  defp put_if(set, true, more), do: MapSet.union(set, MapSet.new(more))
  defp put_if(set, false, _more), do: set

  # A Call entered on the head (`call_follows?/2`): its callee writes there
  # what it writes, whatever phases it runs in after.
  defp head_call?(%{construct: :call} = step, direction) do
    {head, _body} = direction_phases(direction)
    head in Map.get(step, :needs, [])
  end

  defp head_call?(_step, _direction), do: false

  # A step in the body phase only because it is a phase-neutral step listed
  # after a body step (`neutral_follows?/3`), and reads nothing that only
  # that phase gives: a step that stays on the head and reads what it writes
  # holds it there (`writes_held?/2`), so what it writes is late only until
  # then. Anything else in the body phase, or in a choice that waits for
  # the body, cannot be held.
  defp soft?(step, node, ctx, passed) do
    Map.get(ctx, :waiting) != true and Map.get(step, :neutral?) == true and
      Map.get(step, :follows?) == true and not reads_fixed?(node, passed)
  end

  # Whether a step reads what no step on the head can give it: the output
  # of a step placed in the body phase, an output it names only at run
  # time, or a variable no step can be held on the head to write.
  defp reads_fixed?(node, passed) do
    %{reads: outputs, any?: any?} = VarRefs.step_reads([node])

    any? or Enum.any?(outputs, &MapSet.member?(passed.body_ids, output_step(&1))) or
      not MapSet.disjoint?(MapSet.new(VarRefs.reads([node])), passed.fixed_vars)
  end

  # `"id"` or `"id.output"` (`VarRefs.step_reads/1`).
  defp output_step(read), do: read |> String.split(".", parts: 2) |> hd()

  # A Call resolves its inputs where it is entered, on the head unless it
  # follows the body step before it into the body phase: it does when it
  # reads what only that phase gives (`reads_fixed?/2`). One that reads only
  # what a phase-neutral step listed above it writes stays on the head, and
  # that step stays there with it (`runs_before/4`), as for a step that runs
  # only on the head; so does one whose result a step held on the head
  # reads, or the pivot, which is dialed on the head (`passed.pinned`). On
  # error and an inline For each run in one phase, and a choice that waits
  # is reached only in the body phase.
  defp call_follows?(%{node: node} = ctx, passed) do
    passed.body_seen? and not one_phase?(ctx) and Map.get(ctx, :waiting) != true and
      not writes_held?(ctx, passed) and
      MapSet.disjoint?(MapSet.new(VarRefs.writes([node])), passed.pinned) and
      reads_fixed?(node, passed)
  end

  defp call_follows?(_ctx, _passed), do: false

  # A phase-neutral step (it reads no body and writes only variables)
  # listed after a body step runs after it, in the body phase, though it
  # reads nothing that step left: list order is run order. One whose
  # variables the pivot reads stays on the head, where the pivot is dialed,
  # and so does one whose variables a step that stays on the head reads.
  # On error and an inline For each run in one phase, where nothing waits.
  defp neutral_follows?(%{node: node} = ctx, passed, neutral?) do
    neutral? and passed.body_steps != [] and not one_phase?(ctx) and
      MapSet.disjoint?(MapSet.new(VarRefs.writes([node])), passed.pinned)
  end

  defp neutral_follows?(_ctx, _passed, _neutral?), do: false

  # Whether a step that is not any-phase runs in the body phase after the
  # body step before it: for a step output or a late variable it reads, or
  # as a phase-neutral step listed after one, unless a step held on the
  # head reads what it writes.
  defp follows?(ctx, passed, any_phase?, neutral?, optional_flag) do
    not any_phase? and not writes_held?(ctx, passed) and
      ((optional_flag.(:follows?) and reads_late?(ctx, passed)) or
         neutral_follows?(ctx, passed, neutral?))
  end

  # A step whose variable a step held on the head reads stays on the head
  # with it, whatever it reads: the head step reads it there, and the
  # variables it reads in turn are held (`prepare_sections/2`).
  defp writes_held?(%{node: node}, passed),
    do: not MapSet.disjoint?(MapSet.new(VarRefs.writes([node])), passed.held)

  defp writes_held?(_ctx, _passed), do: false

  # A step that runs only on the head, listed after a step of the body
  # phase of its side, runs before it: it is marked with those steps, which
  # a save warns about (`FlowCheck`), and with the variables it reads
  # (`head_reads`), which a phase-neutral step that writes one stays on the
  # head for (`prepare_sections/2`). So is a step held on the head that
  # way, and a Call entered on the head, which resolves its inputs there
  # (`call_follows?/2`); one that reads what only the body phase gives,
  # kept on the head because a step held there or the pivot reads its
  # result, is marked `early_call_reads`, which a save refuses. In a
  # choice that waits it is `stranded` instead.
  defp runs_before(step, node, ctx, passed) do
    if passed.body_steps != [] and not one_phase?(ctx) and Map.get(ctx, :waiting) != true do
      held? = held?(step, node, ctx.direction, passed)

      if head_only?(step, ctx.direction) or held? do
        step
        |> Map.put(:runs_before, passed.body_steps)
        |> Map.put(:held_on_head, held?)
        |> Map.put(:head_reads, VarRefs.reads([node]))
        |> early_call_reads(node, passed)
      else
        step
      end
    else
      step
    end
  end

  defp early_call_reads(%{construct: :call} = step, node, passed) do
    if reads_fixed?(node, passed), do: Map.put(step, :early_call_reads, true), else: step
  end

  defp early_call_reads(step, _node, _passed), do: step

  defp held?(step, node, direction, passed) do
    {head, _body} = direction_phases(direction)

    Map.get(step, :needs) == [head] and Map.get(step, :follows?) != true and
      not MapSet.disjoint?(MapSet.new(VarRefs.writes([node])), passed.held)
  end

  defp body_only?(%{construct: :call}, _direction), do: true

  defp body_only?(step, direction) do
    {head, _body} = direction_phases(direction)
    head not in Map.get(step, :needs, [])
  end

  # A Call entered on the head reads its inputs there.
  defp head_only?(%{construct: :call} = step, direction), do: head_call?(step, direction)

  defp head_only?(step, direction) do
    {head, _body} = direction_phases(direction)

    Map.get(step, :needs) == [head] and Map.get(step, :follows?) != true and
      Map.get(step, :neutral?) != true and Map.get(step, :any_phase?) != true and
      Map.get(step, :construct) == nil
  end

  # A step that can follow does so for a step output it reads, or for a
  # variable written late. One that reads only what the head wrote stays on
  # the head, so a later head step can still read what it writes.
  defp reads_late?(%{node: node}, passed) do
    %{reads: outputs, any?: any?} = VarRefs.step_reads([node])

    any? or outputs != [] or
      not MapSet.disjoint?(MapSet.new(VarRefs.reads([node])), passed.late_vars)
  end

  defp reads_late?(_ctx, _passed), do: true

  defp body_phase?(step, direction) when direction in ["request", "answer"],
    do: :request_body in Map.get(step, :needs, [])

  defp body_phase?(step, "response"), do: :response_body in Map.get(step, :needs, [])
  defp body_phase?(_step, _direction), do: false

  @doc """
  A stored step's error policy: `:continue` when it says so, `:fail`
  otherwise (`Step.policy/1`).
  """
  @spec policy(map()) :: :fail | :continue
  def policy(node) when is_map(node) do
    if Step.policy(node) == "continue", do: :continue, else: :fail
  end

  @doc "A stored step's timeout in milliseconds, the default when it sets none."
  @spec timeout_ms(map()) :: pos_integer()
  def timeout_ms(node) when is_map(node) do
    case Map.get(node, "timeout_ms", Map.get(node, :timeout_ms)) do
      ms when is_integer(ms) and ms > 0 -> min(ms, Runner.max_timeout_ms())
      _none -> Runner.default_timeout_ms()
    end
  end

  defp prepare_enabled(plugin_id, settings, path, ctx, step_id, passed) do
    case StepKinds.fetch(plugin_id) do
      {:ok, module} ->
        case PluginSwitches.off_reason(plugin_id, Map.get(ctx.identity, :tenant_id)) do
          nil ->
            prepare_in(module, settings, path, ctx, step_id, passed)

          reason ->
            # Turned off (`PluginSwitches`): the step stays as stored and is
            # recorded unavailable, as a plugin that is not installed is.
            unavailable(plugin_id, step_id, nil, [
              "plugin #{inspect(plugin_id)} is #{PluginSwitches.reason_text(reason)}"
            ])
        end

      :error ->
        prepare_log(ctx.identity, :warning, fn ->
          "Pipeline #{inspect(ctx.identity[:pipeline_name])} (#{ctx.identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, plugin_id)} uses plugin #{inspect(plugin_id)}, which is not installed; " <>
            "it will not run"
        end)

        unavailable(plugin_id, step_id, nil, [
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

  `load/1` and `signature/2` are the plugin's own code, run while a cache
  fills or a tenant compiles, so a raise, a throw or an exit there is logged
  and makes the step unavailable rather than taking the fill or the compile
  down with it.
  """
  @spec prepare_with(
          module(),
          map(),
          String.t() | non_neg_integer(),
          Runner.identity(),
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
    |> prepare_loaded(settings, path, ctx, step_id, nothing_passed())
    |> Map.merge(%{
      path: path,
      section: section,
      side: side,
      policy: Keyword.get(opts, :policy, :fail),
      timeout_ms: Keyword.get(opts, :timeout_ms, Runner.default_timeout_ms())
    })
  end

  # Longer than this, a setting is taken for a source (a Script's Lua),
  # not a template a field holds.
  @max_template_bytes 4_096
  # At most this many templates of one step are resolved for a preview.
  @max_templates 64

  @doc """
  The templates `settings` hold, each once, in the order a walk of the
  settings meets them: every string with a `${` or `{{` in it, at any
  depth, up to `@max_template_bytes` long and `@max_templates` of them.
  A preview resolves them against the view the step starts with, for the
  flow's editor to show what each gives (`Runner`'s `traced_templates/2`).
  """
  @spec templates(term()) :: [String.t()]
  def templates(settings) do
    settings
    |> collect_templates([])
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.take(@max_templates)
  end

  defp collect_templates(text, acc) when is_binary(text) do
    if byte_size(text) <= @max_template_bytes and
         (:binary.match(text, "${") != :nomatch or :binary.match(text, "{{") != :nomatch),
       do: [text | acc],
       else: acc
  end

  defp collect_templates(%{} = map, acc) when not is_struct(map),
    do:
      map
      |> Enum.sort()
      |> Enum.reduce(acc, fn {_key, value}, acc -> collect_templates(value, acc) end)

  defp collect_templates(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect_templates/2)

  defp collect_templates(_other, acc), do: acc

  defp path_section("on_error" <> _rest), do: :on_error
  defp path_section(_path), do: :flow

  defp prepare_in(module, settings, path, ctx, step_id, passed) do
    settings =
      if directional?(module) and ctx.direction,
        do: Map.put(settings, "direction", ctx.direction),
        else: Map.delete(settings, "direction")

    prepare_loaded(module, settings, path, ctx, step_id, passed)
  end

  defp directional?(module), do: Map.get(StepKinds.meta(module), :directional, false) == true

  defp prepare_loaded(module, settings, path, ctx, step_id, passed) do
    meta = StepKinds.meta(module)
    construct = StepKinds.construct(module)
    id = meta.id
    identity = ctx.identity

    try do
      case load(module, settings, identity) do
        {:ok, opts, skipped, resolved} ->
          log_skipped(skipped, label(path, step_id, id), identity)
          # The adapter's data beside the plugin's own opts (`Plugin.CallAdapter`):
          # a `call/3` plugin's signature, an around one's
          # `on_refusal`. Every answer below goes through the adapter; a
          # construct's through its own callbacks (`Pipelines.Construct`),
          # never the adapter.
          adapter = StepKinds.extras(module, settings)
          optional_flag = &StepKinds.flag(module, &1, opts, adapter)
          # The phases the step may run in (`StepKinds.phases/1`): where an
          # any-phase, following or neutral step may be placed besides the
          # ones its signature needs.
          exported = StepKinds.phases(module)
          any_phase? = optional_flag.(:any_phase?)
          neutral? = not any_phase? and optional_flag.(:neutral?)

          follows? =
            if construct == :call,
              do: call_follows?(ctx, passed),
              else: follows?(ctx, passed, any_phase?, neutral?, optional_flag)

          needs =
            StepKinds.requirements(module, opts, adapter)
            |> within_direction(ctx.direction)
            |> any_phase_needs(any_phase? or follows?, exported, ctx.direction, passed.body_seen?)
            |> neutral_needs(neutral?, exported, ctx)

          # An any-phase step (Respond, Fail) may run in either phase of its
          # direction inside a catch or On error, and a phase-neutral one
          # there and in a called pipeline too; their contexts cover both.
          context_phases = context_phases(needs, any_phase?, neutral?, exported, ctx.direction)

          refs = var_refs(module, settings)
          # What a Configuration step may fill in at run time (`Runner.Fill`):
          # a filled value may reference the tenant's variables, so such a
          # step loads them and counts its secret parts as unknown. The fill
          # re-inits over the settings `load/3` inited with (an API
          # definition or registry schema named there already resolved), so
          # a filled step reads what the unfilled one does, and checks its
          # signature over the stored ones, as `adapter` is built.
          fill = Fill.prepare(module, settings, resolved)

          %{
            plugin: id,
            id: step_id,
            module: module,
            opts: opts,
            adapter: adapter,
            error: nil,
            skipped: skipped,
            contexts:
              Map.new(
                context_phases,
                &{&1, context(identity, path, step_id, &1, {ctx.section, ctx.side})}
              ),
            needs: needs,
            exchange?: optional_flag.(:exchange?),
            # The templates its settings hold, for a preview to resolve
            # (`Runner`'s `traced_templates/2`).
            templates: templates(settings),
            keeps_request_body?: optional_flag.(:keeps_request_body?),
            # The bodies the step's view carries besides its phase's own
            # (`Runner`'s `with_view/4`): those its signature reads or
            # writes, or `:all`.
            view_bodies: view_bodies(adapter),
            # The bodies it reads and writes only at a path (`Runner`'s
            # `run_materialized/3`): a spooled one is not read for it.
            path_only_bodies: path_only_bodies(adapter),
            # Those of them it never writes: another phase's body in its
            # view is handed only then, since what the step leaves there is
            # not taken back.
            path_read_bodies: path_read_bodies(adapter),
            # It reads and edits its own body only through the body's
            # JSON document (`Plugin.json_doc?/2`): a spooled one is
            # handed to it unread, as for `path_only_bodies`.
            json_doc?: StepKinds.json_doc?(module, opts),
            any_phase?: any_phase?,
            neutral?: neutral?,
            # Placed in the body phase after the body step it reads, though
            # it reads no body itself (`holds_body?/2`).
            follows?: follows?,
            stoppable?: optional_flag.(:stoppable?),
            run_in_task?: optional_flag.(:run_in_task?),
            # It may run in the connection's own process, where nothing can
            # stop it (`Pipelines.PhasePlace`).
            inline?: StepKinds.inline?(module, opts, fill),
            # The codec runs the step's body phase for a body it could not
            # hold, for the step to fail (the `body_required: true` trait).
            body_required?: optional_flag.(:body_required?),
            # It runs on a message with no body by the protocol too (the
            # `runs_bodiless: true` trait, with `body_required`).
            runs_bodiless?: optional_flag.(:runs_bodiless?),
            body_handles?: optional_flag.(:body_handles?),
            # Its own body, held in a file, comes to it unread (the
            # `own_body_handle: true` trait, Script).
            own_body_handle?: optional_flag.(:own_body_handle?),
            # `true`, or `{:holds, reason}`: whether the step can filter its
            # body as it passes (`plan_body/3`).
            streams?: StepKinds.streams(module, opts),
            # Whether the step reads the tenant's variables: a reference in
            # a setting that takes one, or a name only known at run time,
            # which its plugin says for every step (`tenant_vars: true`) or
            # its signature for this one (a script that names `tenant`).
            tenant_vars?: step_tenant_vars?(fill, refs, optional_flag, adapter),
            # The parts of the exchange the step can leave a stamped secret
            # reference in, so the exchange says so without a scan
            # (`SecretParts`, `note_secret_parts/2`).
            secret_parts:
              SecretParts.of(id, settings, ctx.direction, if(fill, do: :unknown, else: refs)),
            fill: fill,
            # The statuses its plugin declares for its error types, which
            # the error answer keeps (`Runner`'s `plugin_error/5`).
            declared_statuses: declared_statuses(module, settings, label(path, step_id, id)),
            # The bytes it takes per byte of the bodies it loads, which the
            # runner claims before it runs (`Pipelines.BodyClaim`); nil for
            # the default.
            memory_factor: memory_factor(module, settings, label(path, step_id, id)),
            # The construct the step is (`Pipelines.Constructs`), which the
            # runner runs itself (`Runner`'s `call_step/3`), or nil.
            construct: construct
          }
          |> with_saved_output(module, step_id, identity)

        {:error, messages} ->
          prepare_log(identity, :warning, fn ->
            "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
              "step #{label(path, step_id, id)} has settings its plugin refuses: #{inspect(messages)}"
          end)

          unavailable(id, step_id, module, messages)
      end
    catch
      kind, reason ->
        message = Runner.caught_message(kind, reason, __STACKTRACE__)

        prepare_log(identity, :error, fn ->
          "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
            "step #{label(path, step_id, id)} could not be prepared, it will not run: #{message}"
        end)

        unavailable(id, step_id, module, [
          "the plugin could not prepare its settings: #{message}"
        ])
    end
  end

  defp context_phases(needs, any_phase?, neutral?, exported, direction) do
    if any_phase? or neutral?,
      do: Enum.uniq(needs ++ within_direction(exported, direction)),
      else: needs
  end

  defp step_tenant_vars?(fill, refs, optional_flag, adapter) do
    fill != nil or not TenantVars.none?(refs) or optional_flag.(:tenant_vars?) or
      signature_tenant_vars?(adapter)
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
  # follows (`Plugin.Signature.follows?/1`: it reads a step output or a variable written late
  # (`reads_late?/2`), reads no body, and writes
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

  # A phase-neutral step (`Plugin.Signature.neutral?/1`: it reads no body and writes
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
      # Whether what it calls comes in at the proxy's own door, where a
      # simulation's rules apply (`Runner`'s `left_out_of_simulation?/2`).
      |> Map.put(
        :through_proxy?,
        function_exported?(module, :calls_through_proxy?, 0) and module.calls_through_proxy?()
      )
      |> then(&if(is_map(saved), do: Map.put(&1, :saved, saved), else: &1))
    else
      step
    end
  end

  defp played_step?(identity, step_id),
    do: is_binary(step_id) and Map.get(identity, :run_step_id) == step_id

  # A step whose signature says it reads the tenant's variables by a name
  # no template shows (`Plugin.Signature`'s `tenant_vars`).
  defp signature_tenant_vars?(%{signature: %{tenant_vars: true}}), do: true
  defp signature_tenant_vars?(_adapter), do: false

  # A step reads only the bodies its signature names (`Plugin.Inputs` holds
  # it to that, a `reads_any` one too), so a body it neither reads nor
  # writes stays out of its view: the runner then never reads that body for
  # it, claims its bytes or counts it against the step's heap. A step
  # without a signature may read every body.
  defp view_bodies(%{signature: %Signature{} = signature}), do: Signature.bodies(signature)

  defp view_bodies(_adapter), do: :all

  defp path_only_bodies(%{signature: %Signature{} = signature}),
    do: Signature.path_only_bodies(signature)

  defp path_only_bodies(_adapter), do: []

  defp path_read_bodies(%{signature: %Signature{} = signature}),
    do: Signature.path_read_bodies(signature)

  defp path_read_bodies(_adapter), do: []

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
  # through `use Alternera.Plugin`) is loaded strictly. A field that
  # holds a JSON Schema has its registry references resolved first
  # (`SchemaRegistry`), from the bodies the traffic it is prepared for
  # reads (`identity.schemas`: `:newest` for preview and tests, `:live`
  # otherwise). A field that names an API definition is replaced with the
  # definition of that same traffic, compiled
  # (`ApiDefinitions.StepSettings`).
  #
  # `{:ok, opts, skipped, resolved}`, `resolved` the settings it inited with.
  defp load(module, settings, identity) do
    with {:ok, settings} <- resolve_schemas(module, settings, identity),
         {:ok, settings} <-
           StepSettings.resolve_settings(module, settings, identity, schema_lookup(identity)),
         {:ok, opts, skipped} <- init_loaded(module, settings) do
      {:ok, opts, skipped, settings}
    end
  end

  defp init_loaded(module, settings) do
    if function_exported?(module, :load, 1) do
      module.load(settings)
    else
      with {:ok, opts} <- StepKinds.init(module, settings), do: {:ok, opts, []}
    end
  end

  defp resolve_schemas(module, settings, identity) do
    if SchemaRegistry.settings_references(module, settings) == [] do
      {:ok, settings}
    else
      SchemaRegistry.resolve_settings(module, settings, schema_lookup(identity))
    end
  end

  # The registry bodies the traffic it is prepared for reads: the one
  # lookup a whole list's preparation read ahead (`:schema_lookup`,
  # `SchemaRegistry.with_snapshot/3`), else one for this step.
  defp schema_lookup(identity) do
    Map.get(identity, :schema_lookup) ||
      SchemaRegistry.lookup(Map.get(identity, :tenant_id), Map.get(identity, :schemas, :live))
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
  @doc false
  # A step named for a log line: its path, its id (or plugin) and its plugin.
  def label(path, step_id, plugin_id) do
    "#{path} #{inspect(step_id || plugin_id)} (#{plugin_id})"
  end

  defp unavailable(id, step_id, module, errors) do
    %{
      plugin: id,
      id: step_id,
      module: module,
      opts: nil,
      error: errors,
      skipped: [],
      contexts: %{},
      needs: []
    }
  end

  # What `CallAdapter.declared_statuses/2` gives; a plugin whose
  # `raises/1` fails declares none, so its errors answer 502.
  defp memory_factor(module, settings, label) do
    CallAdapter.memory_factor(module, settings)
  rescue
    exception ->
      Logger.error(
        "[Runner] #{label}: could not read its plugin's memory factor, " <>
          "claiming the default: " <> Exception.message(exception)
      )

      nil
  end

  defp declared_statuses(module, settings, label) do
    CallAdapter.declared_statuses(module, settings)
  rescue
    exception ->
      Logger.error(
        "[Runner] #{label}: could not read the statuses its plugin declares: " <>
          Exception.message(exception)
      )

      %{}
  end

  @doc false
  # A step's context for one phase: the pipeline's identity, the step's
  # place and the phase (`Runner.step_context/3` builds it from a prepared
  # step, `prepare_loaded/6` for every phase the step runs in).
  def context(identity, path, step_id, phase, {section, side}) do
    context = %{
      tenant_id: Map.get(identity, :tenant_id),
      pipeline_id: Map.get(identity, :pipeline_id),
      pipeline_name: Map.get(identity, :pipeline_name),
      step: step_id || path,
      path: path,
      section: section,
      side: side,
      phase: phase,
      # The version of the pipeline's steps (`cache_version/1`): what a
      # step that keeps entries per pipeline revision keys them with (a
      # Response cache step, `Plugin.Provisional.ResponseCache`).
      cache_version: Map.get(identity, :cache_version) || "0"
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

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
