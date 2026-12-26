defmodule AlterneraWeb.PipelinesLive.FlowRuns do
  @moduledoc """
  The flow's preview calls, as the pipeline editor makes them: a step that
  reaches outside the proxy (a Request step, a Call) is **Run** for real
  and its output kept on the saved pipeline for later previews, or given
  the call it made when the preview's exchange went through (**Use the
  recorded call**), or its kept output **Forget**-ten; the Upstream step
  is **Called now**, its response used instead of the recording, until
  **Use the recording again**. The work is `Pipelines.ApiActions`'
  (`run_step/2`, `use_recorded_call/2`, `forget_step_output/2`), the
  controls the editor's own (`Editor.NodeCard.step_run/1`).

  The state is the preview's `runs` (`FlowState`): the step running, the
  last failure, the outputs kept on the pipeline and the calls the
  exchange recorded. A run sends a request, so it runs off the host's
  process (`take/2`, the host's `start_async(:flow_run_step, …)`, then
  `ran/3`); the dry run follows with the new output. Only on a saved
  pipeline (the outputs are kept on it) its writer may change, against an
  exchange that is stored (not a linked exchange's copy).
  """

  use AlterneraWeb, :html

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Catalogue
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PreviewUpstream
  alias Alternera.Pipelines.StepKinds
  alias AlterneraWeb.PipelinesLive.Editor.NodeCard
  alias AlterneraWeb.PipelinesLive.Editor.PreviewRuntime
  alias AlterneraWeb.PipelinesLive.Editor.Save
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.PreviewPanel

  @type t :: %{
          running: String.t() | nil,
          due: String.t() | nil,
          error: %{step_id: String.t(), message: String.t()} | nil,
          outputs: map(),
          recorded: %{String.t() => String.t()},
          exchange_id: String.t() | nil
        }

  @doc """
  The runs of a preview of `pipeline` against `exchange_id`: the outputs
  kept on the pipeline and the calls the exchange recorded. On a linked
  exchange's copy (`copy?`) nothing can be run: there is no stored
  exchange to run against. `recorded_steps`: the step entries
  `ApiActions.recorded_steps/4` already read for the pipeline on the
  exchange, or nil to read them here.
  """
  @spec load(map(), String.t(), boolean(), term(), String.t(), [map()] | nil) :: t()
  def load(pipeline, exchange_id, copy?, user, tenant_id, recorded_steps \\ nil) do
    saved? = saved?(pipeline)
    exchange_id = if copy?, do: nil, else: exchange_id

    %{
      running: nil,
      due: nil,
      error: nil,
      outputs: if(saved?, do: outputs(pipeline.id, user, tenant_id), else: %{}),
      recorded:
        cond do
          not saved? or is_nil(exchange_id) ->
            %{}

          is_list(recorded_steps) ->
            ApiActions.recorded_calls_of(recorded_steps)

          true ->
            ApiActions.recorded_calls(to_string(pipeline.id), exchange_id, user, tenant_id)
        end,
      exchange_id: exchange_id
    }
  end

  @doc "Whether `state`'s steps can be run: a saved pipeline its viewer may change, on a stored exchange. Not in a request's draft: a run keeps its output on the pipeline."
  @spec can_run?(FlowState.t()) :: boolean()
  def can_run?(%{preview: %{runs: %{exchange_id: id}}} = state) when is_binary(id),
    do:
      state.can_write? and saved?(state.pipeline) and not FlowRequestDraft.draft?(state) and
        not FlowState.historical?(state) and
        not FlowState.view_only?(state)

  def can_run?(_state), do: false

  @doc "Asks for `step_id`'s run (the Upstream's key for a call of the upstream); the host starts it."
  @spec request(FlowState.t(), String.t()) :: FlowState.t()
  def request(%{preview: %{runs: %{running: nil} = runs} = preview} = state, step_id) do
    if can_run?(state) do
      %{state | preview: %{preview | runs: %{runs | due: step_id, error: nil}}}
    else
      Logger.warning(
        "Pipeline flow: run of #{step_id} on #{state.pipeline.id} refused: cannot run"
      )

      state
    end
  end

  def request(state, step_id) do
    Logger.info("Pipeline flow: run of #{step_id} ignored: another one is running")
    state
  end

  @doc "The run asked for, as a function the host runs off its process: `{state, fun | nil}`."
  @spec take(FlowState.t(), term()) :: {FlowState.t(), (-> term()) | nil}
  def take(%{preview: %{runs: %{due: step_id} = runs} = preview} = state, user)
      when is_binary(step_id) do
    arguments = arguments(state, step_id)
    context = %{actor: user, tenant: state.tenant_id}
    fun = fn -> {step_id, ApiActions.run_step(arguments, context)} end
    {%{state | preview: %{preview | runs: %{runs | due: nil, running: step_id}}}, fun}
  end

  def take(state, _user), do: {state, nil}

  @doc """
  The `:flow_run_step` result: the outputs read again and the dry run due
  with them; a failure (the call's own, or the run's) on the step.
  """
  @spec ran(FlowState.t(), term(), term()) :: FlowState.t()
  def ran(%{preview: %{runs: %{} = runs}} = state, result, user) do
    step_id = runs.running

    error =
      case result do
        {:ok, {_step, {:ok, %{run: nil, upstream: %{play_error: message}}}}}
        when is_binary(message) ->
          Logger.error(
            "Pipeline flow: running #{step_id} of #{state.pipeline.id} failed: #{message}"
          )

          %{step_id: step_id, message: message}

        {:ok, {_step, {:ok, _shown}}} ->
          nil

        {:ok, {_step, {:error, error}}} ->
          failed(state, step_id, "run", error)

        {:exit, reason} ->
          Logger.error(
            "Pipeline flow: running #{step_id} of #{state.pipeline.id} exited: #{inspect(reason)}"
          )

          %{step_id: step_id, message: "Running the step failed."}
      end

    state |> put_runs(%{runs | running: nil, error: error}) |> reload(user)
  end

  def ran(state, _result, _user), do: state

  @doc "Keeps, as `step_id`'s output, the call it made on the preview's exchange; sends nothing."
  @spec use_recorded(FlowState.t(), String.t(), term()) :: FlowState.t()
  def use_recorded(state, step_id, user) do
    if can_run?(state) do
      case ApiActions.use_recorded_call(arguments(state, step_id), %{
             actor: user,
             tenant: state.tenant_id
           }) do
        {:ok, _shown} ->
          state |> put_error(nil) |> reload(user)

        {:error, error} ->
          put_error(state, failed(state, step_id, "use the recorded call of", error))
      end
    else
      state
    end
  end

  @doc "Forgets `step_id`'s kept output: the preview runs it dry again (the Upstream on the recording)."
  @spec forget(FlowState.t(), String.t(), term()) :: FlowState.t()
  def forget(state, step_id, user) do
    if can_run?(state) do
      arguments = %{pipeline_id: to_string(state.pipeline.id), step_id: step_id}

      case ApiActions.forget_step_output(arguments, %{actor: user, tenant: state.tenant_id}) do
        {:ok, _forgotten} -> state |> put_error(nil) |> reload(user)
        {:error, error} -> put_error(state, failed(state, step_id, "forget the output of", error))
      end
    else
      state
    end
  end

  @doc "The outputs a dry run uses: the ones kept on the pipeline, read with the preview."
  @spec outputs(FlowState.t()) :: map() | nil
  def outputs(%{preview: %{runs: %{outputs: outputs}}}), do: outputs
  def outputs(_state), do: nil

  # ── the controls ──────────────────────────────────────────────────────

  @doc """
  A step's controls in its details, for a step of this pipeline that
  reaches outside the proxy (the editor's Run row), or for the Upstream
  step (Call upstream now); nothing for any other.
  """
  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def controls(assigns) do
    %{flow: flow, node: node} = assigns

    assigns =
      assign(assigns,
        kind: kind(flow, node),
        runs: runs_of(flow)
      )

    ~H"""
    <%= case {@kind, @runs} do %>
      <% {:outside, %{} = runs} -> %>
        <section id={"#{@id}-runs"}>
          <h3 class="alternera-flow-details-heading">Its call</h3>
          <NodeCard.step_run
            step_id={@node.step_id}
            run={run_map(@flow, runs, @current_user)}
            myself={@target}
            dom_prefix={"#{@id}-"}
          />
        </section>
      <% {:upstream, %{} = runs} -> %>
        <.upstream_call id={@id} flow={@flow} runs={runs} target={@target} />
      <% _none -> %>
    <% end %>
    """
  end

  @doc """
  What the canvas needs to draw each node's Play button (`play/2`,
  `play_button/1`): nil unless the steps can be run (`can_run?/1`) and the
  Configuration tab is on, the one whose step details offer Run (Tests
  shows no step details; Executions and History are about what ran).
  """
  @spec canvas(FlowState.t()) :: map() | nil
  def canvas(%{details_tab: :configuration} = flow) do
    with %{} = runs <- runs_of(flow),
         true <- can_run?(flow) and not FlowState.recorded_view?(flow) do
      %{running: runs.running, outputs: runs.outputs, upstream: upstream(flow)}
    else
      _none -> nil
    end
  end

  def canvas(_flow), do: nil

  @doc """
  A step's Play button on the canvas, or nil: Run (Run again once it has
  an output) for a step of this pipeline that reaches outside the proxy,
  Call upstream now (Call again) for the Upstream step when it can be
  called; nil for any other step, and when the steps cannot be run
  (`canvas/1` gave nil). What `play_button/1` draws.
  """
  @spec play(map() | nil, map()) :: map() | nil
  def play(%{} = runs, %{kind: :step, step_id: step_id, path: path} = node)
      when is_binary(step_id) and is_binary(path) do
    # A wrapper's or a callee's steps carry a scope (`FlowState.split_scope/1`):
    # only this pipeline's steps run.
    if elem(FlowState.split_scope(path), 0) == nil,
      do: play_for(step_kind(node), runs, step_id)
  end

  def play(_runs, _node), do: nil

  defp play_for(:upstream, runs, _step_id), do: upstream_play(runs)
  defp play_for(:outside, runs, step_id), do: step_play(runs, step_id)
  defp play_for(nil, _runs, _step_id), do: nil

  @doc """
  The Play button `play/2` describes: the same `run_step` event as the
  step details' controls (`controls/1`). Outside the node's own button,
  which may hold no other: the caller places it over the node's corner.
  The hook leaves a click on it alone (`data-flow-play`): it runs, and
  does not pick the step.
  """
  attr :id, :string, required: true
  attr :play, :map, required: true, doc: "`play/2`"
  attr :target, :any, default: nil
  attr :class, :any, default: nil

  def play_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      data-flow-play
      phx-click="run_step"
      phx-value-step-id={@play.step_id}
      phx-target={@target}
      disabled={@play.busy?}
      data-running={@play.running? && "true"}
      data-confirm={@play.confirm}
      aria-label={@play.label}
      title={@play.title}
      class={["alternera-icon-btn alternera-flow-play", @class]}
    >
      <.icon
        name={if(@play.running?, do: "hero-arrow-path", else: "hero-play")}
        class={["h-3.5 w-3.5", @play.running? && "animate-spin"]}
      />
    </button>
    """
  end

  defp step_play(runs, step_id) do
    running? = runs.running == step_id
    label = NodeCard.run_label(Map.has_key?(runs.outputs, step_id))

    %{
      step_id: step_id,
      running?: running?,
      busy?: not is_nil(runs.running),
      confirm: nil,
      label: label,
      title:
        if(running?,
          do: NodeCard.run_title(true),
          else: label <> ". " <> NodeCard.run_title(false)
        )
    }
  end

  # Only while the upstream can be called: when a step answers there is
  # nothing to call, and the details say why.
  defp upstream_play(%{upstream: %{playable?: true} = upstream} = runs) do
    key = PreviewUpstream.key()
    running? = runs.running == key
    label = upstream_label(Map.has_key?(runs.outputs, key))

    %{
      step_id: key,
      running?: running?,
      busy?: not is_nil(runs.running),
      confirm: upstream_confirm(upstream),
      label: label,
      title: if(running?, do: "Calling the upstream", else: label <> ". " <> upstream_title())
    }
  end

  defp upstream_play(_runs), do: nil

  defp upstream_title,
    do:
      "Send the request as the steps above leave it to the upstream, and run the steps below on its response"

  defp upstream_label(true = _called?), do: "Call again"
  defp upstream_label(false), do: "Call upstream now"

  # A call that is not safe to send again is confirmed first.
  defp upstream_confirm(%{safe_method?: false, forwarded: forwarded}),
    do: "This sends #{PreviewPanel.upstream_call(forwarded)} to the upstream again. Continue?"

  defp upstream_confirm(_upstream), do: nil

  # A preview's runs; none without a preview (`:none`, or not read yet).
  defp runs_of(%{preview: %{runs: %{} = runs}}), do: runs
  defp runs_of(_flow), do: nil

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :runs, :map, required: true
  attr :target, :any, default: nil

  defp upstream_call(assigns) do
    key = PreviewUpstream.key()
    upstream = upstream(assigns.flow)

    assigns =
      assign(assigns,
        key: key,
        upstream: upstream,
        running?: assigns.runs.running == key,
        called?: Map.has_key?(assigns.runs.outputs, key),
        callable?: is_map(upstream) and upstream.playable? == true,
        can?: can_run?(assigns.flow),
        error:
          case assigns.runs.error do
            %{step_id: ^key, message: message} -> message
            _other -> upstream && Map.get(upstream, :play_error)
          end
      )

    ~H"""
    <section :if={@can? or @called?} id={"#{@id}-upstream-call"}>
      <h3 class="alternera-flow-details-heading">The upstream</h3>
      <div class="flex flex-wrap items-center gap-2 text-xs">
        <button
          :if={@can?}
          type="button"
          id={"#{@id}-upstream-call-now"}
          phx-click="run_step"
          phx-value-step-id={@key}
          phx-target={@target}
          disabled={not @callable? or not is_nil(@runs.running)}
          data-confirm={@upstream && upstream_confirm(@upstream)}
          title={if @callable?, do: upstream_title(), else: upstream_uncallable(@upstream)}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          <%= cond do %>
            <% @running? -> %>
              <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Calling…
            <% true -> %>
              <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> {upstream_label(@called?)}
          <% end %>
        </button>
        <button
          :if={@can? and @called?}
          type="button"
          id={"#{@id}-upstream-forget"}
          phx-click="forget_step_output"
          phx-value-step-id={@key}
          phx-target={@target}
          title="Forget the response of your call: the steps below run on the recorded one again"
          class="text-blue-600 hover:underline dark:text-blue-400"
        >
          Use the recording again
        </button>
        <span :if={not @called?} class="text-gray-500 dark:text-gray-400">
          The preview uses the recorded response.
        </span>
        <span :if={@called?} class="text-gray-500 dark:text-gray-400">
          The preview uses your call's response.
        </span>
      </div>
      <p
        :if={@error}
        id={"#{@id}-upstream-call-error"}
        role="alert"
        class="mt-1 text-xs text-red-700 dark:text-red-400 break-words"
      >
        {@error}
      </p>
    </section>
    """
  end

  defp upstream_uncallable(%{unplayable_reason: reason}) when is_binary(reason),
    do: "Cannot call: " <> reason

  defp upstream_uncallable(_upstream), do: "No request to call the upstream with"

  # What a node's controls are: a step of this pipeline that reaches
  # outside, the Upstream step, or none; none As recorded, which runs
  # nothing (`FlowState.recorded_view?/1`).
  defp kind(flow, %{kind: :step, pipeline_id: pipeline_id} = node) do
    cond do
      FlowState.recorded_view?(flow) -> nil
      pipeline_id != to_string(flow.pipeline.id) or not is_binary(node.step_id) -> nil
      true -> step_kind(node)
    end
  end

  defp kind(_flow, _node), do: nil

  # The Upstream step calls the upstream (Call upstream now) when it is the
  # flow's pivot, enabled (`Pipelines.Flow.pivot?/1`); any other step runs
  # (Run) only when its plugin reaches outside the proxy.
  defp step_kind(%{plugin: plugin} = node) do
    cond do
      plugin == "upstream" -> if Map.get(node, :pivot?) == true, do: :upstream
      side_effect?(plugin) -> :outside
      true -> nil
    end
  end

  defp step_kind(_node), do: nil

  defp side_effect?(plugin_id) when is_binary(plugin_id) do
    case StepKinds.fetch(plugin_id) do
      {:ok, module} -> Catalogue.side_effect?(module)
      _error -> false
    end
  end

  defp side_effect?(_plugin_id), do: false

  # The editor's Run row takes this.
  defp run_map(flow, runs, user) do
    dry = with %{dry: dry} <- flow.preview, do: dry

    %{
      running: runs.running,
      recorded_calls: runs.recorded,
      outputs: PreviewRuntime.card_outputs(dry, runs.outputs),
      run_error: runs.error,
      read_only: not can_run?(flow),
      can_run: can_run?(flow),
      current_user: user
    }
  end

  defp upstream(%{preview: %{dry: {:ok, %{upstream: %{} = upstream}}}}), do: upstream
  defp upstream(_flow), do: nil

  # ── helpers ───────────────────────────────────────────────────────────

  defp arguments(state, step_id) do
    %{
      pipeline_id: to_string(state.pipeline.id),
      step_id: step_id,
      exchange_id: state.preview.runs.exchange_id,
      pipeline: FlowState.preview_pipeline(state)
    }
  end

  # The outputs and recorded calls read again; the dry run runs with them.
  defp reload(%{preview: %{runs: runs}} = state, user) do
    runs = %{
      runs
      | outputs: outputs(state.pipeline.id, user, state.tenant_id),
        recorded:
          ApiActions.recorded_calls(
            to_string(state.pipeline.id),
            runs.exchange_id,
            user,
            state.tenant_id
          )
    }

    state |> put_runs(runs) |> FlowState.dry_run_again()
  end

  defp put_runs(%{preview: preview} = state, runs),
    do: %{state | preview: %{preview | runs: runs}}

  defp put_error(%{preview: %{runs: runs}} = state, error),
    do: put_runs(state, %{runs | error: error})

  defp failed(state, step_id, what, error) do
    Logger.error(
      "Pipeline flow: failed to #{what} step #{step_id} of #{state.pipeline.id}: #{inspect(error)}"
    )

    message =
      case error do
        %Ash.Error.Forbidden{} ->
          "Only someone who may edit this pipeline can run its steps or change their outputs."

        error ->
          Save.format_error(error)
      end

    %{step_id: step_id, message: message}
  end

  defp saved?(%{id: id}) when is_binary(id), do: not String.starts_with?(id, "new:")
  defp saved?(_pipeline), do: false

  # The outputs kept on the pipeline, a private attribute read on its own.
  defp outputs(id, user, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:step_outputs])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, %{step_outputs: %{} = outputs}} ->
        outputs

      {:ok, _none} ->
        %{}

      {:error, error} ->
        Logger.error("Pipeline flow: the step outputs of #{id} not read: #{inspect(error)}")
        %{}
    end
  end
end
