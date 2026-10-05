defmodule ReactiveProxy.Pipelines.Runner do
  @moduledoc """
  Runs a matched pipeline's steps. The only caller of plugin phases.

  `prepare/2` turns stored steps (`%{"plugin" => id, "settings" => map}`)
  into prepared ones once — the interpreted cache and the compiler both use
  it — and every later call works on the prepared form:

      %{plugin: id, module: module | nil, feature: atom | nil, opts: term,
        error: [String.t()] | nil, contexts: %{phase => context},
        needs: [phase]}

  `module` is `nil` when the plugin is not installed; `error` holds the
  reason a step cannot run (not installed, or settings its plugin refuses).
  Everything a request would otherwise work out per step is worked out
  here: the plugin's licence `feature`, the `context` each phase the plugin
  exports is called with, and the phases its `requirements/1` name
  (`needs`). The compiler embeds the result as a literal, so the request
  path builds none of it.

  In every phase steps run in list order. For each step the runner:

    * skips it as `:unavailable` when it has an `error`;
    * skips it as `:unlicensed` when its plugin's feature is not enabled
      (asked on every run, so a licence change applies to the next request);
    * otherwise calls the phase inside a rescue. A raise or a result outside
      the contract (including the reserved `{:halt, …}`) is logged, emitted
      as `[:reactive_proxy, :pipelines, :step, :error]`, recorded as
      `:failed`, and the message continues as it was before that step.

  Every outcome carries its step's position (`step`), so outcomes of later
  phases can be put next to the request phase's.

  A pipeline's directives merge earliest first, and `merge_directives/1`
  merges pipelines the same way, so the first step to set a key wins.
  """

  require Logger

  alias ReactiveProxy.Plugins

  @phases [:request, :response, :request_body, :response_body]

  @type phase :: :request | :response | :request_body | :response_body

  @type prepared_step :: %{
          plugin: String.t() | nil,
          module: module() | nil,
          feature: atom() | nil,
          opts: term(),
          error: [String.t()] | nil,
          contexts: %{optional(phase()) => map()},
          needs: [phase()]
        }

  @type outcome :: %{
          step: non_neg_integer(),
          plugin: String.t() | nil,
          outcome: :applied | :unlicensed | :unavailable | :failed | :skipped,
          summary: map(),
          error: String.t() | nil
        }

  @type pipeline :: %{
          required(:steps) => [prepared_step()],
          optional(:id) => String.t(),
          optional(:name) => String.t(),
          optional(:tenant_id) => String.t()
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

    case Plugins.fetch(id) do
      {:ok, module} ->
        case module.init(settings) do
          {:ok, opts} ->
            exported = Enum.filter(@phases, &function_exported?(module, &1, 3))

            %{
              plugin: id,
              module: module,
              feature: module.__plugin__().feature,
              opts: opts,
              error: nil,
              contexts: Map.new(exported, &{&1, context(identity, index, &1)}),
              needs: Enum.filter(module.requirements(opts), &(&1 in exported))
            }

          {:error, messages} ->
            Logger.warning(
              "Pipeline step #{inspect(id)} has settings it refuses: #{inspect(messages)}"
            )

            unavailable(id, module, module.__plugin__().feature, messages)
        end

      :error ->
        Logger.warning("Pipeline step uses plugin #{inspect(id)}, which is not installed")
        unavailable(id, nil, nil, ["plugin #{inspect(id)} is not installed"])
    end
  end

  defp prepare_step(other, _index, _identity) do
    Logger.warning("Pipeline step is not an object: #{inspect(other)}")
    unavailable(nil, nil, nil, ["step is not an object"])
  end

  defp unavailable(id, module, feature, errors) do
    %{
      plugin: id,
      module: module,
      feature: feature,
      opts: nil,
      error: errors,
      contexts: %{},
      needs: []
    }
  end

  @doc """
  Runs the request phase of one pipeline. Returns the request after every
  step, the pipeline's merged directives and one outcome per step.
  """
  @spec run_request(pipeline(), map()) :: {map(), ReactiveProxy.Plugin.directives(), [outcome()]}
  # A plain loop rather than `Enum.with_index/1` + `reduce`: this runs once
  # per matched pipeline on every request, compiled or interpreted.
  def run_request(pipeline, request),
    do: run_request_steps(pipeline.steps, 0, pipeline, request, %{}, [])

  defp run_request_steps([], _index, _pipeline, request, directives, outcomes),
    do: {request, directives, :lists.reverse(outcomes)}

  defp run_request_steps([step | rest], index, pipeline, request, directives, outcomes) do
    case run_head(step, :request, request, pipeline, index) do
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
    {response, outcomes} =
      Enum.reduce(pipelines, {response, []}, fn pipeline, {resp, outs} ->
        {resp, pipeline_outs} =
          reduce_asking(pipeline, :response, resp, fn step, index, r ->
            case run_head(step, :response, r, pipeline, index) do
              {:ok, new_r, _extras, outcome} -> {new_r, outcome}
              {:skip, outcome} -> {r, outcome}
            end
          end)

        {resp, [Enum.reverse(pipeline_outs) | outs]}
      end)

    {response, Enum.reverse(outcomes)}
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
  order, on the decoded body. Returns the body and, per pipeline, the
  outcomes of the steps that asked.
  """
  @spec run_body([pipeline()], :request_body | :response_body, binary()) ::
          {binary(), [[outcome()]]}
  def run_body(pipelines, phase, body) when phase in [:request_body, :response_body] do
    {body, outcomes} =
      Enum.reduce(pipelines, {body, []}, fn pipeline, {b, outs} ->
        {b, pipeline_outs} =
          reduce_asking(pipeline, phase, b, fn step, index, current ->
            run_body_step(step, phase, current, pipeline, index)
          end)

        {b, [Enum.reverse(pipeline_outs) | outs]}
      end)

    {body, Enum.reverse(outcomes)}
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

  defp run_head(%{error: [_ | _] = errors} = step, _phase, _message, _pipeline, index),
    do: {:skip, outcome(step, index, :unavailable, %{}, Enum.join(errors, "; "))}

  defp run_head(step, phase, message, pipeline, index) do
    cond do
      not licensed?(step) ->
        {:skip, outcome(step, index, :unlicensed, %{}, nil)}

      context = step_context(step, phase, pipeline, index) ->
        call_head(step, phase, message, context)

      true ->
        {:skip, outcome(step, index, :skipped, %{}, nil)}
    end
  end

  defp call_head(step, phase, message, context) do
    case apply(step.module, phase, [message, step.opts, context]) do
      {:cont, %{} = new_message} ->
        {:ok, new_message, %{}, outcome(step, context.step, :applied, %{}, nil)}

      {:cont, %{} = new_message, %{} = extras} ->
        summary = Map.get(extras, :summary, %{})
        {:ok, new_message, extras, outcome(step, context.step, :applied, summary, nil)}

      other ->
        {:skip, failed(step, context, "invalid result #{inspect(other, limit: 5)}")}
    end
  rescue
    error -> {:skip, failed(step, context, Exception.message(error))}
  end

  defp run_body_step(%{error: [_ | _] = errors} = step, _phase, body, _pipeline, index),
    do: {body, outcome(step, index, :unavailable, %{}, Enum.join(errors, "; "))}

  defp run_body_step(step, phase, body, pipeline, index) do
    if licensed?(step) do
      call_body(step, phase, body, step_context(step, phase, pipeline, index))
    else
      {body, outcome(step, index, :unlicensed, %{}, nil)}
    end
  end

  defp call_body(step, phase, body, context) do
    case apply(step.module, phase, [body, step.opts, context]) do
      {:ok, new_body, %{} = summary} when is_binary(new_body) ->
        {new_body, outcome(step, context.step, :applied, summary, nil)}

      {:skip, reason} ->
        {body, outcome(step, context.step, :skipped, %{reason: reason}, nil)}

      other ->
        {body, failed(step, context, "invalid result #{inspect(other, limit: 5)}")}
    end
  rescue
    error -> {body, failed(step, context, Exception.message(error))}
  end

  # The context prepared for `phase`, or nil when the plugin does not
  # export it. A step built by hand (not by `prepare/2`) has its context
  # worked out here.
  defp step_context(%{contexts: contexts}, phase, _pipeline, _index),
    do: Map.get(contexts, phase)

  defp step_context(%{module: module}, phase, pipeline, index) do
    if function_exported?(module, phase, 3),
      do: context(pipeline_identity(pipeline), index, phase)
  end

  # The plugin's feature is read at prepare time, so a step whose plugin has
  # no gate costs no registry call. A gated step asks `Licensing` on every
  # run, so a licence change applies to the next request.
  defp licensed?(%{feature: nil}), do: true
  defp licensed?(%{feature: feature}), do: ReactiveProxy.Licensing.feature_enabled?(feature)
  defp licensed?(%{module: module}), do: Plugins.licensed?(module)

  defp asks_for?(%{error: [_ | _]}, _phase), do: false
  defp asks_for?(%{module: nil}, _phase), do: false
  defp asks_for?(%{needs: needs}, phase), do: phase in needs

  defp asks_for?(step, phase) do
    function_exported?(step.module, phase, 3) and phase in step.module.requirements(step.opts)
  end

  defp failed(step, context, message) do
    Logger.error(
      "Pipeline #{inspect(context.pipeline_name)} (#{context.pipeline_id}) step #{context.step} " <>
        "(#{step.plugin}) failed in #{context.phase}: #{message}"
    )

    :telemetry.execute(
      [:reactive_proxy, :pipelines, :step, :error],
      %{count: 1},
      %{
        plugin: step.plugin,
        pipeline_id: context.pipeline_id,
        tenant_id: context.tenant_id,
        step: context.step,
        phase: context.phase
      }
    )

    outcome(step, context.step, :failed, %{}, message)
  end

  defp outcome(step, index, outcome, summary, error),
    do: %{step: index, plugin: step.plugin, outcome: outcome, summary: summary, error: error}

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
