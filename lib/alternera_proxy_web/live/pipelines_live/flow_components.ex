defmodule AlterneraProxyWeb.PipelinesLive.FlowComponents do
  @moduledoc """
  Draws a pipeline's flow (`PipelinesLive.FlowState`): the toolbar, the
  canvas and the details of the step picked, for the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`Workbench.PipelineFlowItem`).

  The canvas is nested flexbox (`ap-flow-*` in `assets/css/app.css`);
  panning, zooming, fit, fullscreen and the orientation are the
  `FlowCanvas` hook's (`assets/js/hooks/flow_canvas.js`), which pushes
  `select_node` to whoever owns the canvas. The other events, with
  `target` as their `phx-target`: `close_node` and `toggle_wrappers`.

  With the wrappers drawn, each wrapper is a frame whose Continue step
  leads into the next one, the pipeline itself innermost, as a request
  passes through them. The links (a Call step's callee, a wrapper, Edit)
  carry `data-workbench-open`, so with the Workbench on they open a tab;
  without it their `href` goes to the page.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.LastMatch
  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup
  alias AlterneraProxyWeb.Workbench.PipelineEditorItem

  @doc """
  The Workbench key of a pipeline's flow tab, previewing `exchange_id`
  (the editor's preview exchange, an exchange's executions) when given,
  opening on its Preview with `view: :preview` (a flow linked from another
  flow's Preview), and at `revision:` when given (`flow_path/3`). The
  third argument may be the view alone, as `:configuration` or `:preview`.
  """
  @spec workbench_key(String.t(), String.t() | nil, keyword() | :configuration | :preview) ::
          String.t()
  def workbench_key(pipeline_id, exchange_id \\ nil, opts \\ []) do
    opts = flow_options(opts)

    "pipeline-flow:#{pipeline_id}" <>
      flow_query(exchange_id, Keyword.take(opts, [:view, :revision]))
  end

  @doc """
  The flow page of a pipeline: the link's `href` when the Workbench is off.

  `view: :preview` opens it on its Preview; `revision:` draws the pipeline
  as it was at that revision (what an exchange recorded it ran at,
  `Pipelines.Revisions`), and `tenant_id:` is the tab's tenant, where a
  deleted pipeline's versions are read. The third argument may be the view
  alone, as `workbench_key/3` takes it.
  """
  @spec flow_path(String.t(), String.t() | nil, keyword() | :configuration | :preview) ::
          String.t()
  def flow_path(pipeline_id, exchange_id \\ nil, opts \\ []),
    do: "/pipelines/#{pipeline_id}/flow" <> flow_query(exchange_id, flow_options(opts))

  defp flow_options(view) when view in [:configuration, :preview], do: [view: view]
  defp flow_options(opts) when is_list(opts), do: opts

  defp flow_query(exchange_id, opts) do
    query =
      Enum.filter(
        [
          {"exchange", exchange_id},
          {"view", if(Keyword.get(opts, :view) == :preview, do: "preview")},
          {"revision", revision_string(Keyword.get(opts, :revision))},
          {"tenant_id", Keyword.get(opts, :tenant_id)}
        ],
        fn {_key, value} -> is_binary(value) and value != "" end
      )

    if query == [], do: "", else: "?" <> URI.encode_query(query)
  end

  defp revision_string(revision) when is_integer(revision) and revision > 0,
    do: Integer.to_string(revision)

  defp revision_string(_none), do: nil

  attr :id, :string, required: true, doc: "the DOM id of the hook element, and every id's prefix"
  attr :state, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def flow_view(assigns) do
    frames =
      if assigns.state.show_wrappers? and assigns.state.wrappers != [] do
        Enum.map(assigns.state.wrappers, &Map.put(&1, :target?, false)) ++
          [
            %{
              pipeline: assigns.state.pipeline,
              class: nil,
              scope: nil,
              flow: assigns.state.flow,
              target?: true
            }
          ]
      else
        []
      end

    assigns =
      assign(assigns,
        frames: frames,
        ctx: %{
          id: assigns.id,
          called: assigns.state.called,
          outcomes: FlowState.outcomes(assigns.state),
          link_exchange: FlowState.link_exchange(assigns.state),
          view: assigns.state.details_tab,
          calls: if(assigns.state.show_calls?, do: assigns.state.calls, else: %{})
        }
      )

    ~H"""
    <div
      id={@id}
      phx-hook="FlowCanvas"
      phx-target={@target}
      data-orientation="horizontal"
      class="ap-flow ap-card overflow-hidden"
    >
      <div class="flex flex-wrap items-center gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <%!-- What the step details and the diagram show: the steps as set,
             or what they did on the preview exchange (`FlowState.preview`,
             chosen as the editor chooses it, in the row below). --%>
        <div id={"#{@id}-mode"} class="ap-segmented" role="radiogroup" aria-label="Show">
          <button
            type="button"
            role="radio"
            aria-checked={to_string(@state.details_tab == :configuration)}
            phx-click="details_tab"
            phx-value-tab="configuration"
            phx-target={@target}
            class="ap-segment px-3"
          >
            Configuration
          </button>
          <button
            type="button"
            role="radio"
            aria-checked={to_string(@state.details_tab == :preview)}
            phx-click="details_tab"
            phx-value-tab="preview"
            phx-target={@target}
            disabled={@state.preview == :none}
            title={preview_title(@state.preview)}
            class="ap-segment px-3"
          >
            Preview
          </button>
        </div>
        <%= if @state.wrappers == [] do %>
          <span id={"#{@id}-no-wrappers"} class="text-xs text-gray-500 dark:text-gray-400">
            No pipeline wraps this one
          </span>
        <% else %>
          <label class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
            <.switch_button
              id={"#{@id}-wrappers"}
              checked={@state.show_wrappers?}
              phx-click="toggle_wrappers"
              phx-target={@target}
              aria-label="Show the pipelines that wrap this one"
            /> Wrappers ({length(@state.wrappers)})
          </label>
        <% end %>
        <label
          :if={@state.calls != %{}}
          class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200"
        >
          <.switch_button
            id={"#{@id}-calls"}
            checked={@state.show_calls?}
            phx-click="toggle_calls"
            phx-target={@target}
            aria-label="Show the called pipelines inside their Call steps"
          /> Called pipelines ({map_size(@state.calls)})
        </label>
        <span class="flex-1"></span>
        <%!-- The browser's alone (`FlowCanvas`): orientation, zoom, fit,
             fullscreen. --%>
        <div id={"#{@id}-controls"} phx-update="ignore" class="flex flex-wrap items-center gap-2">
          <div class="ap-segmented" role="radiogroup" aria-label="Orientation">
            <button
              type="button"
              role="radio"
              aria-checked="true"
              data-flow-orientation="horizontal"
              class="ap-segment px-3"
            >
              <.icon name="hero-arrow-long-right" class="w-4 h-4 mr-1" /> Horizontal
            </button>
            <button
              type="button"
              role="radio"
              aria-checked="false"
              data-flow-orientation="vertical"
              class="ap-segment px-3"
            >
              <.icon name="hero-arrow-long-down" class="w-4 h-4 mr-1" /> Vertical
            </button>
          </div>
          <button
            type="button"
            data-flow-action="zoom-out"
            class="ap-icon-btn"
            aria-label="Zoom out"
            title="Zoom out (-)"
          >
            <.icon name="hero-minus" class="w-4 h-4" />
          </button>
          <button
            type="button"
            data-flow-action="reset"
            data-flow-zoom-label
            class="ap-btn ap-btn-outline ap-btn-xs min-w-[3.5rem] tabular-nums"
            title="Actual size (0)"
          >
            100%
          </button>
          <button
            type="button"
            data-flow-action="zoom-in"
            class="ap-icon-btn"
            aria-label="Zoom in"
            title="Zoom in (+)"
          >
            <.icon name="hero-plus" class="w-4 h-4" />
          </button>
          <button
            type="button"
            data-flow-action="fit"
            class="ap-btn ap-btn-secondary ap-btn-xs"
            title="Fit to view (F)"
          >
            <.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" /> Fit
          </button>
          <button
            type="button"
            data-flow-action="fullscreen"
            class="ap-btn ap-btn-secondary ap-btn-xs"
            title="Fullscreen"
          >
            <.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
            <span data-flow-fullscreen-label>Fullscreen</span>
          </button>
        </div>
      </div>

      <%!-- Preview: the exchange it runs against, chosen as in the editor
           (`PreviewPanel.selector/1`), and the last match with its
           refresh (`ActivityLinks`). --%>
      <div
        :if={@state.details_tab == :preview}
        id={"#{@id}-preview-bar"}
        class="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700"
      >
        <PreviewPanel.selector
          dom_prefix={"#{@id}-"}
          options={FlowState.preview_options(@state)}
          selected={@state.preview_choice}
          current_user={@current_user}
          target={@target || "##{@id}"}
        />
        <.live_component
          module={AlterneraProxyWeb.PipelinesLive.ActivityLinks}
          id={"#{@id}-activity"}
          id_prefix={"#{@id}-activity"}
          pipeline_id={@state.pipeline.id}
          source_exchange_id={Map.get(@state.pipeline, :source_exchange_id)}
          copy_at={Map.get(@state.pipeline, :linked_exchange_snapshot_at)}
          tenant_id={@state.tenant_id}
          current_user={@current_user}
          editor_last_match={@state.last_match}
          refresh_target={@target || "##{@id}"}
        />
      </div>

      <div
        :if={@state.draft && @state.draft.dirty?}
        id={"#{@id}-draft"}
        class="border-b border-gray-200 bg-white px-3 py-1.5 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300"
      >
        <.icon name="hero-pencil-square" class="w-3.5 h-3.5 mr-1 text-amber-600 dark:text-amber-400" />
        Showing your open draft, with its unsaved changes. A step's changes go into it; save the pipeline in the editor.
      </div>
      <div class="ap-flow-body">
        <div
          class="ap-flow-viewport"
          data-flow-viewport
          tabindex="0"
          aria-label="Pipeline flow. Drag to pan, Ctrl or Cmd and the wheel to zoom."
        >
          <div class="ap-flow-world" data-flow-world>
            <%= if @frames == [] do %>
              <div class="ap-flow-seq ap-flow-main">
                <.terminal side="request" ctx={@ctx} />
                <%= for section <- @state.flow.sections do %>
                  <div class="ap-flow-arrow" aria-hidden="true"></div>
                  <.flow_section section={section} inner={[]} ctx={@ctx} />
                <% end %>
                <div class="ap-flow-arrow" aria-hidden="true"></div>
                <.terminal side="response" ctx={@ctx} />
              </div>
              <.flow_section section={@state.flow.on_error} inner={[]} ctx={@ctx} />
            <% else %>
              <div class="ap-flow-seq ap-flow-main">
                <.terminal side="request" ctx={@ctx} />
                <div class="ap-flow-arrow" aria-hidden="true"></div>
                <.flow_frame frame={hd(@frames)} inner={tl(@frames)} ctx={@ctx} />
                <div class="ap-flow-arrow" aria-hidden="true"></div>
                <.terminal side="response" ctx={@ctx} />
              </div>
            <% end %>
          </div>
        </div>
        <.terminal_details
          :if={@state.selected && @state.selected.kind == :terminal}
          id={@id}
          flow={@state}
          target={@target}
          current_user={@current_user}
        />
        <.node_details
          :if={@state.selected && @state.selected.kind != :terminal}
          id={@id}
          node={@state.selected}
          called={@state.called}
          target={@target}
          pipeline_id={to_string(@state.pipeline.id)}
          flow={@state}
          current_user={@current_user}
        />
      </div>
    </div>
    """
  end

  # A pipeline drawn inside the wrappers: its three sections, its On error
  # under them when it has any, the next pipeline inside its Continue.
  attr :frame, :map, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  defp flow_frame(assigns) do
    ~H"""
    <div
      id={"#{@ctx.id}-frame-#{@frame.scope || "self"}"}
      class={["ap-flow-frame", @frame.target? && "ap-flow-frame-self"]}
    >
      <header class="ap-flow-frame-head">
        <%= if @frame.target? do %>
          <span class="ap-flow-node-name">{@frame.pipeline.name}</span>
          <span class="ap-pill ap-pill-blue">This pipeline</span>
        <% else %>
          <.link
            navigate={flow_path(@frame.pipeline.id, @ctx.link_exchange, @ctx.view)}
            data-workbench-open={workbench_key(@frame.pipeline.id, @ctx.link_exchange, @ctx.view)}
            class="ap-flow-node-name hover:underline"
            title="This pipeline's own flow"
          >
            {@frame.pipeline.name}
          </.link>
          <span class="ap-pill ap-pill-gray" title={frame_class_title(@frame.class)}>
            {frame_class_label(@frame.class)}
          </span>
        <% end %>
        <span :if={@frame.class != :call} class="ap-flow-node-id">P{@frame.pipeline.priority}</span>
      </header>
      <div class="ap-flow-seq">
        <%= for {section, index} <- Enum.with_index(@frame.flow.sections) do %>
          <div :if={index > 0} class="ap-flow-arrow" aria-hidden="true"></div>
          <.flow_section section={section} scope={@frame.scope} inner={@inner} ctx={@ctx} />
        <% end %>
      </div>
      <.flow_section
        :if={@frame.flow.on_error.nodes != []}
        section={@frame.flow.on_error}
        scope={@frame.scope}
        inner={[]}
        ctx={@ctx}
      />
    </div>
    """
  end

  attr :section, :map, required: true
  attr :scope, :string, default: nil, doc: "the frame's scope among wrappers; nil for none"
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  defp flow_section(assigns) do
    ~H"""
    <section
      id={"#{@ctx.id}-section-#{if @scope, do: "#{@scope}-"}#{@section.key}"}
      class={["ap-flow-section", @section.key == :on_error && "ap-flow-section-error"]}
      aria-label={@section.label}
    >
      <header class="ap-flow-section-label">
        {@section.label}
      </header>
      <.flow_seq nodes={@section.nodes} inner={@inner} ctx={@ctx} />
    </section>
    """
  end

  attr :nodes, :list, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  defp flow_seq(assigns) do
    ~H"""
    <div class="ap-flow-seq">
      <div :if={@nodes == []} class="ap-flow-empty">No steps</div>
      <%= for {node, index} <- Enum.with_index(@nodes) do %>
        <div :if={index > 0} class="ap-flow-arrow" aria-hidden="true"></div>
        <.flow_node node={node} inner={@inner} ctx={@ctx} />
      <% end %>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  # A Call step with its callee drawn inside it (the Called pipelines
  # switch): the step heads a box holding the called pipeline's flow.
  defp flow_node(%{node: %{kind: :step, path: path}, ctx: %{calls: calls}} = assigns)
       when is_map_key(calls, path) do
    assigns =
      assign(
        assigns,
        :frame,
        assigns.ctx.calls |> Map.fetch!(path) |> Map.merge(%{class: :call, target?: false})
      )

    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "ap-flow-container ap-flow-call",
        @node.note && "ap-flow-node-inactive",
        idle?(@node, @ctx) && "ap-flow-node-idle"
      ]}
    >
      <button
        type="button"
        data-flow-node={@node.path}
        class="ap-flow-container-head"
        title={@node.description || @node.summary}
      >
        <span class="ap-flow-node-name">{@node.name}</span>
        <span class="ap-flow-node-id">{@node.id}</span>
        <.outcome_pill outcome={outcome(@node, @ctx)} />
      </button>
      <div class="p-2">
        <.flow_frame frame={@frame} inner={[]} ctx={@ctx} />
      </div>
    </div>
    """
  end

  defp flow_node(%{node: %{kind: :step}} = assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-#{@node.path}"}
      data-flow-node={@node.path}
      class={[
        "ap-flow-node",
        @node.pivot? && "ap-flow-node-pivot",
        @node.note && "ap-flow-node-inactive",
        idle?(@node, @ctx) && "ap-flow-node-idle"
      ]}
      title={@node.description || @node.summary}
    >
      <.outcome_pill outcome={outcome(@node, @ctx)} />
      <span class="ap-flow-node-name">{@node.name}</span>
      <span class="ap-flow-node-id">{@node.id}</span>
      <span :if={@node.summary} class="ap-flow-node-summary">{summary(@node, @ctx.called)}</span>
      <span :if={@node.note} class="ap-pill ap-pill-gray mt-1 self-start">{@node.note}</span>
    </button>
    <%= if @node.continue? and @inner != [] do %>
      <div class="ap-flow-arrow" aria-hidden="true"></div>
      <.flow_frame frame={hd(@inner)} inner={tl(@inner)} ctx={@ctx} />
    <% end %>
    """
  end

  defp flow_node(assigns) do
    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "ap-flow-container",
        @node.pivot? && "ap-flow-node-pivot",
        @node.disabled? && "ap-flow-node-inactive",
        idle?(@node, @ctx) && "ap-flow-node-idle"
      ]}
    >
      <button
        type="button"
        data-flow-node={@node.path}
        class="ap-flow-container-head"
        title={@node.description}
      >
        <span class="ap-flow-node-name">{@node.name}</span>
        <span class="ap-flow-node-id">{@node.id}</span>
        <span :if={@node.summary} class="ap-flow-node-summary">· {@node.summary}</span>
        <.outcome_pill outcome={outcome(@node, @ctx)} />
        <span :if={@node.note} class="ap-pill ap-pill-gray">{@node.note}</span>
      </button>
      <div class="ap-flow-lanes">
        <div :for={lane <- @node.lanes} class="ap-flow-lane">
          <div class="ap-flow-lane-label" title={lane.title}>{lane.label}</div>
          <.flow_seq nodes={lane.nodes} inner={@inner} ctx={@ctx} />
        </div>
      </div>
    </div>
    """
  end

  # The flow's Request and Response ends: a click shows what the preview
  # exchange received and sent.
  attr :side, :string, required: true
  attr :ctx, :map, required: true

  defp terminal(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-#{@side}"}
      data-flow-node={@side}
      class="ap-flow-terminal"
      title={
        if @side == "request",
          do: "What the client sent, on the preview exchange",
          else: "What went back to the client, on the preview exchange"
      }
    >
      {if @side == "request", do: "Request", else: "Response"}
    </button>
    """
  end

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true

  defp terminal_details(assigns) do
    ~H"""
    <aside id={"#{@id}-details"} class="ap-flow-details" aria-label="Exchange details">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">
            {if @flow.selected.side == :request, do: "Request", else: "Response"}
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {if @flow.selected.side == :request,
              do: "What the client sent, and what went on to the upstream.",
              else: "What came back, and what went to the client."}
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="ap-icon-btn shrink-0"
          aria-label="Close the details"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-4 py-3">
        <%= case @flow.preview do %>
          <% %{} = preview -> %>
            <.preview_exchange_line id={@id} preview={preview} />
            <.flow_inputs
              :if={@flow.selected.side == :request}
              id={@id}
              flow={@flow}
              preview={preview}
              current_user={@current_user}
            />
            <.flow_outputs :if={@flow.selected.side == :response} id={@id} preview={preview} />
            <h3 class="ap-flow-details-heading mt-4">
              {if @flow.selected.side == :request, do: "The request", else: "The response"}
            </h3>
            <.live_component
              module={AlterneraProxyWeb.PipelinesLive.FlowExchangeDetails}
              id={"#{@id}-exchange"}
              exchange_id={preview.exchange_id}
              side={@flow.selected.side}
              tenant_id={@flow.tenant_id}
              current_user={@current_user}
            />
          <% _none -> %>
            <p id={"#{@id}-preview-none"} class="text-xs text-gray-500 dark:text-gray-400">
              No exchange to show. Link an exchange in the editor's Details, or send a request
              this pipeline matches: its last match in the hour is used.
            </p>
        <% end %>
      </div>
    </aside>
    """
  end

  # The parameters a call passes, each with the text a viewer is shown of
  # it (`shown`), masked as the variables beside them are
  # (`StepVars.shown/4`, with the exchange's header marks).
  defp shown_parameters(nil, _user, _tenant_id), do: []

  defp shown_parameters(setup, user, tenant_id) do
    values =
      for field <- setup.parameters,
          not is_nil(field.value),
          into: %{},
          do: {field.name, field.value}

    shown =
      StepVars.shown(
        values,
        tenant_id,
        MaskingAccess.scope(user, tenant_id),
        Map.get(setup.inputs, :marks, %{})
      )

    Enum.map(setup.parameters, &Map.put(&1, :shown, Map.get(shown, &1.name, "—")))
  end

  # The Request end: what goes into the pipeline on the preview exchange
  # besides the request, as the dry run takes it (`PreviewSetup`): the
  # parameters a call passes (run as a call), the context the wrappers
  # wrote, and the variables it begins with. Read-only and masked as the
  # editor's Inputs block.
  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :preview, :map, required: true
  attr :current_user, :any, required: true

  defp flow_inputs(assigns) do
    setup = Map.get(assigns.preview, :setup)
    tenant_id = assigns.flow.tenant_id
    pipeline = PreviewSetup.pipeline(assigns.flow.drawn_from, assigns.flow.pipeline)

    assigns =
      assign(assigns,
        parameters: shown_parameters(setup, assigns.current_user, tenant_id),
        as_call?: setup && PreviewSetup.call_values(setup.parameters, pipeline) != nil,
        context:
          if(setup,
            do:
              setup.inputs
              |> PreviewSetup.recorded_context(assigns.current_user, tenant_id)
              |> Enum.sort(),
            else: []
          ),
        variables:
          if(setup,
            do: PreviewSetup.input_rows(setup.inputs, assigns.current_user, tenant_id),
            else: []
          )
      )

    ~H"""
    <section id={"#{@id}-inputs"} class="space-y-3">
      <h3 class="ap-flow-details-heading">Into the pipeline</h3>
      <p
        :if={@parameters == [] and @context == [] and @variables == []}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        Nothing besides the request: no parameters, no context, no variables recorded.
      </p>

      <div :if={@parameters != []} id={"#{@id}-inputs-parameters"}>
        <div class="mb-1 text-xs font-medium text-gray-700 dark:text-gray-200">
          Parameters
          <span class="font-normal text-gray-500 dark:text-gray-400">
            {if @as_call?,
              do: "· passed by the call, run as a call",
              else: "· none passed: run as a pipeline"}
          </span>
        </div>
        <.alternera_detail_list layout="rows" size="xs">
          <:item :for={field <- @parameters} label={field.name} class="break-all font-mono">
            {field.shown}
            <span class="ml-1 ap-pill ap-pill-gray font-sans">{parameter_source(field.source)}</span>
          </:item>
        </.alternera_detail_list>
      </div>

      <div :if={@context != []} id={"#{@id}-inputs-context"}>
        <div class="mb-1 text-xs font-medium text-gray-700 dark:text-gray-200">
          Context
          <span class="font-normal text-gray-500 dark:text-gray-400">· written by the wrappers</span>
        </div>
        <.alternera_detail_list layout="rows" size="xs">
          <:item :for={{name, text} <- @context} label={name} class="break-all font-mono">
            {text}
          </:item>
        </.alternera_detail_list>
      </div>

      <div :if={@variables != []} id={"#{@id}-inputs-variables"}>
        <div class="mb-1 text-xs font-medium text-gray-700 dark:text-gray-200">Variables</div>
        <.alternera_detail_list layout="rows" size="xs">
          <:item :for={row <- @variables} label={row.name} class="break-all font-mono">
            {row.text}
            <span class="ml-1 font-sans text-[11px] text-gray-500 dark:text-gray-400">
              {if row.group == :start, do: "at the start", else: "from the inner pipelines"}{if row.by,
                do: " · set by #{row.by}"}
            </span>
          </:item>
        </.alternera_detail_list>
      </div>
    </section>
    """
  end

  defp parameter_source(:recorded), do: "recorded"
  defp parameter_source(:default), do: "default"
  defp parameter_source(:cut), do: "cut short"
  defp parameter_source(:redacted), do: "redacted"
  defp parameter_source(_none), do: "none"

  # The Response end: what the dry run left in the pipeline's variables
  # (`Preview`'s `variables`, masked by the run).
  attr :id, :string, required: true
  attr :preview, :map, required: true

  defp flow_outputs(assigns) do
    written =
      case Map.get(assigns.preview, :dry) do
        {:ok, %{variables: %{vars: vars, written: %{vars: names}}}} ->
          for name <- names, do: {name, PreviewInputs.text(Map.get(vars, name))}

        _none ->
          []
      end

    assigns = assign(assigns, :written, written)

    ~H"""
    <section id={"#{@id}-outputs"} class="space-y-1">
      <h3 class="ap-flow-details-heading">Out of the pipeline</h3>
      <p :if={@written == []} class="text-xs text-gray-500 dark:text-gray-400">
        The dry run wrote no variable.
      </p>
      <.alternera_detail_list :if={@written != []} layout="rows" size="xs">
        <:item :for={{name, text} <- @written} label={name} class="break-all font-mono">
          {text}
        </:item>
      </.alternera_detail_list>
    </section>
    """
  end

  # Which exchange the Preview and the Request and Response ends show.
  attr :id, :string, required: true
  attr :preview, :map, required: true

  defp preview_exchange_line(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-2 text-xs text-gray-600 dark:text-gray-300">
      <span class="ap-pill ap-pill-gray">{preview_kind_label(@preview.kind)}</span>
      <span :if={exchange_label(@preview.exchange)} class="min-w-0 truncate font-mono">
        {exchange_label(@preview.exchange)}
      </span>
      <span :if={@preview.at}>{LastMatch.relative_time(@preview.at)}</span>
      <.link
        navigate={"/search?" <> URI.encode_query(%{"exchange_id" => @preview.exchange_id})}
        data-workbench-open={"exchange:#{@preview.exchange_id}"}
        class="ml-auto text-blue-600 hover:underline dark:text-blue-400"
      >
        Open exchange
      </.link>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :called, :map, required: true
  attr :target, :any, required: true
  attr :pipeline_id, :string, required: true, doc: "the pipeline the flow is of"
  attr :flow, :map, required: true, doc: "the `FlowState` the node is from"
  attr :current_user, :any, required: true

  # The details of the node picked: what it is and where, Edit step, its
  # policy, and its settings one row each, a long or structured value in a
  # code block of its own (a script's source).
  defp node_details(assigns) do
    {rows, blocks} = settings_parts(assigns.node.settings)
    assigns = assign(assigns, rows: rows, blocks: blocks)

    ~H"""
    <aside id={"#{@id}-details"} class="ap-flow-details" aria-label="Step details">
      <div class="border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="flex items-start gap-2">
          <div class="min-w-0 flex-1">
            <h2 class="text-base font-semibold text-gray-900 dark:text-white">{@node.name}</h2>
            <p class="truncate font-mono text-xs text-gray-500 dark:text-gray-400">{@node.id}</p>
          </div>
          <.link
            :if={@node.step_id}
            id={"#{@id}-details-edit"}
            navigate={editor_path(@node.pipeline_id, FlowState.link_exchange(@flow), @node.step_id)}
            data-workbench-open={
              editor_key(@node.pipeline_id, FlowState.link_exchange(@flow), @node.step_id)
            }
            class="ap-btn ap-btn-secondary ap-btn-xs shrink-0"
            title="Open the pipeline editor at this step"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 mr-1" /> Open in editor
          </.link>
          <%!-- Unlocks the step's form below (`FlowStepEditor`) in place;
               hidden while it is unlocked, where Save and Cancel are. --%>
          <button
            :if={
              @flow.details_tab == :configuration and @flow.can_write? and
                AlterneraProxyWeb.PipelinesLive.FlowStepEditor.editable?(@node)
            }
            type="button"
            id={"#{@id}-details-edit-inline"}
            phx-click="edit"
            phx-target={"##{@id}-step-editor"}
            data-edit-inline
            class="ap-btn ap-btn-secondary ap-btn-xs shrink-0"
            title="Edit this step's settings here"
          >
            <.icon name="hero-pencil" class="w-3.5 h-3.5 mr-1" /> Edit inline
          </button>
          <.help_link topic={:pipeline_flow_step} />
          <button
            type="button"
            id={"#{@id}-details-close"}
            phx-click="close_node"
            phx-target={@target}
            class="ap-icon-btn shrink-0"
            aria-label="Close the step's details"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-1.5">
          <span class="ap-pill ap-pill-gray">{section_label(@node.section)}</span>
          <span :if={@node.pivot?} class="ap-pill ap-pill-blue">Response source</span>
          <span :if={@node.note} class="ap-pill ap-pill-gray">{@node.note}</span>
          <span
            :if={@node.pipeline_id != @pipeline_id}
            class="truncate text-xs text-gray-500 dark:text-gray-400"
          >
            in {@node.pipeline_name}
          </span>
        </div>
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <p :if={@node.description} class="whitespace-pre-line text-gray-700 dark:text-gray-200">
          {@node.description}
        </p>
        <p :if={@node.summary} class="text-gray-700 dark:text-gray-200">
          {summary(@node, @called)}
        </p>
        <.alternera_detail_list :if={@node.calls} layout="rows" size="xs">
          <:item label="Calls">
            <%= if name = @called[@node.calls] do %>
              <.link
                navigate={flow_path(@node.calls, FlowState.link_exchange(@flow), @flow.details_tab)}
                data-workbench-open={
                  workbench_key(@node.calls, FlowState.link_exchange(@flow), @flow.details_tab)
                }
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {name}
              </.link>
            <% else %>
              <span class="font-mono">{@node.calls}</span> (not found)
            <% end %>
          </:item>
        </.alternera_detail_list>

        <%!-- The toolbar's Configuration | Preview says which: what the step
             is set to do, or what it did on the preview exchange. --%>
        <%= if @flow.details_tab == :preview do %>
          <.step_preview id={@id} node={@node} flow={@flow} />
        <% else %>
          <section :if={@node.lanes != []}>
            <h3 class="ap-flow-details-heading">
              {if @node.kind == :choice, do: "Branches", else: "Lanes"}
            </h3>
            <ol class="space-y-1.5">
              <li
                :for={lane <- @node.lanes}
                class="rounded border border-gray-200 px-2.5 py-1.5 dark:border-gray-700"
              >
                <div class="flex items-baseline justify-between gap-2">
                  <span class="break-words text-xs font-medium text-gray-800 dark:text-gray-100">
                    {lane.title || lane.label}
                  </span>
                  <span class="shrink-0 text-xs text-gray-500 dark:text-gray-400">
                    {length(lane.nodes)} {if length(lane.nodes) == 1, do: "step", else: "steps"}
                  </span>
                </div>
              </li>
            </ol>
          </section>

          <section :if={@node.kind == :step}>
            <h3 class="ap-flow-details-heading">Policy</h3>
            <.alternera_detail_list layout="rows" size="xs">
              <:item label="On error">
                {if @node.on_error == "continue",
                  do: "Continue: record it and go on",
                  else: "Fail: the nearest try, else On error"}
              </:item>
              <:item label="Timeout">
                {if @node.timeout_ms, do: "#{@node.timeout_ms} ms", else: "10000 ms (default)"}
              </:item>
            </.alternera_detail_list>
          </section>

          <.live_component
            :if={@node.kind == :step}
            module={AlterneraProxyWeb.PipelinesLive.FlowStepEditor}
            id={"#{@id}-step-editor"}
            node={@node}
            flow={@flow}
            can_write?={@flow.can_write?}
            current_user={@current_user}
            notify={@target}
          />

          <%!-- A step whose plugin is not installed or not licensed has no
             editor: its settings as stored, one row each. --%>
          <section :if={
            @node.note in ["not installed", "not licensed"] and (@rows != [] or @blocks != [])
          }>
            <h3 class="ap-flow-details-heading">Settings</h3>
            <.alternera_detail_list :if={@rows != []} layout="rows" size="xs">
              <:item :for={{label, value} <- @rows} label={label} class="break-all font-mono">
                {value}
              </:item>
            </.alternera_detail_list>
            <div :for={{{label, text}, index} <- Enum.with_index(@blocks)} class="mt-3">
              <div class="mb-1 text-xs font-medium text-gray-600 dark:text-gray-300">{label}</div>
              <.code_block
                id={"#{@id}-details-block-#{index}"}
                title={"Copy #{label}"}
                class="[&>pre]:max-h-96 [&>pre]:overflow-y-auto"
                phx-no-format
              >{text}</.code_block>
            </div>
          </section>
        <% end %>
      </div>
    </aside>
    """
  end

  # What the editor's preview exchange recorded of the node: its outcome
  # in every phase, its calls and outputs, drawn as the executions draw a
  # step (`PipelineExecutionComponents.step_outcomes/1`), masked as there.
  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :flow, :map, required: true

  defp step_preview(%{flow: %{preview: :none}} = assigns) do
    ~H"""
    <p id={"#{@id}-preview-none"} class="text-xs text-gray-500 dark:text-gray-400">
      No exchange to preview against. Link an exchange in the editor's Details, or send a request
      this pipeline matches: its last match in the hour is used.
    </p>
    """
  end

  defp step_preview(assigns) do
    assigns = assign(assigns, :recorded, FlowState.recorded_steps(assigns.flow, assigns.node))

    ~H"""
    <div id={"#{@id}-preview"} class="space-y-3">
      <.preview_exchange_line id={@id} preview={@flow.preview} />
      <p id={"#{@id}-preview-kind"} class="text-xs text-gray-500 dark:text-gray-400">
        {preview_run_note(@flow, @node)}
      </p>
      <%= case @recorded do %>
        <% :no_run -> %>
          <p id={"#{@id}-preview-no-run"} class="text-xs text-gray-500 dark:text-gray-400">
            This exchange has no recorded run of {@node.pipeline_name}.
          </p>
        <% {:ran, :dry, []} when @node.pivot? -> %>
          <p id={"#{@id}-preview-pivot"} class="text-xs text-gray-500 dark:text-gray-400">
            A dry run does not call the upstream or the pipelines inside: it uses the
            recorded response. Click Response to see it.
          </p>
        <% {:ran, _execution, []} -> %>
          <p id={"#{@id}-preview-not-run"} class="text-xs text-gray-500 dark:text-gray-400">
            This step did not run on this exchange.
          </p>
        <% {:ran, run, steps} -> %>
          <%!-- A dry run's outcomes come masked (`PreviewPanel.run/5`); a
               recorded run's are masked here. --%>
          <PipelineExecutionComponents.step_outcomes
            id={"#{@id}-preview-steps"}
            steps={steps}
            vars_scope={if run == :dry, do: nil, else: run.tenant_id}
            settings_tenant_id={@flow.tenant_id}
          />
      <% end %>
    </div>
    """
  end

  defp frame_class_label(:matches), do: "wraps"
  defp frame_class_label(:may_match), do: "may wrap"
  defp frame_class_label(:call), do: "called"

  defp frame_class_title(:matches), do: "Takes every request this pipeline takes"

  defp frame_class_title(:may_match),
    do: "Takes some of the requests this pipeline takes, depending on the request"

  defp frame_class_title(:call),
    do: "Runs here as part of this step; its host, conditions and priority do not apply"

  # What the Preview's rows are: a dry run of the pipeline as drawn (the
  # draft, or the saved one), as the editor previews it; a wrapper's
  # recorded run; a called pipeline's under its Call step.
  defp preview_run_note(flow, node) do
    case {FlowState.split_scope(node.path), flow.draft} do
      {{"w" <> _index, _local}, _draft} ->
        "Recorded on this exchange."

      {_own_or_called, %{dirty?: true}} ->
        "A dry run of your draft on this exchange, as the editor previews it."

      _saved ->
        "A dry run of the saved pipeline on this exchange, as the editor previews it."
    end
  end

  # The toolbar's Preview: which exchange it shows, or why there is none.
  defp preview_title(:none),
    do: "No exchange to preview against: link one in the editor, or send a matching request"

  defp preview_title(%{kind: kind, exchange: exchange}) do
    [preview_kind_label(kind), exchange_label(exchange)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(": ")
  end

  defp preview_title(_not_read), do: nil

  defp preview_kind_label(:opened), do: "This exchange"
  defp preview_kind_label(:source), do: "Linked exchange"
  defp preview_kind_label(:last), do: "Last match"

  defp exchange_label(%{method: method} = exchange) when is_binary(method) do
    url = Map.get(exchange, :url) || Map.get(exchange, :original_url) || ""
    path = URI.parse(to_string(url)).path || ""
    String.trim("#{method} #{path}")
  end

  defp exchange_label(_gone_or_error), do: nil

  defp section_label(:before), do: "Before · request"
  defp section_label(:implementation), do: "Implementation"
  defp section_label(:after), do: "After · response"
  defp section_label(_on_error), do: "On error"

  # A step's settings as `{rows, blocks}`: a short value is a row, a long
  # or many-line text and a structured value a block (`{label, text}`) of
  # its own, after the rows. An empty list or map says "none".
  @block_length 80

  defp settings_parts(settings) when is_map(settings) and settings != %{} do
    language = Map.get(settings, "language")

    settings
    |> Enum.sort_by(fn {key, _value} -> {key in ["source", "body", "template"], key} end)
    |> Enum.reduce({[], []}, fn {key, value}, {rows, blocks} ->
      label = setting_label(key, language)

      case setting_part(value) do
        :skip -> {rows, blocks}
        {:row, text} -> {[{label, text} | rows], blocks}
        {:block, text} -> {rows, [{label, text} | blocks]}
      end
    end)
    |> then(fn {rows, blocks} -> {Enum.reverse(rows), Enum.reverse(blocks)} end)
  end

  defp settings_parts(_settings), do: {[], []}

  # One setting's value: a row, a block of its own, or nothing.
  defp setting_part(nil), do: :skip
  defp setting_part(empty) when empty in [[], %{}, ""], do: {:row, "none"}

  defp setting_part(text) when is_binary(text) do
    if String.contains?(text, "\n") or String.length(text) > @block_length,
      do: {:block, text},
      else: {:row, text}
  end

  defp setting_part(scalar) when is_number(scalar) or is_boolean(scalar),
    do: {:row, to_string(scalar)}

  defp setting_part(list) when is_list(list) do
    joined = if Enum.all?(list, &(is_binary(&1) or is_number(&1))), do: Enum.join(list, ", ")

    if joined && String.length(joined) <= @block_length,
      do: {:row, joined},
      else: {:block, Jason.encode!(list, pretty: true)}
  end

  defp setting_part(other), do: {:block, Jason.encode!(other, pretty: true)}

  defp setting_label("source", language) when is_binary(language),
    do: "Source (#{String.capitalize(language)})"

  defp setting_label(key, _language) do
    key |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  # The Preview's overlay (`FlowState.outcomes/1`): what a node recorded on
  # the exchange, and whether it sat idle (its pipeline ran there, it did
  # not). Nothing while the Preview tab is not shown.
  defp outcome(node, %{outcomes: {map, _scopes}}), do: Map.get(map, node.path)

  defp idle?(node, %{outcomes: {map, scopes}} = _ctx) do
    scope =
      case FlowState.split_scope(node.path) do
        {nil, _local} -> ""
        {scope, _local} -> scope <> ":"
      end

    # The Upstream or Continue is no step a dry run reports (it uses the
    # recorded response): it never fades.
    not node.pivot? and MapSet.member?(scopes, scope) and not Map.has_key?(map, node.path)
  end

  attr :outcome, :map, default: nil

  defp outcome_pill(%{outcome: nil} = assigns), do: ~H""

  defp outcome_pill(assigns) do
    ~H"""
    <span class={[
      "ap-pill self-start whitespace-nowrap",
      PipelineExecutionComponents.outcome_class(@outcome.outcome)
    ]}>
      {@outcome.label}
    </span>
    """
  end

  @doc "The editor's route for a pipeline, previewing an exchange and showing a step."
  @spec editor_path(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def editor_path(pipeline_id, exchange_id, step_id) do
    case editor_params(exchange_id, step_id) do
      params when params == %{} -> "/pipelines/#{pipeline_id}/edit"
      params -> "/pipelines/#{pipeline_id}/edit?" <> URI.encode_query(params)
    end
  end

  @doc "The editor's Workbench key for the same (`PipelineEditorItem.edit_key/2`)."
  @spec editor_key(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def editor_key(pipeline_id, exchange_id, step_id),
    do: PipelineEditorItem.edit_key(to_string(pipeline_id), editor_params(exchange_id, step_id))

  defp editor_params(exchange_id, step_id) do
    %{"exchange" => exchange_id, "step" => step_id}
    |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  # A Call step stores only its callee's id, which its plugin's summary
  # repeats; the callee's name says more while it exists.
  defp summary(%{calls: id} = node, called) when is_binary(id) do
    case called[id] do
      nil -> node.summary
      name -> "Calls " <> name
    end
  end

  defp summary(node, _called), do: node.summary

  @doc """
  What a flow at an earlier revision says it draws (`FlowState.revision()`,
  `FlowState.read_revision/5`): the revision that ran and when it was
  saved, with a link to the pipeline as it is now while it exists; or, when
  no version holds the revision, that the flow shows the pipeline as it is
  now. Nothing for a flow of the saved pipeline.
  """
  attr :id, :string, required: true
  attr :revision, :map, default: nil
  attr :pipeline_id, :any, required: true
  attr :size, :atom, default: :md
  attr :class, :any, default: "mb-4"

  def revision_callout(
        %{revision: %{missing?: false, number: number, current: current}} = assigns
      )
      when current != number do
    ~H"""
    <.callout id={@id} kind={:info} size={@size} class={@class}>
      This is revision {@revision.number} of the pipeline, as it ran<span :if={@revision.saved_at}>
        (saved {Calendar.strftime(@revision.saved_at, "%Y-%m-%d %H:%M:%S")} UTC)</span>.
      <%= if @revision.current do %>
        It is at revision {@revision.current} now: <.link
          id={@id <> "-current"}
          navigate={flow_path(to_string(@pipeline_id))}
          data-workbench-open={workbench_key(to_string(@pipeline_id))}
          class="font-medium underline"
        >
          show the current pipeline
        </.link>.
      <% end %>
      Nothing can be changed here.
    </.callout>
    """
  end

  def revision_callout(%{revision: %{missing?: true}} = assigns) do
    ~H"""
    <.callout id={@id} kind={:warning} size={@size} class={@class}>
      Revision {@revision.number}, the one that ran, is not kept: no version of the pipeline
      holds it. The flow shows the pipeline as it is now (revision {@revision.current}).
    </.callout>
    """
  end

  def revision_callout(assigns), do: ~H""

  @doc """
  The Edit (or Open in editor) link to a pipeline's editor: a Workbench
  tab with the Workbench on (`Workbench.PipelineEditorItem.edit_key/2`),
  the editor's route without it. It previews `exchange_id` (the flow's
  `FlowState.link_exchange/1`), and brings `step_id` into view, when given.
  """
  attr :id, :string, required: true
  attr :pipeline_id, :string, required: true
  attr :can_write?, :boolean, required: true
  attr :exchange_id, :string, default: nil
  attr :step_id, :string, default: nil
  attr :class, :string, default: "ap-btn ap-btn-secondary ap-btn-sm"

  def edit_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={editor_path(@pipeline_id, @exchange_id, @step_id)}
      data-workbench-open={editor_key(@pipeline_id, @exchange_id, @step_id)}
      class={@class}
    >
      <.icon name={if @can_write?, do: "hero-pencil", else: "hero-eye"} class="w-4 h-4 mr-1" />
      {if @can_write?, do: "Edit", else: "Open in editor"}
    </.link>
    """
  end
end
