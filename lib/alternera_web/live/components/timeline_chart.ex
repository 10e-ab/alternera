defmodule AlterneraWeb.Components.TimelineChart do
  @moduledoc """
  Timeline chart component for visualizing HTTP traffic distribution over time.
  Uses ApexCharts via a LiveView hook for client-side rendering.

  Supports multiple graph types.

  Search timeline:
  - requests: Request count over time (bar chart)
  - status_codes: Status codes distribution over time (stacked bar)
  - response_time: Response time metrics over time (line chart)
  - body_size: Request/response body sizes over time (line chart)

  Search timeline, WebSocket Messages type:
  - messages: Message count over time (bar chart, same shape as `requests`)
  - bytes: Avg/max/total payload bytes per bucket (line chart)

  Search timeline, SSL Errors type:
  - errors: Error count over time (bar chart, same shape as `requests`)
  - error_directions: Upstream and client errors per bucket (stacked bar)

  Search timeline, WebSocket Sessions type:
  - sessions: Sessions opened per bucket (bar chart, same shape as `requests`)
  - transfer_bytes: Bytes sent and received by those sessions (line chart)

  Search timeline, Inbound and Outbound Connections types:
  - connections: Connections opened per bucket (bar chart)
  - transfer_bytes: Bytes sent and received by those connections, as for sessions

  Search timeline, Pipeline Executions type:
  - executions: Executions per bucket, succeeded and failed (stacked bar)
  - processing_time, response_time: avg/p95/max, drawn like HTTP's response_time
  - step_reductions: avg/p95/max reductions per execution, the same three
    lines labelled as counts

  Metrics tab (feature 033, data-model §5):
  - requests_per_sec: average and peak request rate
  - response_time: latency avg/p95/max
  - errors_refusals: upstream 5xx vs front-door refusals
  - websocket_throughput: messages/sec and bytes/sec (dual axis)
  - ssl_handshake: handshake avg/p95
  - proxy_overhead: per-stage overhead averages (p95 in the tooltip)
  - pipeline_cost: pipeline match/request/response/outbound averages (p95 in the tooltip)
  - recording_depth: recording buffer depth min/avg/max
  """

  use Phoenix.Component

  alias AlterneraWeb.Components.OutsideMark
  import AlterneraWeb.CoreComponents, only: [icon: 1]
  import AlterneraWeb.Components.Disclosure, only: [collapse_toggle: 1]

  @default_graph_types [
    {"requests", "Requests", "hero-chart-bar"},
    {"status_codes", "Status Codes", "hero-signal"},
    {"response_time", "Response Time", "hero-clock"},
    {"body_size", "Body Size", "hero-scale"}
  ]

  @doc """
  Renders an interactive timeline chart.

  ## Attributes

    * `id` - The DOM ID for the chart container (required)
    * `collapsed` - Whether the timeline is collapsed (default: false)
    * `loading` - Whether data is currently loading (default: false)
    * `has_data` - Whether there is data to display (default: false)
    * `resolution` - Current time resolution (e.g., :minutes, :hours)
    * `bucket_duration` - Duration of each bucket in seconds
    * `graph` - Current graph type (default: "requests")
    * `graph_types` - List of allowed graph types as {id, label, icon} tuples (optional)
    * `class` - Additional CSS classes for the container
    * `empty_message` - Custom message when no data (optional)
    * `target` - Target for phx-click events (e.g., @myself for LiveComponents)

  """
  attr :id, :string, required: true

  attr :own_events, :boolean,
    default: false,
    doc: "hears only `timeline:*` events that name it (`chart_id`), beside another chart"

  attr :collapsed, :boolean, default: false
  attr :loading, :boolean, default: false
  attr :has_data, :boolean, default: false
  attr :resolution, :atom, default: :minutes
  attr :bucket_duration, :integer, default: 60
  attr :graph, :string, default: "requests"
  attr :graph_types, :list, default: nil
  attr :class, :string, default: ""
  attr :empty_message, :string, default: "No data to display. Run a search to see the timeline."

  attr :caption, :string,
    default: nil,
    doc: "One line describing what the selected graph plots. Rendered under the chart."

  attr :scope, :atom,
    default: nil,
    values: [nil, :tenant, :installation],
    doc: """
    Which population the selected graph describes, rendered as a chip in the
    header. The metrics tab mixes both — five tenant-scoped series and the
    installation-wide recording queue — and without the chip the recording
    graph silently reads as "this tenant's backlog". Leave nil on callers
    whose graphs are all one scope (the search timeline).
    """

  attr :target, :any, default: nil

  attr :outside_note, :string,
    default: nil,
    doc: """
    The `!` mark's title when the graph's reduction counts leave out work
    outside the BEAM (`Components.OutsideMark`); nil draws no mark.
    """

  attr :can_unzoom, :boolean,
    default: false,
    doc: "Show the Zoom out button: the caller holds a range a zoom left behind."

  attr :unzoom_event, :string,
    default: "unzoom_timeline",
    doc: "Event the Zoom out button sends, to `target` when one is given."

  def timeline_chart(assigns) do
    # Use provided graph_types or fall back to defaults
    graph_types = assigns[:graph_types] || @default_graph_types
    assigns = assign(assigns, :graph_types, graph_types)

    ~H"""
    <div
      class={[
        "alternera-card mb-4",
        @class
      ]}
      data-palette-section="Timeline"
    >
      <%!-- Header with collapse toggle, tabs, and clickable area --%>
      <div class={[
        "flex flex-wrap items-center gap-1.5",
        if(@collapsed,
          do: "px-3 py-2 rounded-lg",
          else: "px-4 py-2 border-b border-gray-200 dark:border-gray-700 rounded-t-lg"
        )
      ]}>
        <%!-- Collapse/Expand Toggle --%>
        <.collapse_toggle
          collapsed={@collapsed}
          title="Timeline"
          label="timeline"
          always_title
          phx-click="toggle_timeline"
          phx-target={@target}
          data-palette-section="Actions"
          class="m-0 px-1 py-0.5"
        >
          <:leading>
            <.icon name="hero-chart-bar" class="w-5 h-5 text-gray-500 dark:text-gray-300" />
          </:leading>
        </.collapse_toggle>

        <%!-- Cancel while the timeline loads: a sibling of the toggle, since a
             button cannot hold another one (the parser closed the toggle at
             this button, leaving the title outside it). --%>
        <button
          :if={@loading}
          type="button"
          phx-click="cancel_search"
          phx-target={@target}
          class="inline-flex items-center gap-1 px-1.5 py-0.5 text-xs font-medium text-blue-700 dark:text-blue-300 bg-blue-50 dark:bg-blue-900/30 hover:bg-blue-100 dark:hover:bg-blue-900/50 rounded-full transition-colors"
          title="Cancel loading"
          aria-label="Cancel loading"
        >
          <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" />
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>

        <%!-- Graph Type Tabs (only when expanded). Each button carries its own
             `active?` and is keyed by series id, so a switch re-sends only the
             two buttons that flip and a search-type change only the series
             that differ. Reading `@graph` in the loop re-sent every button.
             Wraps: ten series do not fit one row on a narrow viewport, and the
             row neither scrolls nor clips gracefully — the overflowing series
             were simply unreachable on a phone. --%>
        <div
          :if={!@collapsed}
          data-palette-section="Navigation"
          class="flex flex-wrap items-center gap-1 ml-2 min-w-0"
        >
          <button
            :for={{id, label, active?} <- graph_buttons(@graph_types, @graph)}
            :key={id}
            type="button"
            phx-click="switch_timeline_graph"
            phx-target={@target}
            phx-value-graph={id}
            aria-label={"Timeline: #{label}"}
            class={[
              "px-2 py-0.5 text-xs font-medium rounded transition-colors",
              if(active?,
                do: "alternera-pill-blue",
                else:
                  "text-gray-500 dark:text-gray-300 hover:text-gray-700 dark:hover:text-gray-300 hover:bg-gray-100 dark:hover:bg-gray-700"
              )
            ]}
          >
            {label}
          </button>
          <OutsideMark.outside_mark
            :if={@outside_note}
            id={"#{@id}-outside"}
            title={@outside_note}
          />
        </div>

        <%!-- Clickable area to collapse (fills remaining space) --%>
        <button
          type="button"
          phx-click="toggle_timeline"
          phx-target={@target}
          data-palette-exclude
          class="flex flex-1 items-center justify-end gap-1.5 h-6 cursor-pointer"
          aria-label={if @collapsed, do: "Expand timeline", else: "Collapse timeline"}
          aria-expanded={to_string(!@collapsed)}
        >
          <%!-- Scope chip: which population the selected graph describes --%>
          <span
            :if={@scope && !@collapsed}
            data-timeline-scope={@scope}
            title={scope_title(@scope)}
            class={[
              "shrink-0 px-1.5 py-px rounded text-[10px] font-medium uppercase tracking-wide",
              scope_chip_class(@scope)
            ]}
          >
            {scope_chip_label(@scope)}
          </span>
          <span
            :if={@resolution && !@collapsed}
            class="alternera-pill alternera-pill-gray"
          >
            {format_resolution(@resolution)}
          </span>
        </button>
      </div>

      <%!-- Chart Container (only when expanded) --%>
      <div :if={!@collapsed} class="relative">
        <%!-- Chart Area --%>
        <div class="px-4 py-2 relative">
          <%!-- Rendered empty on purpose. The hook draws into a shadow root
               attached to this element, and a light-DOM child of a host
               without a slot is never displayed at all. LiveView also never
               removes a child of a phx-update="ignore" element, and before
               the shadow root a placeholder here pushed the chart below it
               and out of the box, over the search form.
               `data-has-data` is still patched on an ignored element, and
               the hook clears the chart when it turns false.
               Clipped sideways only: a tooltip on a tall bar extends below
               the box, and overflow-hidden cut its last rows off.
               overflow-x: clip, unlike hidden, leaves the other axis
               visible instead of turning it into a scroller. --%>
          <div
            id={@id}
            phx-hook="TimelineChart"
            data-own-events={@own_events}
            phx-update="ignore"
            data-has-data={to_string(@has_data)}
            class="h-44 w-full relative overflow-x-clip"
            style="touch-action: none;"
          >
          </div>
          <%!-- Empty state: an overlay beside the chart, not inside it, so it
               comes and goes with the assigns like ordinary markup.
               pointer-events-none leaves the chart's drag-zoom reachable. --%>
          <div
            :if={!@has_data && !@loading}
            id={"#{@id}-empty"}
            data-timeline-empty
            class="absolute inset-0 px-4 py-2 flex items-center justify-center pointer-events-none text-sm text-gray-500 dark:text-gray-300"
          >
            <.icon name="hero-chart-bar" class="w-5 h-5 mr-2 opacity-50" />
            {@empty_message}
          </div>
        </div>

        <%!-- What the selected graph actually plots --%>
        <p
          :if={@caption}
          class="px-4 pb-2 text-xs text-gray-500 dark:text-gray-300"
        >
          {@caption}
        </p>
      </div>

      <%!-- Footer (only when expanded) --%>
      <div
        :if={!@collapsed}
        class="px-4 py-2 border-t border-gray-200 dark:border-gray-700 text-xs text-gray-500 dark:text-gray-300 flex items-center justify-between"
      >
        <div class="flex items-center gap-2">
          <span>Drag on the chart to zoom into a time range</span>
          <%!-- Steps back through the ranges earlier zooms left, newest
               first. The caller owns the stack; this only asks for a pop. --%>
          <button
            :if={@can_unzoom}
            type="button"
            phx-click={@unzoom_event}
            phx-target={@target}
            data-timeline-unzoom
            title="Zoom out to the previous range"
            class="inline-flex items-center gap-1 px-2 py-0.5 rounded text-gray-500 dark:text-gray-300 hover:text-gray-700 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 transition-colors"
          >
            <.icon name="hero-magnifying-glass-minus" class="w-3.5 h-3.5" /> Zoom out
          </button>
        </div>
        <%!-- The total is the footer's last item, so it sits in the same place
             on every timeline — far right, on the first line — and only the
             legend wraps, to its left. Wrapping the two together put a long
             legend's total on a line of its own. --%>
        <div class="flex items-start gap-2 justify-end min-w-0">
          <%!-- Legend for multi-series charts - clickable to toggle series --%>
          <%!-- Single-series bar charts have nothing to toggle. --%>
          <div
            :if={@graph not in ["requests", "messages", "errors", "sessions", "connections"]}
            class="flex items-center gap-1"
          >
            <%= case @graph do %>
              <% "transfer_bytes" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Sent"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Received"
                  chart_id={@id}
                />
              <% "error_directions" -> %>
                <.legend_button series="0" color="bg-[#E69F00]" label="Upstream" chart_id={@id} />
                <.legend_button series="1" color="bg-[#0072B2]" label="Client" chart_id={@id} />
              <% "status_codes" -> %>
                <.legend_button series="0" color="bg-emerald-500" label="2xx" chart_id={@id} />
                <.legend_button series="1" color="bg-blue-500" label="3xx" chart_id={@id} />
                <.legend_button series="2" color="bg-amber-500" label="4xx" chart_id={@id} />
                <.legend_button series="3" color="bg-red-500" label="5xx" chart_id={@id} />
              <% "executions" -> %>
                <%!-- Sky and orange, the colour-blind-safe pass/fail pair. --%>
                <.legend_button series="0" color="bg-[#56B4E9]" label="Succeeded" chart_id={@id} />
                <.legend_button series="1" color="bg-[#E69F00]" label="Failed" chart_id={@id} />
              <% graph when graph in ["response_time", "processing_time", "step_reductions"] -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Average"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="P95"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Max"
                  chart_id={@id}
                />
              <% "ssl_handshake" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Client avg"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Client P95"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Upstream avg"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Upstream P95"
                  chart_id={@id}
                />
              <% "proxy_overhead" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Authentication"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Pipelines"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Test matching"
                  chart_id={@id}
                />
              <% "pipeline_cost" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Match"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Request"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Response"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#009E73]"
                  dash="border-solid"
                  label="Outbound"
                  chart_id={@id}
                />
              <% "errors_refusals" -> %>
                <.legend_button
                  series="0"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="5xx Responses"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Front-door Refusals"
                  chart_id={@id}
                />
              <% "websocket_throughput" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Messages/sec"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Bytes/sec"
                  chart_id={@id}
                />
              <% "recording_depth" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="HTTP exchanges"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Connections"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="WebSocket messages"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#009E73]"
                  dash="border-solid"
                  label="WebSocket sessions"
                  chart_id={@id}
                />
                <.legend_button
                  series="4"
                  color="border-[#CC79A7]"
                  dash="border-solid"
                  label="Test executions"
                  chart_id={@id}
                />
              <% "body_size" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Avg Request"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Avg Response"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Max Request"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Max Response"
                  chart_id={@id}
                />
              <% "bytes" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Avg payload"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Max payload"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Total payload"
                  chart_id={@id}
                />
              <% "requests_per_sec" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Avg Req/sec"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Peak Req/sec"
                  chart_id={@id}
                />
              <% "queue_pressure" -> %>
                <.legend_button
                  series="0"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Inbound"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Outbound HTTP/1.1"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Outbound HTTP/2 streams"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Database"
                  chart_id={@id}
                />
                <.legend_button
                  series="4"
                  color="border-[#CC79A7]"
                  dash="border-solid"
                  label="Recording database"
                  chart_id={@id}
                />
              <% "pools" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="HTTP/1.1 live"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="HTTP/1.1 registered"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="HTTP/2 live"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="HTTP/2 registered"
                  chart_id={@id}
                />
              <% "stream_budget" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Active streams"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Budget"
                  chart_id={@id}
                />
                <%!-- Dashed here as on the chart: configuration, not a measurement. --%>
                <.legend_button
                  series="2"
                  color="border-[#9CA3AF]"
                  dash="border-dashed"
                  label="Starting budget"
                  chart_id={@id}
                />
              <% "memory_window" -> %>
                <.legend_button
                  series="0"
                  color="border-[#009E73]"
                  dash="border-solid"
                  label="RAM available"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#CC79A7]"
                  dash="border-solid"
                  label="H2 window"
                  chart_id={@id}
                />
              <% "held_memory" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Held"
                  chart_id={@id}
                />
                <%!-- Dashed here as on the chart: the line Held is judged against. --%>
                <.legend_button
                  series="1"
                  color="border-[#9CA3AF]"
                  dash="border-dashed"
                  label="Limit"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Waiting"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Refused"
                  chart_id={@id}
                />
              <% "cpu" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Normal"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Dirty CPU"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#E69F00]"
                  dash="border-solid"
                  label="Dirty IO"
                  chart_id={@id}
                />
                <%!-- A ratio, not a percentage: it reads against the right axis. --%>
                <.legend_button
                  series="3"
                  color="border-[#9CA3AF]"
                  dash="border-solid"
                  label="Load / core"
                  chart_id={@id}
                />
              <% "reductions" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Reductions / sec"
                  chart_id={@id}
                />
                <%!-- Right-hand axis: a cost per request, not a rate. --%>
                <.legend_button
                  series="1"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Per request"
                  chart_id={@id}
                />
              <% "beam_memory" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Total"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Processes"
                  chart_id={@id}
                />
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Binary"
                  chart_id={@id}
                />
                <.legend_button
                  series="3"
                  color="border-[#009E73]"
                  dash="border-solid"
                  label="ETS"
                  chart_id={@id}
                />
              <% "ports_processes" -> %>
                <.legend_button
                  series="0"
                  color="border-[#0072B2]"
                  dash="border-solid"
                  label="Ports"
                  chart_id={@id}
                />
                <.legend_button
                  series="1"
                  color="border-[#56B4E9]"
                  dash="border-solid"
                  label="Sockets"
                  chart_id={@id}
                />
                <%!-- Right-hand axis: a different population from the ports. --%>
                <.legend_button
                  series="2"
                  color="border-[#D55E00]"
                  dash="border-solid"
                  label="Processes"
                  chart_id={@id}
                />
              <% _ -> %>
            <% end %>
          </div>
          <%!-- The grand total of what a count graph shows, written by the hook
             (`updateTotal`): it changes with every batch and every legend
             click, client-side, so the server renders it empty and leaves it
             be. --%>
          <span
            id={"#{@id}-total"}
            phx-update="ignore"
            class="shrink-0 py-0.5 font-medium text-gray-700 dark:text-gray-200 tabular-nums whitespace-nowrap"
          ></span>
        </div>
      </div>
    </div>
    """
  end

  defp graph_buttons(graph_types, graph) do
    Enum.map(graph_types, fn {id, label, _icon} -> {id, label, id == graph} end)
  end

  # Same visual language as the tab's stat-row scope chips.
  defp scope_chip_label(:tenant), do: "this tenant"
  defp scope_chip_label(:installation), do: "installation"

  defp scope_chip_class(:tenant),
    do: "alternera-pill-amber"

  defp scope_chip_class(:installation),
    do: "bg-gray-200 text-gray-600 dark:bg-gray-600 dark:text-gray-300"

  defp scope_title(:tenant),
    do: "Only the selected tenant's traffic, aggregated across every instance."

  defp scope_title(:installation),
    do:
      "Installation-wide: every tenant and every instance sharing this database, " <>
        "not just the selected tenant."

  defp format_resolution(:one_second), do: "1s buckets"
  defp format_resolution(:seconds), do: "10s buckets"
  defp format_resolution(:minutes), do: "1m buckets"
  defp format_resolution(:ten_minutes), do: "10m buckets"
  defp format_resolution(:hours), do: "1h buckets"
  defp format_resolution(:four_hours), do: "4h buckets"
  defp format_resolution(:days), do: "1d buckets"
  defp format_resolution(_), do: ""

  # Renders a clickable legend button that toggles series visibility.
  #
  # `dash` mirrors the chart's own stroke pattern, so the swatch is a line the
  # same shape as the one it names — solid everywhere, now that the lines are.
  # Bar charts pass no `dash` and keep a plain dot.
  attr :series, :string, required: true
  attr :color, :string, required: true
  attr :label, :string, required: true
  attr :chart_id, :string, required: true
  attr :dash, :string, default: nil

  defp legend_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={
        Phoenix.LiveView.JS.dispatch("timeline:toggle-series",
          to: "##{@chart_id}",
          detail: %{series: @series, label: @label}
        )
      }
      class="flex items-center gap-1 px-1.5 py-0.5 rounded hover:bg-gray-100 dark:hover:bg-gray-700 transition-colors cursor-pointer group"
      data-series={@series}
    >
      <span
        :if={@dash}
        class={["w-4 border-t-2", @color, @dash, "group-[.series-hidden]:opacity-30"]}
      ></span>
      <span
        :if={!@dash}
        class={["w-2 h-2 rounded-full", @color, "group-[.series-hidden]:opacity-30"]}
      ></span>
      <span class="group-[.series-hidden]:opacity-50 group-[.series-hidden]:line-through">
        {@label}
      </span>
    </button>
    """
  end
end
