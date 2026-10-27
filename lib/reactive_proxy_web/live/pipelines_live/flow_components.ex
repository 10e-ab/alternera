defmodule ReactiveProxyWeb.PipelinesLive.FlowComponents do
  @moduledoc """
  Draws a pipeline's flow (`PipelinesLive.FlowState`): the toolbar, the
  canvas and the details of the step picked, for the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`Workbench.PipelineFlowItem`).

  The canvas is nested flexbox (`rp-flow-*` in `assets/css/app.css`);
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

  use ReactiveProxyWeb, :html

  import ReactiveProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias ReactiveProxyWeb.Components.PipelineExecutionComponents

  @doc "The Workbench key of a pipeline's flow tab."
  @spec workbench_key(String.t()) :: String.t()
  def workbench_key(pipeline_id), do: "pipeline-flow:#{pipeline_id}"

  @doc "The flow page of a pipeline: the link's `href` when the Workbench is off."
  @spec path(String.t()) :: String.t()
  def path(pipeline_id), do: "/pipelines/#{pipeline_id}/flow"

  attr :id, :string, required: true, doc: "the DOM id of the hook element, and every id's prefix"
  attr :state, :map, required: true
  attr :target, :any, default: nil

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
        ctx: %{id: assigns.id, called: assigns.state.called}
      )

    ~H"""
    <div
      id={@id}
      phx-hook="FlowCanvas"
      phx-target={@target}
      data-orientation="horizontal"
      class="rp-flow rp-card overflow-hidden"
    >
      <div class="flex flex-wrap items-center gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <div id={"#{@id}-orientation"} phx-update="ignore">
          <div class="rp-segmented" role="radiogroup" aria-label="Orientation">
            <button
              type="button"
              role="radio"
              aria-checked="true"
              data-flow-orientation="horizontal"
              class="rp-segment px-3"
            >
              <.icon name="hero-arrow-long-right" class="w-4 h-4 mr-1" /> Horizontal
            </button>
            <button
              type="button"
              role="radio"
              aria-checked="false"
              data-flow-orientation="vertical"
              class="rp-segment px-3"
            >
              <.icon name="hero-arrow-long-down" class="w-4 h-4 mr-1" /> Vertical
            </button>
          </div>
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
        <span class="flex-1"></span>
        <div id={"#{@id}-controls"} phx-update="ignore" class="flex items-center gap-2">
          <button
            type="button"
            data-flow-action="zoom-out"
            class="rp-icon-btn"
            aria-label="Zoom out"
            title="Zoom out (-)"
          >
            <.icon name="hero-minus" class="w-4 h-4" />
          </button>
          <button
            type="button"
            data-flow-action="reset"
            data-flow-zoom-label
            class="rp-btn rp-btn-outline rp-btn-xs min-w-[3.5rem] tabular-nums"
            title="Actual size (0)"
          >
            100%
          </button>
          <button
            type="button"
            data-flow-action="zoom-in"
            class="rp-icon-btn"
            aria-label="Zoom in"
            title="Zoom in (+)"
          >
            <.icon name="hero-plus" class="w-4 h-4" />
          </button>
          <button
            type="button"
            data-flow-action="fit"
            class="rp-btn rp-btn-secondary rp-btn-xs"
            title="Fit to view (F)"
          >
            <.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" /> Fit
          </button>
          <button
            type="button"
            data-flow-action="fullscreen"
            class="rp-btn rp-btn-secondary rp-btn-xs"
            title="Fullscreen"
          >
            <.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
            <span data-flow-fullscreen-label>Fullscreen</span>
          </button>
        </div>
      </div>

      <div class="rp-flow-body">
        <div
          class="rp-flow-viewport"
          data-flow-viewport
          tabindex="0"
          aria-label="Pipeline flow. Drag to pan, Ctrl or Cmd and the wheel to zoom."
        >
          <div class="rp-flow-world" data-flow-world>
            <%= if @frames == [] do %>
              <div class="rp-flow-seq rp-flow-main">
                <div class="rp-flow-terminal">Request</div>
                <%= for section <- @state.flow.sections do %>
                  <div class="rp-flow-arrow" aria-hidden="true"></div>
                  <.flow_section section={section} inner={[]} ctx={@ctx} />
                <% end %>
                <div class="rp-flow-arrow" aria-hidden="true"></div>
                <div class="rp-flow-terminal">Response</div>
              </div>
              <.flow_section section={@state.flow.on_error} inner={[]} ctx={@ctx} />
            <% else %>
              <div class="rp-flow-seq rp-flow-main">
                <div class="rp-flow-terminal">Request</div>
                <div class="rp-flow-arrow" aria-hidden="true"></div>
                <.flow_frame frame={hd(@frames)} inner={tl(@frames)} ctx={@ctx} />
                <div class="rp-flow-arrow" aria-hidden="true"></div>
                <div class="rp-flow-terminal">Response</div>
              </div>
            <% end %>
          </div>
        </div>
        <.node_details
          :if={@state.selected}
          id={@id}
          node={@state.selected}
          called={@state.called}
          target={@target}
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
      class={["rp-flow-frame", @frame.target? && "rp-flow-frame-self"]}
    >
      <header class="rp-flow-frame-head">
        <%= if @frame.target? do %>
          <span class="rp-flow-node-name">{@frame.pipeline.name}</span>
          <span class="rp-pill rp-pill-blue">This pipeline</span>
        <% else %>
          <.link
            navigate={path(@frame.pipeline.id)}
            data-workbench-open={workbench_key(@frame.pipeline.id)}
            class="rp-flow-node-name hover:underline"
            title="This wrapper's flow"
          >
            {@frame.pipeline.name}
          </.link>
          <span
            class="rp-pill rp-pill-gray"
            title={
              if @frame.class == :matches,
                do: "Takes every request this pipeline takes",
                else: "Takes some of the requests this pipeline takes, depending on the request"
            }
          >
            {if @frame.class == :matches, do: "wraps", else: "may wrap"}
          </span>
        <% end %>
        <span class="rp-flow-node-id">P{@frame.pipeline.priority}</span>
      </header>
      <div class="rp-flow-seq">
        <%= for {section, index} <- Enum.with_index(@frame.flow.sections) do %>
          <div :if={index > 0} class="rp-flow-arrow" aria-hidden="true"></div>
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
      class={["rp-flow-section", @section.key == :on_error && "rp-flow-section-error"]}
      aria-label={@section.label}
    >
      <header class="rp-flow-section-label">
        {@section.label} <span class="font-normal">· {@section.side}</span>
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
    <div class="rp-flow-seq">
      <div :if={@nodes == []} class="rp-flow-empty">No steps</div>
      <%= for {node, index} <- Enum.with_index(@nodes) do %>
        <div :if={index > 0} class="rp-flow-arrow" aria-hidden="true"></div>
        <.flow_node node={node} inner={@inner} ctx={@ctx} />
      <% end %>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  defp flow_node(%{node: %{kind: :step}} = assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-#{@node.path}"}
      data-flow-node={@node.path}
      class={[
        "rp-flow-node",
        @node.pivot? && "rp-flow-node-pivot",
        @node.note && "rp-flow-node-inactive"
      ]}
      title={@node.description || @node.summary}
    >
      <span class="rp-flow-node-name">{@node.name}</span>
      <span class="rp-flow-node-id">{@node.id}</span>
      <span :if={@node.summary} class="rp-flow-node-summary">{summary(@node, @ctx.called)}</span>
      <span :if={@node.note} class="rp-pill rp-pill-gray mt-1 self-start">{@node.note}</span>
    </button>
    <%= if @node.continue? and @inner != [] do %>
      <div class="rp-flow-arrow" aria-hidden="true"></div>
      <.flow_frame frame={hd(@inner)} inner={tl(@inner)} ctx={@ctx} />
    <% end %>
    """
  end

  defp flow_node(assigns) do
    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "rp-flow-container",
        @node.pivot? && "rp-flow-node-pivot",
        @node.disabled? && "rp-flow-node-inactive"
      ]}
    >
      <button
        type="button"
        data-flow-node={@node.path}
        class="rp-flow-container-head"
        title={@node.description}
      >
        <span class="rp-flow-node-name">{@node.name}</span>
        <span class="rp-flow-node-id">{@node.id}</span>
        <span :if={@node.summary} class="rp-flow-node-summary">· {@node.summary}</span>
        <span :if={@node.note} class="rp-pill rp-pill-gray">{@node.note}</span>
      </button>
      <div class="rp-flow-lanes">
        <div :for={lane <- @node.lanes} class="rp-flow-lane">
          <div class="rp-flow-lane-label" title={lane.title}>{lane.label}</div>
          <.flow_seq nodes={lane.nodes} inner={@inner} ctx={@ctx} />
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :called, :map, required: true
  attr :target, :any, required: true

  defp node_details(assigns) do
    ~H"""
    <aside id={"#{@id}-details"} class="rp-flow-details" aria-label="Step details">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="font-semibold text-gray-900 dark:text-white">{@node.name}</h2>
          <p class="font-mono text-xs text-gray-500 dark:text-gray-400">{@node.id}</p>
        </div>
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="rp-icon-btn"
          aria-label="Close the step's details"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="space-y-3 overflow-y-auto px-4 py-3 text-sm">
        <p :if={@node.description} class="text-gray-700 dark:text-gray-200">{@node.description}</p>
        <.reactive_detail_list layout="rows" size="xs">
          <:item :if={@node.summary} label="Does">{summary(@node, @called)}</:item>
          <:item :if={@node.note} label="Status">{@node.note}</:item>
          <:item :if={@node.pivot?} label="Role">Where the response comes from</:item>
          <:item :if={@node.calls} label="Calls">
            <%= if name = @called[@node.calls] do %>
              <.link
                navigate={path(@node.calls)}
                data-workbench-open={workbench_key(@node.calls)}
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {name}
              </.link>
            <% else %>
              <span class="font-mono">{@node.calls}</span> (not found)
            <% end %>
          </:item>
          <:item :for={lane <- @node.lanes} label={lane.label}>
            {length(lane.nodes)} {if length(lane.nodes) == 1, do: "step", else: "steps"}
          </:item>
        </.reactive_detail_list>
        <div :if={@node.settings && @node.settings != %{}}>
          <h3 class="mb-1 text-xs font-medium uppercase text-gray-500 dark:text-gray-400">
            Settings
          </h3>
          <pre class="overflow-x-auto rounded bg-gray-50 p-2 font-mono text-xs text-gray-800 dark:bg-gray-900 dark:text-gray-200">{Jason.encode!(@node.settings, pretty: true)}</pre>
        </div>
      </div>
    </aside>
    """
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
  The Edit (or Open in editor) link to a pipeline's editor: a Workbench
  tab with the Workbench on (`PipelineExecutionComponents.pipeline_workbench_key/2`),
  the editor's route without it.
  """
  attr :id, :string, required: true
  attr :pipeline_id, :string, required: true
  attr :can_write?, :boolean, required: true
  attr :class, :string, default: "rp-btn rp-btn-secondary rp-btn-sm"

  def edit_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={"/pipelines/#{@pipeline_id}/edit"}
      data-workbench-open={PipelineExecutionComponents.pipeline_workbench_key(@pipeline_id)}
      class={@class}
    >
      <.icon name={if @can_write?, do: "hero-pencil", else: "hero-eye"} class="w-4 h-4 mr-1" />
      {if @can_write?, do: "Edit", else: "Open in editor"}
    </.link>
    """
  end
end
