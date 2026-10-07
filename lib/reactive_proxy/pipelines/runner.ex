defmodule ReactiveProxy.Pipelines.Runner do
  @moduledoc """
  Runs a matched pipeline's steps. The only caller of plugin phases.

  `prepare/2` turns stored steps (`%{"plugin" => id, "settings" => map}`)
  into prepared ones once — the interpreted cache and the compiler both use
  it — and every later call works on the prepared form:

      %{plugin: plugin_id, id: String.t() | nil, module: module | nil,
        feature: atom | nil, opts: term, error: [String.t()] | nil,
        skipped: [String.t()], contexts: %{phase => context}, needs: [phase],
        disabled: boolean}

  `id` is the stored step id (`Pipelines.Step`), nil for a step stored
  before steps had ids; `plugin` is the plugin id. Every outcome carries
  the step id as `id`, and every log line about a step names it (or
  `<plugin>-<position>` in its place). A step prepared before step ids
  existed (embedded by an older compile) has no `id` key; its outcomes
  carry none. The step's description is not prepared.

  Stored settings are loaded leniently (the plugin's `load/1`): an entry or
  key the plugin cannot use is skipped and named in `skipped`, logged once
  here with the pipeline and the step, and the step's other entries run.
  Every outcome of the step carries the names as `skipped_entries`, so the
  execution record says what was not applied. Writes stay strict: they go
  through `init/1` (`Pipelines.Changes.ValidateSteps`).

  `module` is `nil` when the plugin is not installed; `error` holds the
  reason a step cannot run (not installed, settings with nothing usable
  left, or a `load/1` that raised, threw or exited — logged, never
  re-raised, so one plugin cannot stop a cache fill or a compile).
  Everything a request would otherwise work out per step is worked out
  here: the plugin's licence `feature`, the phases the step runs in
  (`needs`: those its `requirements/1` name that the plugin exports) and
  the `context` each of them is called with. The compiler embeds the result as a literal, so the request
  path builds none of it.

  A disabled step (`"enabled" => false`, `Pipelines.Step`) is prepared as
  `disabled: true` without its plugin being looked up or its settings
  loaded: no `module`, no `needs`, no contexts. It runs in no phase,
  contributes nothing to `needs_phase?/2` (so a disabled body step does
  not make a codec hold the body), and is logged nowhere. Disabled wins
  over everything else: a disabled step whose plugin is not installed,
  not licensed or refuses its settings is still just disabled.

  In every phase steps run in list order. For each step the runner:

    * records it as `:disabled` in the request phase when it is disabled;
    * skips it as `:unavailable` when it has an `error`;
    * skips it as `:unlicensed` when its plugin's feature is not enabled
      (asked on every run, so a licence change applies to the next request);
    * skips it as `:skipped` in the request phase when it does not run
      there (a Rewrite step on the response, a Transform step); the later
      phases only visit the steps that run in them;
    * otherwise calls the phase, catching everything. A raise, a throw, an
      exit or a result outside the contract (including the reserved
      `{:halt, …}`) is logged with the pipeline, the step and the exchange,
      emitted as `[:reactive_proxy, :pipelines, :step, :error]`, recorded
      as `:failed`, and the message continues as it was before that step.

  The exchange a failure names is the request's `id` in the request phase,
  and the `exchange_id` of the execution data `Pipelines.Engine` attached
  in later phases; where neither is known, the log line says so.

  Every outcome carries its step's position (`step`), so outcomes of later
  phases can be put next to the request phase's.

  A pipeline's directives merge earliest first, and `merge_directives/1`
  merges pipelines the same way, so the first step to set a key wins.
  """

  require Logger

  alias ReactiveProxy.Pipelines.Step
  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Location

  @phases [:request, :response, :request_body, :response_body]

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
          optional(:disabled) => boolean()
        }

  @type outcome :: %{
          required(:step) => non_neg_integer(),
          required(:plugin) => String.t() | nil,
          optional(:id) => String.t(),
          required(:outcome) =>
            :applied | :unlicensed | :unavailable | :failed | :skipped | :disabled,
          required(:summary) => map(),
          required(:error) => String.t() | nil,
          optional(:skipped_entries) => [String.t()]
        }

  @type pipeline :: %{
          required(:steps) => [prepared_step()],
          optional(:id) => String.t(),
          optional(:name) => String.t(),
          optional(:tenant_id) => String.t()
        }

  @typedoc """
  What the later phases of one exchange share (`exchange/1`): its
  variables, the request as forwarded, the request body when a step keeps
  it for the response (`keep_request_body?/1`), and the response head once
  the response phase has run. The codec holds it with the applied
  pipelines and hands it to each later phase.
  """
  @type exchange :: %{
          vars: map(),
          request: map() | nil,
          request_body: binary() | nil,
          response: map() | nil
        }

  @typedoc "Whose steps these are; goes into every step's context."
  @type identity :: %{
          optional(:tenant_id) => String.t() | nil,
          optional(:pipeline_id) => String.t() | nil,
          optional(:pipeline_name) => String.t() | nil
        }

  @doc """
  Prepares stored steps for running. `identity` names the pipeline they
  belong to, for the step contexts. Logs every step that cannot run.
  """
  @spec prepare([map()] | nil, identity()) :: [prepared_step()]
  def prepare(steps, identity \\ %{})
  def prepare(nil, _identity), do: []

  def prepare(steps, identity) when is_list(steps) do
    steps
    |> Enum.with_index()
    |> Enum.map(fn {step, index} -> prepare_step(step, index, identity) end)
  end

  defp prepare_step(step, index, identity) when is_map(step) do
    id = step["plugin"] || step[:plugin]
    settings = step["settings"] || step[:settings] || %{}
    step_id = Step.id(step)

    if Step.enabled?(step) do
      prepare_enabled(id, settings, index, identity, step_id)
    else
      disabled(id, step_id)
    end
  end

  defp prepare_step(other, _index, _identity) do
    Logger.warning("Pipeline step is not an object: #{inspect(other)}")
    unavailable(nil, nil, nil, nil, ["step is not an object"])
  end

  defp prepare_enabled(id, settings, index, identity, step_id) do
    case Plugins.fetch(id) do
      {:ok, module} ->
        prepare_with(module, settings, index, identity, step_id)

      :error ->
        Logger.warning(
          "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
            "step #{label(index, step_id, id)} uses plugin #{inspect(id)}, which is not installed; " <>
            "it will not run"
        )

        unavailable(id, step_id, nil, nil, ["plugin #{inspect(id)} is not installed"])
    end
  end

  # A disabled step: its plugin is not looked up and its settings are not
  # loaded, so nothing about it is logged on a cache fill or a compile.
  defp disabled(id, step_id) do
    %{
      plugin: id,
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
  Prepares one step of `module` with `settings`, with the step id
  `step_id` (nil for a step without one), at position `index` of the
  pipeline `identity` names. `prepare/2` calls it once it has found the
  plugin; tests call it with a plugin the registry does not list.

  `load/1` and `requirements/1` are the plugin's own code, run while a cache
  fills or a tenant compiles, so a raise, a throw or an exit there is logged
  and makes the step unavailable rather than taking the fill or the compile
  down with it.
  """
  @spec prepare_with(module(), map(), non_neg_integer(), identity(), String.t() | nil) ::
          prepared_step()
  def prepare_with(module, settings, index, identity, step_id \\ nil) do
    id = module.__plugin__().id
    feature = module.__plugin__().feature

    try do
      case load(module, settings) do
        {:ok, opts, skipped} ->
          log_skipped(skipped, label(index, step_id, id), identity)
          exported = Enum.filter(@phases, &function_exported?(module, &1, 3))
          needs = Enum.filter(module.requirements(opts), &(&1 in exported))

          %{
            plugin: id,
            id: step_id,
            module: module,
            feature: feature,
            opts: opts,
            error: nil,
            skipped: skipped,
            contexts: Map.new(needs, &{&1, context(identity, index, &1)}),
            needs: needs,
            exchange?: optional_flag(module, :exchange?, opts),
            keeps_request_body?: optional_flag(module, :keeps_request_body?, opts)
          }

        {:error, messages} ->
          Logger.warning(
            "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
              "step #{label(index, step_id, id)} has settings its plugin refuses: #{inspect(messages)}"
          )

          unavailable(id, step_id, module, feature, messages)
      end
    catch
      kind, reason ->
        message = caught_message(kind, reason, __STACKTRACE__)

        Logger.error(
          "Pipeline #{inspect(identity[:pipeline_name])} (#{identity[:pipeline_id]}) " <>
            "step #{label(index, step_id, id)} could not be prepared, it will not run: #{message}"
        )

        unavailable(id, step_id, module, feature, [
          "the plugin could not prepare its settings: #{message}"
        ])
    end
  end

  # An optional plugin callback answering yes or no for the prepared
  # settings; false when the plugin does not define it (one written before
  # it existed, or not through `use ReactiveProxy.Plugin`).
  defp optional_flag(module, callback, opts) do
    function_exported?(module, callback, 1) and apply(module, callback, [opts]) == true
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

  # How a log line names a step: its position, its step id (or what stands
  # in for one, `Step.display_id/2`) and its plugin id:
  # `0 "transform-1" (transform)`.
  defp label(index, step_id, plugin_id) do
    display = step_id || Step.display_id(%{"plugin" => plugin_id}, index + 1)
    "#{index} #{inspect(display)} (#{plugin_id})"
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

  @doc """
  The exchange the later phases share, from the request as the request
  phase left it: the variables its steps set (the request's
  `:pipeline_vars`, which the request phase uses to carry them from step to
  step and pipeline to pipeline) and the request without them. `nil` gives
  an empty exchange.
  """
  @spec exchange(map() | nil) :: exchange()
  def exchange(nil), do: %{vars: %{}, request: nil, request_body: nil, response: nil}

  def exchange(request) when is_map(request) do
    %{
      vars: Map.get(request, :pipeline_vars) || %{},
      request: Map.delete(request, :pipeline_vars),
      request_body: nil,
      response: nil
    }
  end

  @doc """
  Whether a step of the applied pipelines reads the request body in a
  response phase (`c:ReactiveProxy.Plugin.keeps_request_body?/1`), so the
  request body phase keeps it in the exchange.
  """
  @spec keep_request_body?([pipeline()]) :: boolean()
  def keep_request_body?(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(pipeline.steps, &(Map.get(&1, :keeps_request_body?) == true and runs?(&1)))
    end)
  end

  @doc """
  Whether a step of the applied pipelines uses the exchange
  (`c:ReactiveProxy.Plugin.exchange?/1`), so a codec builds and keeps one;
  without such a step it need not.
  """
  @spec uses_exchange?([pipeline()]) :: boolean()
  def uses_exchange?(pipelines) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(pipeline.steps, &(Map.get(&1, :exchange?) == true and runs?(&1)))
    end)
  end

  defp runs?(%{disabled: true}), do: false
  defp runs?(%{error: [_ | _]}), do: false
  defp runs?(%{module: nil}), do: false
  defp runs?(_step), do: true

  @doc """
  Runs the request phase of one pipeline. Returns the request after every
  step, the pipeline's merged directives and one outcome per step.

  Variables the steps set travel on the request as `:pipeline_vars`
  (absent while there are none), so the next pipeline's steps see them;
  `exchange/1` takes them off.
  """
  @spec run_request(pipeline(), map()) :: {map(), ReactiveProxy.Plugin.directives(), [outcome()]}
  # A plain loop rather than `Enum.with_index/1` + `reduce`: this runs once
  # per matched pipeline on every request, compiled or interpreted.
  def run_request(pipeline, request),
    do: run_request_steps(pipeline.steps, 0, pipeline, request, %{}, [])

  defp run_request_steps([], _index, _pipeline, request, directives, outcomes),
    do: {request, directives, :lists.reverse(outcomes)}

  defp run_request_steps([step | rest], index, pipeline, request, directives, outcomes) do
    case run_head(step, :request, request, pipeline, index, request_binding(request)) do
      {:ok, new_request, extras, outcome} ->
        directives = merge_step_directives(extras, directives)

        run_request_steps(rest, index + 1, pipeline, new_request, directives, [outcome | outcomes])

      {:skip, outcome} ->
        run_request_steps(rest, index + 1, pipeline, request, directives, [outcome | outcomes])
    end
  end

  # Earlier steps' directives win.
  defp merge_step_directives(%{directives: step_directives}, directives)
       when map_size(step_directives) > 0,
       do: Map.merge(step_directives, directives)

  defp merge_step_directives(_extras, directives), do: directives

  @doc "Merges directives in order: the first to set a key wins."
  @spec merge_directives([map()]) :: map()
  def merge_directives(list) when is_list(list),
    do: Enum.reduce(list, %{}, fn directives, acc -> Map.merge(directives, acc) end)

  @doc """
  Runs the response phase of the applied pipelines, in order: the steps
  whose `requirements/1` name `:response`. Returns the response and, per
  pipeline, one outcome per step that ran.
  """
  @spec run_response([pipeline()], map()) :: {map(), [[outcome()]]}
  def run_response(pipelines, response) do
    {response, outcomes, _exchange} = run_response(pipelines, response, exchange(nil))
    {response, outcomes}
  end

  @doc """
  `run_response/2` within an exchange (`exchange/1`): the steps see its
  request, kept request body and variables, may set variables, and the
  exchange comes back with them and with the response head after the
  phase, for the response body phase.
  """
  @spec run_response([pipeline()], map(), exchange()) :: {map(), [[outcome()]], exchange()}
  def run_response(pipelines, response, exchange) do
    {{response, vars}, outcomes} =
      Enum.reduce(pipelines, {{response, exchange.vars}, []}, fn pipeline, {current, outs} ->
        {current, pipeline_outs} =
          reduce_asking(pipeline, :response, current, fn step, index, {r, vars} ->
            binding = response_binding(exchange, vars)

            case run_head(step, :response, r, pipeline, index, binding) do
              {:ok, new_r, extras, outcome} -> {{new_r, Map.get(extras, :vars, vars)}, outcome}
              {:skip, outcome} -> {{r, vars}, outcome}
            end
          end)

        {current, [pipeline_outs | outs]}
      end)

    {response, Enum.reverse(outcomes), %{exchange | vars: vars, response: response}}
  end

  @doc "Whether any step of the applied pipelines asks for this phase (`requirements/1`)."
  @spec needs_phase?([pipeline()], :response | :request_body | :response_body) :: boolean()
  def needs_phase?(pipelines, phase) do
    Enum.any?(pipelines, fn pipeline ->
      Enum.any?(pipeline.steps, &asks_for?(&1, phase))
    end)
  end

  @doc """
  Runs one body phase over the steps that ask for it, pipeline then step
  order, on the decoded body. Returns the body, per pipeline the outcomes
  of the steps that asked, and the content type after them.

  `content_type` is the `Content-Type` header value of the message the
  body belongs to (nil when it has none); each step's context carries it
  as `:content_type`. A step may set a new one
  (`{:ok, body, summary, %{content_type: value}}`, `ReactiveProxy.Plugin`):
  a value `Plugin.check_content_type/1` accepts is what the later steps'
  contexts carry and what comes back, so the last step to set one wins; a
  value it refuses fails the step, which leaves body and content type as
  they stood. The content type comes back as it came when no step set one.
  """
  @spec run_body([pipeline()], :request_body | :response_body, binary(), String.t() | nil) ::
          {binary(), [[outcome()]], String.t() | nil}
  def run_body(pipelines, phase, body, content_type \\ nil)
      when phase in [:request_body, :response_body] do
    {body, outcomes, content_type, _exchange} =
      run_body(pipelines, phase, body, content_type, exchange(nil))

    {body, outcomes, content_type}
  end

  @doc """
  `run_body/4` within an exchange (`exchange/1`): the steps see the
  exchange (the other body when it is held, the heads, the variables), may
  write its variables and the head of the message the body belongs to,
  and the exchange comes back with what they wrote. After the request body
  phase it holds the request body as the steps left it when
  `keep_request_body?/1` says a response step reads it.
  """
  @spec run_body(
          [pipeline()],
          :request_body | :response_body,
          binary(),
          String.t() | nil,
          exchange()
        ) :: {binary(), [[outcome()]], String.t() | nil, exchange()}
  def run_body(pipelines, phase, body, content_type, exchange)
      when phase in [:request_body, :response_body] do
    {{body, content_type, exchange}, outcomes} =
      Enum.reduce(pipelines, {{body, content_type, exchange}, []}, fn pipeline, {current, outs} ->
        {current, pipeline_outs} =
          reduce_asking(pipeline, phase, current, fn step, index, current ->
            run_body_step(step, phase, current, pipeline, index)
          end)

        {current, [pipeline_outs | outs]}
      end)

    exchange =
      if phase == :request_body and keep_request_body?(pipelines),
        do: %{exchange | request_body: body},
        else: exchange

    {body, Enum.reverse(outcomes), content_type, exchange}
  end

  # Folds `fun` over the steps of `pipeline` that ask for `phase`, keeping
  # their positions. Returns the value and the outcomes in step order.
  defp reduce_asking(pipeline, phase, value, fun) do
    {value, outcomes, _index} =
      Enum.reduce(pipeline.steps, {value, [], 0}, fn step, {acc, outs, index} ->
        if asks_for?(step, phase) do
          {acc, outcome} = fun.(step, index, acc)
          {acc, [outcome | outs], index + 1}
        else
          {acc, outs, index + 1}
        end
      end)

    {value, :lists.reverse(outcomes)}
  end

  # ── one step ────────────────────────────────────────────────────────────

  # Only the request phase visits every step; the later phases skip a
  # disabled step (`asks_for?/2`).
  defp run_head(%{disabled: true} = step, _phase, _message, _pipeline, index, _binding),
    do: {:skip, outcome(step, index, :disabled, %{}, nil)}

  defp run_head(%{error: [_ | _] = errors} = step, _phase, _message, _pipeline, index, _binding),
    do: {:skip, outcome(step, index, :unavailable, %{}, Enum.join(errors, "; "))}

  defp run_head(step, phase, message, pipeline, index, binding) do
    cond do
      not licensed?(step) ->
        {:skip, outcome(step, index, :unlicensed, %{}, nil)}

      context = step_context(step, phase, pipeline, index) ->
        context = with_view(context, step, fn -> head_view(binding, message) end)
        call_head(step, phase, message, context, pipeline, binding)

      true ->
        {:skip, outcome(step, index, :skipped, %{}, nil)}
    end
  end

  # How a head phase's message stands in the exchange view. The request
  # phase's message is the request, carrying the variables; the response
  # phase's is the response head, the rest of the view coming from the
  # exchange and the variables the earlier response steps set.
  defp request_binding(_request), do: %{side: :request}

  defp response_binding(exchange, vars),
    do: %{
      side: :response,
      request: exchange.request,
      request_body: exchange.request_body,
      vars: vars
    }

  defp head_view(%{side: :request}, request),
    do: %{Location.empty_view() | request: request, vars: Map.get(request, :pipeline_vars) || %{}}

  defp head_view(%{side: :response} = binding, response) do
    %{
      Location.empty_view()
      | request: binding.request,
        request_body: binding.request_body,
        response: response,
        vars: binding.vars
    }
  end

  defp from_view(%{side: :request}, view), do: put_vars(view.request, view.vars)
  defp from_view(%{side: :response}, view), do: view.response

  defp put_vars(request, vars) when map_size(vars) == 0, do: Map.delete(request, :pipeline_vars)
  defp put_vars(request, vars), do: Map.put(request, :pipeline_vars, vars)

  # Only a step that says it uses the exchange (`exchange?/1`) gets the
  # view, so no other step pays for building it.
  defp with_view(context, %{exchange?: true}, view_fun), do: Map.put(context, :view, view_fun.())
  defp with_view(context, _step, _view_fun), do: context

  defp call_head(step, phase, message, context, pipeline, binding) do
    case apply(step.module, phase, [message, step.opts, context]) do
      {:cont, %{} = new_message} ->
        {:ok, new_message, %{}, outcome(step, context.step, :applied, %{}, nil)}

      {:skip, reason} when is_binary(reason) or is_atom(reason) ->
        {:skip, outcome(step, context.step, :skipped, %{reason: reason}, nil)}

      {:cont, %{} = new_message, %{} = extras} ->
        summary = Map.get(extras, :summary, %{})

        case Map.get(extras, :writes, []) do
          [] ->
            {:ok, new_message, extras, outcome(step, context.step, :applied, summary, nil)}

          writes ->
            case write_all(head_view(binding, new_message), writes, phase) do
              {:ok, view} ->
                applied = outcome(step, context.step, :applied, summary, nil)

                {:ok, from_view(binding, view), Map.put(extras, :vars, view.vars),
                 with_vars(applied, view.vars)}

              {:error, reason} ->
                {:skip, failed(step, context, reason, exchange_id(phase, message, pipeline))}
            end
        end

      other ->
        failure = "invalid result #{inspect(other, limit: 5)}"
        {:skip, failed(step, context, failure, exchange_id(phase, message, pipeline))}
    end
  catch
    kind, reason ->
      failure = caught_message(kind, reason, __STACKTRACE__)
      {:skip, failed(step, context, failure, exchange_id(phase, message, pipeline))}
  end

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

  # A step that wrote records the variables after it (FR-033), when there
  # are any.
  defp with_vars(outcome, vars) when map_size(vars) == 0, do: outcome
  defp with_vars(outcome, vars), do: Map.put(outcome, :vars, vars)

  defp body_view(:request_body, body, exchange),
    do: %{
      Location.empty_view()
      | request: exchange.request,
        request_body: body,
        vars: exchange.vars
    }

  defp body_view(:response_body, body, exchange) do
    %{
      Location.empty_view()
      | request: exchange.request,
        request_body: exchange.request_body,
        response: exchange.response,
        response_body: body,
        vars: exchange.vars
    }
  end

  defp body_key(:request_body), do: :request_body
  defp body_key(:response_body), do: :response_body

  # `current` is `{body, content_type, exchange}` as the earlier steps left
  # them.
  defp run_body_step(%{error: [_ | _] = errors} = step, _phase, current, _pipeline, index),
    do: {current, outcome(step, index, :unavailable, %{}, Enum.join(errors, "; "))}

  defp run_body_step(step, phase, {body, content_type, exchange} = current, pipeline, index) do
    if licensed?(step) do
      # The prepared context is a literal shared by every exchange; the
      # content type is this message's, as the earlier steps left it.
      context =
        step
        |> step_context(phase, pipeline, index)
        |> Map.put(:content_type, content_type)
        |> with_view(step, fn -> body_view(phase, body, exchange) end)

      call_body(step, phase, current, context, pipeline)
    else
      {current, outcome(step, index, :unlicensed, %{}, nil)}
    end
  end

  defp call_body(step, phase, {body, content_type, exchange} = current, context, pipeline) do
    case apply(step.module, phase, [body, step.opts, context]) do
      {:ok, new_body, %{} = summary} when is_binary(new_body) ->
        {{new_body, content_type, exchange}, outcome(step, context.step, :applied, summary, nil)}

      {:ok, new_body, %{} = summary, %{} = extras} when is_binary(new_body) ->
        applied_with_extras(step, phase, current, new_body, summary, extras, context, pipeline)

      {:skip, reason} ->
        {current, outcome(step, context.step, :skipped, %{reason: reason}, nil)}

      other ->
        # The shape only: a result holds the body, which is never logged.
        failure = "invalid result #{describe_result(other)}"
        {current, failed(step, context, failure, exchange_id(phase, body, pipeline))}
    end
  catch
    kind, reason ->
      failure = caught_message(kind, reason, __STACKTRACE__)
      {current, failed(step, context, failure, exchange_id(phase, body, pipeline))}
  end

  # A step that set a content type or wrote other locations: the content
  # type is kept when it is one header value, and the writes when every
  # one is allowed and succeeds; otherwise the step fails, leaving body,
  # type and exchange as they stood.
  defp applied_with_extras(step, phase, current, new_body, summary, extras, context, pipeline) do
    {body, content_type, exchange} = current

    with {:ok, new_type} <- extra_content_type(Map.get(extras, :content_type), content_type),
         {:ok, new_body, exchange, outcome} <-
           body_writes(
             step,
             phase,
             new_body,
             exchange,
             Map.get(extras, :writes, []),
             summary,
             context
           ) do
      {{new_body, new_type, exchange}, outcome}
    else
      {:error, failure} ->
        {current, failed(step, context, failure, exchange_id(phase, body, pipeline))}
    end
  end

  defp extra_content_type(nil, content_type), do: {:ok, content_type}

  defp extra_content_type(value, _content_type) do
    case ReactiveProxy.Plugin.check_content_type(value) do
      :ok -> {:ok, value}
      {:error, reason} -> {:error, "invalid content type: #{reason}"}
    end
  end

  defp body_writes(step, _phase, new_body, exchange, [], summary, context),
    do: {:ok, new_body, exchange, outcome(step, context.step, :applied, summary, nil)}

  defp body_writes(step, phase, new_body, exchange, writes, summary, context) do
    with {:ok, view} <- write_all(body_view(phase, new_body, exchange), writes, phase) do
      exchange = %{exchange | vars: view.vars, request: view.request, response: view.response}
      applied = outcome(step, context.step, :applied, summary, nil)
      {:ok, Map.fetch!(view, body_key(phase)), exchange, with_vars(applied, view.vars)}
    end
  end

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
  defp exchange_id(:request, %{} = request, _pipeline),
    do: Map.get(request, :id) || Logger.metadata()[:exch_id]

  defp exchange_id(_phase, _message, pipeline) do
    case Map.get(pipeline, :execution_data) do
      %{exchange_id: exchange_id} when not is_nil(exchange_id) -> exchange_id
      _ -> Logger.metadata()[:exch_id]
    end
  end

  # The context prepared for `phase`, or nil when the step does not run in
  # it. A step built by hand (not by `prepare/2`) has its context worked
  # out here.
  defp step_context(%{contexts: contexts}, phase, _pipeline, _index),
    do: Map.get(contexts, phase)

  defp step_context(step, phase, pipeline, index) do
    if asks_for?(step, phase), do: context(pipeline_identity(pipeline), index, phase)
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
  defp asks_for?(%{needs: needs}, phase), do: phase in needs

  defp asks_for?(step, phase) do
    function_exported?(step.module, phase, 3) and phase in step.module.requirements(step.opts)
  end

  defp failed(step, context, message, exchange_id) do
    Logger.error(
      "Pipeline #{inspect(context.pipeline_name)} (#{context.pipeline_id}) " <>
        "step #{label(context.step, Map.get(step, :id), step.plugin)} failed in #{context.phase} " <>
        "for exchange #{exchange_id || "unknown"}: #{message}"
    )

    :telemetry.execute(
      [:reactive_proxy, :pipelines, :step, :error],
      %{count: 1},
      %{
        plugin: step.plugin,
        step_id: Map.get(step, :id),
        pipeline_id: context.pipeline_id,
        tenant_id: context.tenant_id,
        step: context.step,
        phase: context.phase,
        exchange_id: exchange_id
      }
    )

    outcome(step, context.step, :failed, %{}, message)
  end

  defp outcome(step, index, outcome, summary, error) do
    base = %{step: index, plugin: step.plugin, outcome: outcome, summary: summary, error: error}

    # `id` is absent from a step prepared (and embedded by a compile)
    # before steps had ids, and nil for one stored before then.
    base =
      case step do
        %{id: step_id} when is_binary(step_id) -> Map.put(base, :id, step_id)
        _step -> base
      end

    # `skipped` is absent from a step built by hand, or prepared (and
    # embedded by a compile) before lenient loading.
    case step do
      %{skipped: [_ | _] = skipped} -> Map.put(base, :skipped_entries, skipped)
      _step -> base
    end
  end

  defp context(identity, index, phase) do
    %{
      tenant_id: Map.get(identity, :tenant_id),
      pipeline_id: Map.get(identity, :pipeline_id),
      pipeline_name: Map.get(identity, :pipeline_name),
      step: index,
      phase: phase
    }
  end

  # A pipeline from the interpreted cache names itself `id`/`name`; the
  # compiled payload `pipeline_id`/`pipeline_name`.
  defp pipeline_identity(pipeline) do
    %{
      tenant_id: Map.get(pipeline, :tenant_id),
      pipeline_id: Map.get(pipeline, :id) || Map.get(pipeline, :pipeline_id),
      pipeline_name: Map.get(pipeline, :name) || Map.get(pipeline, :pipeline_name)
    }
  end
end
