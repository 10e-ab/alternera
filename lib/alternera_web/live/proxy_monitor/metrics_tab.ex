defmodule AlterneraWeb.ProxyMonitor.MetricsTab do
  @moduledoc """
  LiveComponent for the Metrics tab in the Proxy Monitor.

  Eight sections, in the order an operator asks the questions (FR-013):

    1. **Traffic** — how much? (aggregated)
    2. **Hosts** — how much, to whom? (recorded connections, per host)
    3. **Speed** — how fast? (aggregated)
    4. **Pipelines** — what do the pipelines cost? (aggregated, tenant figures
       plus one row per pipeline)
    5. **Front doors** — is ingress healthy? (aggregated + this node's live window)
    6. **Outbound** — are upstream connections healthy? (aggregated counters +
       node-local live pool/budget/memory reads)
    7. **WebSocket** — is relaying healthy? (aggregated)
    8. **Recording** — is the pipeline keeping up? (aggregated + live)

  Every section carries a **source badge** (FR-016a). Three kinds exist and
  they are not interchangeable:

    * `:aggregated` — read back from the per-minute snapshot tables, so it
      spans every instance sharing this database and lags by up to one flush;
    * `:recorded` — a `GROUP BY` over the recorded connection tables
      (`HostTrafficSummary`), so it also spans every instance, but it is
      keyed by the recorder's instance id rather than a node name and cannot
      follow the node picker;
    * `:live` — a point-in-time read of THIS node (pool registries,
      `StreamBudget`, `MemoryPressure`, the current in-memory metric window).

  Without the badges a multi-instance installation shows "97 requests" beside
  "0 pools / 0 hosts" with nothing explaining how both can be true.

  Values come straight from `PerformanceMetrics.get_metrics_for_tenant/2`
  (flat aggregate map, all durations in **microseconds**) and from the
  installation-global `SystemMetricSnapshot` rows. There is no intermediate
  card-shaped struct any more: a metric the aggregator does not produce simply
  has no key, and the template renders "–" for it rather than a fabricated 0.
  """

  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.FlowControl.Config, as: FlowControlConfig
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HostTrafficSummary
  alias Alternera.Proxy.MemoryPressure
  alias Alternera.Proxy.StreamBudget
  alias Alternera.Proxy.Streaming.PoolStats
  alias Alternera.Settings
  alias Alternera.SystemActor
  alias Alternera.Telemetry.PerformanceMetrics
  alias Alternera.Telemetry.PerformanceMetricSnapshot
  alias Alternera.Telemetry.SystemMetricSnapshot
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit
  alias AlterneraWeb.SafeParams

  import AlterneraWeb.DerivedAssigns, only: [derive: 4]

  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers,
    only: [format_bytes: 1, format_number: 1, format_wait_ms: 1]

  @default_per_page 10
  @valid_sort_fields ~w(host port http1_count http1_registered http2_count http2_registered total_pools)a
  @valid_sort_directions ~w(asc desc)a
  @default_sort_field :total_pools
  @default_sort_direction :desc

  # URL params carrying the Pools by Host table's search, sort and page, so a
  # reload or a shared link lands on the same rows. Prefixed because every
  # monitor tab shares one query string, and a bare `host` or `page` would be
  # read by whichever other tab uses that name. The default sort stays out of
  # the URL. The page is published after every change to the rows or the
  # page, which is also where a page past the end has been clamped; page 1
  # publishes "" (param dropped).
  @host_param "pools_host"
  @sort_param "pools_sort"
  @sort_dir_param "pools_sort_dir"
  @page_param "pools_page"

  # The Hosts table's search, sort and page, under a prefix of its own for the
  # same reason. Default sort is total bytes, busiest host first.
  @summary_host_param "summary_host"
  @summary_sort_param "summary_sort"
  @summary_sort_dir_param "summary_sort_dir"
  @summary_page_param "summary_page"
  @summary_sort_fields ~w(host connections bytes_sent bytes_received bytes_total)a
  @summary_default_sort_field :bytes_total
  @summary_default_sort_direction :desc

  # The Pipelines section's per-pipeline table, under a prefix of its own for
  # the same reason. Default sort is the match count, busiest pipeline first.
  @pipelines_name_param "pipelines_name"
  @pipelines_sort_param "pipelines_sort"
  @pipelines_sort_dir_param "pipelines_sort_dir"
  @pipelines_page_param "pipelines_page"
  @pipelines_sort_fields ~w(name matched failed timeouts async_started async_full async_failed request_avg request_p95 response_avg response_p95 reductions_avg reductions_p95 executions_written)a
  @pipelines_default_sort_field :matched
  @pipelines_default_sort_direction :desc

  embed_templates "metrics_tab_content.html"

  # The template's derived values, computed here rather than as `<% x = %>`
  # locals. A local is never change-tracked, so each section header, both
  # host tables and their pagination re-rendered on every 5s tick, whether or
  # not their data moved, and each table call re-sent every attribute. See
  # `AlterneraWeb.DerivedAssigns`; the dependency lists must name every
  # assign the function reads.
  @impl true
  def render(assigns) do
    assigns
    |> derive(:states, [:perf_metrics, :system_metrics], fn a ->
      section_states(a.perf_metrics, a.system_metrics)
    end)
    |> derive(
      :hosts_state,
      [:tenant_id, :host_summary, :host_summary_loaded?, :host_summary_failed?],
      fn a ->
        host_summary_state(
          a.tenant_id,
          a.host_summary,
          a.host_summary_loaded?,
          a.host_summary_failed?
        )
      end
    )
    |> derive(
      :summary,
      [
        :host_summary,
        :summary_search,
        :summary_sort_field,
        :summary_sort_direction,
        :summary_page,
        :pools_per_page
      ],
      fn a ->
        summary_page(
          a.host_summary,
          a.summary_search,
          a.summary_sort_field,
          a.summary_sort_direction,
          a.summary_page,
          a.pools_per_page
        )
      end
    )
    |> derive(
      :pipelines_view,
      [
        :pipeline_rows,
        :pipelines_search,
        :pipelines_sort_field,
        :pipelines_sort_direction,
        :pipelines_page,
        :pools_per_page
      ],
      fn a ->
        pipelines_page_view(
          a.pipeline_rows,
          a.pipelines_search,
          a.pipelines_sort_field,
          a.pipelines_sort_direction,
          a.pipelines_page,
          a.pools_per_page
        )
      end
    )
    |> derive(:step_timeouts_view, [:pipeline_rows], &step_timeouts_view(&1.pipeline_rows))
    |> derive(
      :pools_view,
      [:tenant_pools, :host_search, :sort_field, :sort_direction, :pools_page, :pools_per_page],
      &pools_view/1
    )
    |> metrics_tab_content()
  end

  defp pools_view(a) do
    sorted =
      a.tenant_pools
      |> filtered_pools(a.host_search)
      |> sorted_pools(a.sort_field, a.sort_direction)

    total_count = length(sorted)

    %{
      rows: paginated_pools(sorted, a.pools_page, a.pools_per_page),
      total_count: total_count,
      total_pages: total_pages(total_count, a.pools_per_page)
    }
  end

  # Snapshots land once a minute, so re-reading the range aggregate faster
  # than that only burns database round trips. Between reloads the live
  # sections (pools, budget, memory, this node's window) still tick at the
  # 5s broadcast cadence.
  @perf_reload_interval_s 60

  # An unknown timeline series is a programming error, not a data condition:
  # the previous default clause silently reshaped every unknown key as
  # requests/sec, so a typo produced a plausible-looking wrong chart.
  # `Mix.env/0` is compile-time only — it is not available in a release.
  @raise_on_unknown_graph Mix.env() != :prod

  @timeline_graphs [
    {"requests_per_sec", "Req/sec", "hero-chart-bar"},
    {"response_time", "Response Time", "hero-clock"},
    {"errors_refusals", "Errors", "hero-exclamation-triangle"},
    {"websocket_throughput", "WebSocket", "hero-arrows-right-left"},
    {"ssl_handshake", "TLS Handshake", "hero-lock-closed"},
    {"proxy_overhead", "Proxy Overhead", "hero-funnel"},
    {"pipeline_cost", "Pipelines", "hero-adjustments-horizontal"},
    {"recording_depth", "Recording Queue", "hero-circle-stack"},
    {"queue_pressure", "Queues", "hero-queue-list"},
    {"pools", "Pools", "hero-square-3-stack-3d"},
    {"stream_budget", "Stream Budget", "hero-scale"},
    {"memory_window", "Memory / Window", "hero-cpu-chip"},
    {"held_memory", "Body Memory", "hero-inbox-stack"},
    {"cpu", "CPU", "hero-bolt"},
    {"reductions", "Reductions", "hero-cog-6-tooth"},
    {"beam_memory", "Runtime Memory", "hero-circle-stack"},
    {"ports_processes", "Ports / Processes", "hero-server-stack"}
  ]

  # Series read from `SystemMetricSnapshot` (per node) rather than from the
  # tenant's rows.
  @system_timeline_graphs ~w(recording_depth queue_pressure memory_window held_memory cpu reductions beam_memory ports_processes)

  # Series whose current-minute point comes from live node/tenant STATE —
  # pool registries, budget counters, RAM — rather than from the aggregator's
  # in-memory traffic window.
  @live_state_graphs ~w(recording_depth queue_pressure pools stream_budget memory_window held_memory cpu reductions beam_memory ports_processes)

  @timeline_graph_keys Enum.map(@timeline_graphs, &elem(&1, 0))
  @default_timeline_graph "response_time"

  # Recording buffers, in render order, with the prefix the snapshot columns
  # and the live broadcast slice both use.
  @recording_buffers [
    {:exchange, "HTTP exchanges"},
    {:connection, "Connections"},
    {:ws_message, "WebSocket messages"},
    {:ws_session, "WebSocket sessions"},
    {:test_execution, "Test executions"}
  ]

  # One line per graph saying what it plots and in what unit. Without these the
  # tab labels are a guess — "Recording" and "Errors" in particular read as
  # anything. A function rather than an attribute: the reductions caption reads
  # `PerformanceMetrics.reductions_min_requests/0`, and calling that at compile
  # time recompiled this file on every edit to the proxy core.
  defp timeline_captions do
    %{
      "requests_per_sec" =>
        "HTTP requests per second: the average over each minute, and the busiest " <>
          "single second inside that minute. Relayed WebSocket traffic is not " <>
          "counted — only the upgrade request that opens a session. Across " <>
          "several nodes both lines are the nodes added together.",
      "response_time" =>
        "How long an HTTP request took end to end, from arrival to the response " <>
          "being sent, including the time the upstream spent producing it. A " <>
          "WebSocket session's own duration is never in here — only the handshake " <>
          "that opened it. Across several nodes the average is weighted by how " <>
          "many requests each node timed, and P95 and max are the worst node's.",
      "errors_refusals" =>
        "5xx responses returned by upstreams, and requests the proxy itself " <>
          "refused at the front door before forwarding anything. Counted across " <>
          "every node sharing this database.",
      "websocket_throughput" =>
        "Relayed WebSocket traffic per second, both directions combined. This is " <>
          "the only series that counts frames — frames are not requests and " <>
          "appear nowhere in Req/sec or Response Time. Across several nodes the " <>
          "rates are added together.",
      "ssl_handshake" =>
        "TLS negotiation time on both legs: inbound is the interception " <>
          "handshake the proxy performs with the client inside a CONNECT " <>
          "tunnel, upstream is the proxy dialling an origin. TCP connect time " <>
          "is excluded from both, so they are directly comparable. Across " <>
          "several nodes each average is weighted by its handshake count, and " <>
          "each P95 is the worst node's.",
      "proxy_overhead" =>
        "Time spent inside the proxy before the upstream call, per stage: " <>
          "authentication, pipeline matching and steps, test matching. Average " <>
          "per minute, weighted by request count across nodes; the tooltip " <>
          "shows the worst node's p95.",
      "pipeline_cost" =>
        "Average time per exchange a pipeline applied to, by part: matching, the " <>
          "request phases and the response phases (a held body's decoding and " <>
          "encoding included), and outbound, the part of request and response " <>
          "the steps spent waiting on calls outside the proxy (Request steps). " <>
          "Weighted by those exchanges across nodes; the " <>
          "tooltip shows the worst node's p95. A minute with no such exchange is " <>
          "a gap.",
      "recording_depth" =>
        "Rows captured but not yet written to the database, one line per " <>
          "recording buffer — the deepest each queue got within the minute. " <>
          "The buffers are shared by every tenant, so this is the whole " <>
          "installation's recording backlog, not this tenant's. Flat and low " <>
          "means recording is keeping up with traffic.",
      "queue_pressure" =>
        "Where work piled up, one line per queue — the deepest each got within " <>
          "the minute. Inbound is connections waiting to be accepted, outbound " <>
          "is requests waiting for an upstream connection, and the two database " <>
          "lines are the recording path. Every queue is shared by all tenants on " <>
          "this node, so this is the node's backlog, not this tenant's.",
      "pools" =>
        "This tenant's upstream connection pools: how many were alive versus how " <>
          "many were still registered. Registered outlives alive until the idle " <>
          "timeout, so a persistent gap between the two lines is churn. Counted " <>
          "across every node sharing this database.",
      "stream_budget" =>
        "Concurrent upstream streams this tenant held, against the budget " <>
          "allowed at the time. The budget halves when streams are refused and " <>
          "recovers gradually, so a dip below the dashed starting value is the " <>
          "proxy backing off under pressure. Across all nodes the budget shown " <>
          "is the most constrained one.",
      "held_memory" =>
        "Memory held for pipelines: the bodies they hold and what their steps " <>
          "reserve to work on them, against the limit in force (dashed; it " <>
          "falls under memory pressure). A step with no room waits in line, " <>
          "in order, though a smaller one may pass a larger one in its first " <>
          "second of waiting; Waiting is the longest the line got in the " <>
          "minute, Refused the steps and bodies turned away (503 or 502, or a " <>
          "body passed through untouched). Shared by every tenant on this node; " <>
          "across nodes the bytes and counts are added together.",
      "memory_window" =>
        "Available system RAM and the HTTP/2 inbound window it sets, for this " <>
          "node. The window follows RAM in fixed steps — when RAM falls past a " <>
          "threshold the window drops to the next tier, which caps how much " <>
          "each connection can buffer. Both are shared by every tenant here.",
      "cpu" =>
        "How busy this node's schedulers were, as a percentage of the time each " <>
          "class was awake. The runtime keeps three pools and each saturates on " <>
          "its own. Normal carries ordinary request work. Dirty CPU runs native " <>
          "calls too long to interrupt, which is where TLS and crypto land. " <>
          "Dirty IO runs native calls that wait on the disk — recording writes, " <>
          "body files, log output. Network sockets are in none of them: the " <>
          "runtime polls those itself. Load per core is the host's own " <>
          "one-minute average and counts everything on the machine, not just " <>
          "the proxy — read it on the right-hand axis.",
      "reductions" =>
        "Work this node's runtime did, counted in reductions: one is roughly a " <>
          "function call. No clock is involved, so a busy host or a noisy " <>
          "neighbour does not move it, which makes per request the steadiest " <>
          "figure for comparing two builds — lower is better. Work done in " <>
          "native code is undercounted, TLS encryption above all. Per request " <>
          "reads on the right-hand axis and is only drawn for a minute that " <>
          "served at least #{PerformanceMetrics.reductions_min_requests()} " <>
          "requests: the node's background work divided by a handful of " <>
          "requests reads as a cost they never had. Across several nodes the " <>
          "rates are added together, and per request is every node's " <>
          "reductions over every node's requests.",
      "beam_memory" =>
        "Memory held by the proxy runtime itself, split by what holds it. " <>
          "Binary is request and response bodies and TLS buffers, and is where a " <>
          "leak shows first. The ceiling this is spending against — the " <>
          "container's memory limit where one is set, otherwise the host's total " <>
          "RAM — sits orders of magnitude above these lines and would flatten " <>
          "them, so it is shown on the Instance Health card instead.",
      "ports_processes" =>
        "Open ports and live processes on this node. Sockets are the subset of " <>
          "ports that carry network connections — not a connection count, since " <>
          "a TLS connection holds more than one port. Processes read on the " <>
          "right-hand axis. The runtime limits are far above these counts and " <>
          "would flatten the lines, so they are shown on the Instance Health " <>
          "card instead. A line climbing while traffic is flat is a leak."
    }
  end

  @doc "The timeline series this tab can chart, as `{key, label, icon}`."
  def timeline_graphs, do: @timeline_graphs

  @doc "One-line description of what the given timeline graph plots."
  def timeline_caption(graph), do: Map.get(timeline_captions(), graph)

  @doc """
  Which population the given timeline graph describes. The node-scoped series
  read shared per-node state — every tenant's rows, queues and RAM — while the
  rest are the selected tenant's alone.
  """
  def timeline_scope(graph) when graph in @system_timeline_graphs, do: :installation
  def timeline_scope(_graph), do: :tenant

  @doc "Recording buffers in render order, as `{prefix, label}`."
  def recording_buffers, do: @recording_buffers

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:away?, false)
     |> assign(:pool_stats, %{pool_count: 0, pools: []})
     |> assign(:pools_sampled_at, nil)
     |> assign(:memory_pressure, initial_memory_pressure())
     # Read rather than computed: utilisation needs two scheduler readings, so
     # only the aggregator can produce it. nil until its first 5s tick.
     |> assign(:instance_health, PerformanceMetrics.instance_health())
     |> assign(:stream_budget, initial_stream_budget())
     |> assign(:held_bytes_budget, HeldBytesBudget.stats())
     |> assign(:pool_config, %{})
     |> assign(:tenant_pools, [])
     |> assign(:host_search, "")
     |> assign(:pools_page, 1)
     |> assign(:pools_per_page, @default_per_page)
     |> assign(:sort_field, @default_sort_field)
     |> assign(:sort_direction, @default_sort_direction)
     # Per-host summary (recorded connections, all instances). `loaded?` is
     # false until the first read answers, so the section can tell "still
     # reading" from "nothing recorded".
     |> assign(:host_summary, [])
     |> assign(:host_summary_loaded?, false)
     |> assign(:host_summary_failed?, false)
     |> assign(:summary_search, "")
     |> assign(:summary_page, 1)
     |> assign(:summary_sort_field, @summary_default_sort_field)
     |> assign(:summary_sort_direction, @summary_default_sort_direction)
     # Per-pipeline rows (snapshot-backed, follow the node picker). Each row
     # carries the pipeline's name, read with the rows.
     |> assign(:pipeline_rows, [])
     |> assign(:pipeline_rows_loaded?, false)
     |> assign(:pipelines_search, "")
     |> assign(:pipelines_page, 1)
     |> assign(:pipelines_sort_field, @pipelines_default_sort_field)
     |> assign(:pipelines_sort_direction, @pipelines_default_sort_direction)
     |> assign(:last_refresh, System.system_time(:second))
     |> assign(:paused_at, nil)
     # Time range filter
     |> assign(:time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:time_range_minutes, 60)
     |> assign(:custom_range, false)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     # Ranges earlier timeline zooms left, newest first, for Zoom out.
     |> assign(:zoom_history, [])
     |> assign(:filter_errors, %{})
     # Aggregated metrics (snapshot-backed, all instances)
     |> assign(:perf_metrics, PerformanceMetrics.empty_aggregated_metrics())
     |> assign(:system_metrics, PerformanceMetrics.empty_system_metrics())
     |> assign(:perf_reload_after, 0)
     # Live installation slice for THIS node (nil until the first broadcast)
     |> assign(:system_live, nil)
     # Timeline chart state
     |> assign(:timeline_collapsed, false)
     |> assign(:timeline_graph, @default_timeline_graph)
     # nil = every node (the cluster view). The list is filled from whichever
     # nodes wrote a system row in the loaded window; see `load_node_list/1`.
     |> assign(:metrics_node, nil)
     |> assign(:metrics_nodes, [])
     |> assign(:this_node, to_string(Node.self()))
     |> assign(:live_excluded, false)
     |> assign(:timeline_loading, false)
     |> assign(:timeline_has_data, false)
     |> assign(:timeline_resolution, :minutes)
     |> assign(:timeline_bucket_duration, 60)
     |> assign(:timeline_cache, %{})
     |> assign(:timeline_total_count, 0)}
  end

  @impl true
  def update(%{pool_stats_update: stats}, socket) do
    # Live, node-local state arrives every 5s. It updates the "this instance,
    # live" sections directly; the aggregated sections are reloaded from the
    # snapshot tables at most once per flush interval (see
    # `maybe_reload_aggregates/1`) so the tiles keep matching the SELECTED
    # time range instead of collapsing to the current minute.
    socket =
      socket
      |> assign(:away?, Offline.away?())
      |> assign_live_pools(stats)
      |> assign(
        :memory_pressure,
        Map.get(stats, :memory_pressure) || socket.assigns.memory_pressure
      )
      |> assign(:stream_budget, Map.get(stats, :stream_budget) || socket.assigns.stream_budget)
      |> assign(
        :held_bytes_budget,
        Map.get(stats, :held_bytes_budget) || socket.assigns.held_bytes_budget
      )
      |> assign(
        :instance_health,
        Map.get(stats, :instance_health) || socket.assigns.instance_health
      )
      |> assign(:system_live, Map.get(stats, :system) || socket.assigns.system_live)
      |> assign(:last_refresh, System.system_time(:second))

    socket =
      case Map.get(stats, :perf_metrics) do
        # `:no_update` means this tenant had no samples in the current window
        # — keep the last known aggregate rather than blanking to zero.
        :no_update -> socket
        perf when is_map(perf) -> maybe_reload_aggregates(socket)
        _ -> socket
      end

    {:ok, push_provisional_bucket(socket, stats)}
  end

  @impl true
  def update(%{new_snapshot: snapshot_data}, socket) do
    # A minute was flushed: append its bucket instead of reloading the range.
    # Not onto a window that has ended — a custom range, or one the range's
    # ‹ › stepped back to — whose chart a bucket from now would stretch.
    graph_type = socket.assigns.timeline_graph

    socket =
      if live_window?(socket) and graph_type not in @system_timeline_graphs and
           not Offline.away?() do
        start_flushed_append(socket, graph_type, snapshot_data)
      else
        socket
      end

    {:ok, assign(socket, :last_refresh, System.system_time(:second))}
  end

  @impl true
  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    socket =
      socket
      |> load_pool_data()
      |> load_metrics()
      |> load_timeline_data()

    {:ok, socket}
  end

  @impl true
  # Command palette: clear_filters is a no-op for MetricsTab as it has no filter state,
  # but we must handle it explicitly to avoid the catch-all silently ignoring it.
  def update(%{clear_filters: true}, socket) do
    {:ok, socket}
  end

  def update(%{timeline_zoom: %{"from" => from_iso, "to" => to_iso}}, socket) do
    # Forwarded from parent LiveView (JS hooks pushEvent to parent, not component)
    socket = handle_timeline_zoom(socket, from_iso, to_iso)
    {:ok, socket}
  end

  # The parent sends the shared range with the window the range's ‹ ›
  # stepped to, and a custom range's dates when a step moved them.
  def update(%{set_time_range: time_range} = update, socket) when time_range != :custom do
    anchor = update[:set_time_anchor]

    socket =
      socket
      |> forget_zoom_history_unless(
        {time_range, anchor} == {socket.assigns.time_range, socket.assigns.time_anchor}
      )
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, anchor)
      |> assign(:custom_range, false)
      |> assign(
        :time_range_minutes,
        effective_minutes(socket, time_range, nil, nil)
      )
      |> assign(:filter_errors, %{})
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_metrics()
      |> load_timeline_data()

    {:ok, socket}
  end

  def update(%{set_time_range: :custom} = update, socket) do
    date_from = DatetimeHelpers.sent_or_kept(update[:set_date_from], socket.assigns.date_from)
    date_to = DatetimeHelpers.sent_or_kept(update[:set_date_to], socket.assigns.date_to)

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(
        :time_range_minutes,
        effective_minutes(socket, :custom, date_from, date_to)
      )
      |> assign(:custom_range, true)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_metrics()
        |> load_timeline_data()
      else
        socket
      end

    {:ok, socket}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns.id)
      |> then(fn s ->
        # Only assign these on initial mount (when passed from parent).
        # send_update calls (e.g. set_time_range) won't include them.
        if Map.has_key?(assigns, :tenant_id) do
          s
          |> assign(:tenant_id, assigns.tenant_id)
          |> assign(:current_user, assigns.current_user)
          |> assign(:timezone, assigns[:timezone] || "UTC")
          |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
          |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
          |> assign(:paused_at, assigns[:paused_at])
          |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
        else
          s
        end
      end)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  # The three tables' search, sort and page, read back from the URL: the
  # pools, the Hosts summary and the per-pipeline table.
  defp assign_table_params(socket, assigns) do
    socket
    |> assign(:host_search, assigns[:initial_pools_host] || "")
    |> assign(:sort_field, parse_sort_field(assigns[:initial_pools_sort]))
    |> assign(:sort_direction, parse_sort_direction(assigns[:initial_pools_sort_dir]))
    |> assign(:pools_page, SafeParams.to_page(assigns[:initial_pools_page]))
    |> assign(:summary_search, assigns[:initial_summary_host] || "")
    |> assign(:summary_sort_field, parse_summary_sort_field(assigns[:initial_summary_sort]))
    |> assign(
      :summary_sort_direction,
      parse_summary_sort_direction(assigns[:initial_summary_sort_dir])
    )
    |> assign(:summary_page, SafeParams.to_page(assigns[:initial_summary_page]))
    |> assign(:pipelines_search, assigns[:initial_pipelines_name] || "")
    |> assign(
      :pipelines_sort_field,
      parse_pipelines_sort_field(assigns[:initial_pipelines_sort])
    )
    |> assign(
      :pipelines_sort_direction,
      parse_pipelines_sort_direction(assigns[:initial_pipelines_sort_dir])
    )
    |> assign(:pipelines_page, SafeParams.to_page(assigns[:initial_pipelines_page]))
  end

  # Reset on every entry to the tab (see TabVisit), so the table's search,
  # sort and page are read back from the URL each time, as the other tabs do.
  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized do
      socket
    else
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""
      initial_timeline_graph = valid_graph(assigns[:initial_timeline_graph])
      timezone = assigns[:timezone] || "UTC"

      {initial_date_from, initial_date_to} =
        if initial_time_range == :custom do
          RangeLimit.default_dates(
            initial_date_from,
            initial_date_to,
            assigns[:range_limit],
            timezone,
            assigns[:paused_at]
          )
        else
          {initial_date_from, initial_date_to}
        end

      initial_filter_errors =
        if initial_time_range == :custom do
          FilterHelpers.validate_date_range_fields(%{}, initial_date_from, initial_date_to)
        else
          %{}
        end

      time_range_minutes =
        effective_minutes(socket, initial_time_range, initial_date_from, initial_date_to)

      socket
      |> assign(:initialized, true)
      |> assign(:time_range, initial_time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
      |> assign(:custom_range, initial_time_range == :custom)
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:time_range_minutes, time_range_minutes)
      |> assign(:timeline_graph, initial_timeline_graph)
      |> select_node(presence(assigns[:initial_timeline_node]))
      |> assign_table_params(assigns)
      |> load_pool_data()
      |> load_metrics()
      |> load_timeline_data()
    end
  end

  # The sort from the URL is user input: anything but a sortable column and a
  # direction falls back to the default.
  defp parse_sort_field(value) do
    case validate_atom(value || "", @valid_sort_fields) do
      {:ok, field} -> field
      :error -> @default_sort_field
    end
  end

  defp parse_sort_direction(value) do
    case validate_atom(value || "", @valid_sort_directions) do
      {:ok, direction} -> direction
      :error -> @default_sort_direction
    end
  end

  defp parse_summary_sort_field(value) do
    case validate_atom(value || "", @summary_sort_fields) do
      {:ok, field} -> field
      :error -> @summary_default_sort_field
    end
  end

  defp parse_summary_sort_direction(value) do
    case validate_atom(value || "", @valid_sort_directions) do
      {:ok, direction} -> direction
      :error -> @summary_default_sort_direction
    end
  end

  defp parse_pipelines_sort_field(value) do
    case validate_atom(value || "", @pipelines_sort_fields) do
      {:ok, field} -> field
      :error -> @pipelines_default_sort_field
    end
  end

  defp parse_pipelines_sort_direction(value) do
    case validate_atom(value || "", @valid_sort_directions) do
      {:ok, direction} -> direction
      :error -> @pipelines_default_sort_direction
    end
  end

  # A graph key from the URL is user input: fall back to the default rather
  # than letting an unknown key reach `format_snapshots_as_buckets/2`.
  defp valid_graph(graph) when graph in @timeline_graph_keys, do: graph
  defp valid_graph(_), do: @default_timeline_graph

  # Rows written before the node column existed have a genuinely unknown
  # writer, so an equality filter drops them: they cannot be claimed for the
  # selected node. They stay visible under "All nodes".
  defp filter_by_node(snapshots, nil), do: snapshots

  defp filter_by_node(snapshots, node),
    do: Enum.filter(snapshots, &(Map.get(&1, :node) == node))

  # THE page-wide node selection, in one place.
  #
  # `live_excluded` is derived here rather than recomputed at each use: the
  # "this instance, live" sections and the timeline's provisional
  # current-minute point all describe the same node-local state, and if they
  # ever disagreed the page would contradict itself about one number.
  defp select_node(socket, node) do
    socket
    |> assign(:metrics_node, node)
    |> assign(:live_excluded, node != nil and node != socket.assigns.this_node)
  end

  # A node name from the URL is not validated here — the loaded rows are the
  # only authority on which nodes exist, and they are not read yet.
  defp presence(value) when is_binary(value) and value != "", do: value
  defp presence(_), do: nil

  # A custom range's length, a rolling range's minutes, or how much of Today,
  # This week or This month has passed.
  defp effective_minutes(socket, range, date_from, date_to) do
    %{range_limit: limit, timezone: timezone} = socket.assigns

    {date_from, date_to} =
      RangeLimit.dates(date_from, date_to, limit, timezone, socket.assigns[:paused_at])

    range
    |> RangeLimit.range(limit)
    |> DatetimeHelpers.get_time_range_minutes(date_from, date_to, timezone, 60)
  end

  # ------------------------------------------------------------------
  # Live, node-local state (source badge: "this instance, live")
  # ------------------------------------------------------------------

  # The tick's pool rows, unless the tab has read the registries itself since
  # they were sampled. The tick is sampled, folded and batched before it gets
  # here, so on a loaded node it can arrive after a Refresh that read newer
  # pools, and would put the older rows back. A payload without `:sampled_at`
  # is applied.
  defp assign_live_pools(socket, stats) do
    sampled_at = Map.get(stats, :sampled_at)
    read_at = socket.assigns.pools_sampled_at

    if sampled_at && read_at && sampled_at < read_at do
      socket
    else
      socket
      |> assign(:tenant_pools, stats.pools)
      |> assign(:pool_config, stats.pool_config)
      |> assign(:pool_stats, %{
        pool_count: stats.summary.total_http1_pools + stats.summary.total_http2_pools
      })
      |> assign(:pools_sampled_at, sampled_at)
      |> sync_pools_page()
    end
  end

  defp load_pool_data(socket) do
    tenant_id = socket.assigns.tenant_id

    # Taken before the read, the same way the tick stamps its sample, so the
    # two order correctly (`assign_live_pools/2`).
    sampled_at = System.monotonic_time()

    # Pool registries of THIS node only — a sibling instance's pools are
    # invisible here by construction, which is exactly why this section is
    # badged differently from the snapshot-backed ones.
    pool_stats = PoolStats.get_stats()
    http2_stats = PoolStats.get_http2_connection_stats()

    pool_config =
      if tenant_id do
        Settings.get_pool_config(tenant_id)
      else
        Settings.Defaults.pool_defaults()
      end

    # `pool_stats.pools` is already the union of `H1ConnectionPool.list_pools/0`
    # (protocol :http1) and `H2ConnectionHolder.list_holders/0` (protocol :http2)
    # — the same registries the streaming path uses. Since the legacy Mint pools
    # were removed, this is the single source; re-querying the registries
    # separately here would count every live pool/holder twice.
    tenant_pools =
      pool_stats.pools
      |> Enum.filter(fn pool -> pool.tenant_id == tenant_id end)
      |> Enum.group_by(&{&1.host, &1.port})
      |> Enum.map(fn {{host, port}, pools} ->
        http1_pools = Enum.filter(pools, &(&1.protocol == :http1))

        http1_live =
          Enum.count(http1_pools, fn pool ->
            case pool.pool_name do
              name when is_atom(name) and not is_nil(name) -> Process.whereis(name) != nil
              pid when is_pid(pid) -> Process.alive?(pid)
              _ -> false
            end
          end)

        http2_host_stats =
          Enum.find(http2_stats.hosts, fn h ->
            h.tenant_id == tenant_id && h.host == host && h.port == port
          end)

        {http2_live, http2_total} =
          if http2_host_stats do
            live =
              Enum.count(http2_host_stats.pools, fn p -> p.capacity[:status] == :connected end)

            {live, length(http2_host_stats.pools)}
          else
            {0, 0}
          end

        %{
          host: host,
          port: port,
          http1_count: http1_live,
          http1_registered: length(http1_pools),
          http2_count: http2_live,
          http2_registered: http2_total,
          total_pools: http1_live + http2_live
        }
      end)
      |> Enum.sort_by(& &1.total_pools, :desc)

    socket
    |> assign(:pool_stats, pool_stats)
    |> assign(:pool_config, pool_config)
    |> assign(:tenant_pools, tenant_pools)
    |> assign(:pools_sampled_at, sampled_at)
    |> assign(:last_refresh, System.system_time(:second))
    |> sync_pools_page()
  end

  # ------------------------------------------------------------------
  # Aggregated metrics (source badge: "aggregated")
  # ------------------------------------------------------------------

  # What was measured is in the database. While that is away the page keeps
  # what it shows, and the parts about this instance follow the ticks.
  defp load_metrics(socket) do
    socket = assign(socket, :away?, Offline.away?())

    if socket.assigns.away? do
      socket
      |> forget_other_figures()
      |> host_summary_failed()
      |> assign(:pipeline_rows_loaded?, true)
    else
      socket = read_metrics(socket)
      put_private(socket, :figures_of, figures_of(socket))
    end
  end

  # Figures of another node or time range have no place under the new one.
  defp forget_other_figures(socket) do
    if socket.private[:figures_of] in [nil, figures_of(socket)] do
      socket
    else
      socket
      |> put_private(:figures_of, nil)
      |> assign(:perf_metrics, PerformanceMetrics.empty_aggregated_metrics())
      |> assign(:system_metrics, PerformanceMetrics.empty_system_metrics())
      |> assign(:host_summary, [])
      |> assign(:pipeline_rows, [])
    end
  end

  defp figures_of(%{assigns: assigns}),
    do: Map.take(assigns, [:metrics_node, :time_range, :time_anchor, :date_from, :date_to])

  defp read_metrics(socket) do
    {from, to} = get_timeline_date_range(socket)

    # Read the node list FIRST: a node that stopped writing during the window
    # is no longer selectable, and narrowing the aggregate to a name with
    # nothing behind it would report zeros as if they were measurements.
    #
    # This re-reads the system rows that `fetch_metrics/4` reads again a few
    # lines down. That is a deliberate trade: the table holds one row per node
    # per minute, this runs at most once a flush interval (see
    # `maybe_reload_aggregates/1`), and folding the two into one call would
    # mean an aggregate reader that also returns the unfiltered node list —
    # a wider API for a query this small.
    nodes = fetch_nodes(from, to)

    socket =
      socket
      |> assign(:metrics_nodes, nodes)
      |> select_node(if socket.assigns[:metrics_node] in nodes, do: socket.assigns[:metrics_node])

    {perf, system} =
      fetch_metrics(socket.assigns.tenant_id, from, to, socket.assigns.metrics_node)

    socket
    |> assign(:perf_metrics, perf)
    |> assign(:system_metrics, system)
    |> assign(:perf_reload_after, System.monotonic_time(:second) + @perf_reload_interval_s)
    |> assign(:last_refresh, System.system_time(:second))
    |> load_host_summary(from, to)
    |> load_pipeline_rows(from, to)
  end

  # The per-pipeline rows, off the render path like the Hosts table: same
  # window and node as the tiles, and the tenant's pipeline names read with
  # them so a row names its pipeline. Without a tenant there are no
  # pipelines to read.
  defp load_pipeline_rows(socket, from, to) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id && connected?(socket) do
      node = socket.assigns.metrics_node

      start_async(socket, :load_pipeline_rows, fn ->
        metrics =
          PerformanceMetrics.get_pipeline_metrics(tenant_id, from: from, to: to, node: node)

        names = pipeline_names(tenant_id)
        Enum.map(metrics, &Map.put(&1, :name, pipeline_row_name(&1, names)))
      end)
    else
      socket
    end
  end

  # id => name for every pipeline of the tenant, read as the snapshot tables
  # are (system actor, scoped by the tenant). A failed read leaves every row
  # named as deleted, which is wrong, so it is logged.
  defp pipeline_names(tenant_id) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.id, &1.name})

      {:error, error} ->
        Logger.error(
          "[MetricsTab] Failed to read pipeline names for tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  @doc """
  The name a per-pipeline row shows: the pipeline's as it is now; for one
  the tenant no longer has, the name its snapshots recorded and
  "(deleted)"; and "Deleted pipeline" with the first 8 characters of its id
  when no snapshot recorded one either.
  """
  def pipeline_row_name(%{pipeline_id: pipeline_id} = row, names) do
    case {Map.get(names, pipeline_id), Map.get(row, :pipeline_name)} do
      {nil, nil} -> "Deleted pipeline #{String.slice(to_string(pipeline_id), 0, 8)}"
      {nil, recorded} -> "#{recorded} (deleted)"
      {name, _recorded} -> name
    end
  end

  # Three GROUP BYs over the connection tables, off the render path: the
  # section keeps its last rows until the new ones land, and a failed read
  # keeps them too — a host that moved bytes must not vanish because one
  # reload failed. Without a tenant there is nothing to read — the tables are
  # per tenant — and the template says so (`host_summary_state/4`) rather
  # than waiting for a load that never starts.
  defp load_host_summary(socket, from, to) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id && connected?(socket) do
      start_async(socket, :load_host_summary, fn ->
        HostTrafficSummary.for_tenant(tenant_id, from, to)
      end)
    else
      socket
    end
  end

  defp maybe_reload_aggregates(socket) do
    # Frozen windows never move, so a paused tab must not re-read the range.
    if socket.assigns[:paused_at] == nil and
         System.monotonic_time(:second) >= socket.assigns.perf_reload_after do
      load_metrics(socket)
    else
      socket
    end
  end

  defp fetch_nodes(from_time, to_time) do
    PerformanceMetrics.list_nodes(from: from_time, to: to_time)
  rescue
    e ->
      Logger.error("[MetricsTab] Failed to list metric nodes: #{inspect(e)}")
      []
  end

  defp fetch_metrics(nil, from_time, to_time, node) do
    case PerformanceMetrics.get_global_metrics(from: from_time, to: to_time, node: node) do
      nil ->
        {PerformanceMetrics.empty_aggregated_metrics(), PerformanceMetrics.empty_system_metrics()}

      aggregate ->
        {Map.delete(aggregate, :system),
         Map.get(aggregate, :system) || PerformanceMetrics.empty_system_metrics()}
    end
  rescue
    e ->
      Logger.error("[MetricsTab] Failed to load global performance metrics: #{inspect(e)}")
      {PerformanceMetrics.empty_aggregated_metrics(), PerformanceMetrics.empty_system_metrics()}
  end

  # The system table has no tenant, so a tenant-scoped tab reads it on its own
  # rather than paying for `get_global_metrics/1`, which would scan EVERY
  # tenant's rows just to reach the same handful of system rows.
  defp fetch_metrics(tenant_id, from_time, to_time, node) do
    perf =
      PerformanceMetrics.get_metrics_for_tenant(tenant_id,
        from: from_time,
        to: to_time,
        node: node
      ) || PerformanceMetrics.empty_aggregated_metrics()

    {perf, PerformanceMetrics.get_system_metrics(from: from_time, to: to_time, node: node)}
  rescue
    e ->
      Logger.error("[MetricsTab] Failed to load performance metrics: #{inspect(e)}")
      {PerformanceMetrics.empty_aggregated_metrics(), PerformanceMetrics.empty_system_metrics()}
  end

  defp num(row, field), do: Map.get(row, field) || 0

  # A metric that only exists when something was actually measured.
  #
  # The snapshot stores 0 — not NULL — for a minute with no samples, so reading
  # the column is not enough to tell "the latency was zero" from "there was no
  # latency to measure". The sample count is the only honest gate. Half the
  # minutes on a busy box have `latency_samples = 0` (a tenant relaying
  # WebSocket frames or terminating TLS but serving no HTTP), and every one of
  # them used to draw a 0µs floor.
  defp measured(row, field, samples_field) do
    if num(row, samples_field) > 0, do: Map.get(row, field), else: nil
  end

  # ------------------------------------------------------------------
  # Events
  # ------------------------------------------------------------------

  @impl true
  def handle_event("refresh_metrics", _params, socket) do
    socket =
      socket
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_metrics()
      |> load_timeline_data()

    {:noreply, socket}
  end

  def handle_event("toggle_stats", _params, socket) do
    send(self(), {:toggle_stats_collapsed})
    {:noreply, socket}
  end

  # A search or a sort sends the table back to page 1; `sync_pools_page/1`
  # publishes that, and the search or sort goes into the URL beside it.
  def handle_event("search_hosts", %{"host_search" => search}, socket) do
    socket =
      socket
      |> assign(:host_search, search)
      |> assign(:pools_page, 1)
      |> sync_pools_page()

    notify_parent({:url_params_changed, %{@host_param => search}})

    {:noreply, socket}
  end

  def handle_event("change_pools_page", %{"page" => page}, socket) do
    {:noreply,
     socket
     |> assign(:pools_page, SafeParams.to_page(page))
     |> sync_pools_page()}
  end

  def handle_event("sort_pools", %{"field" => field, "direction" => direction}, socket) do
    with {:ok, field_atom} <- validate_atom(field, @valid_sort_fields),
         {:ok, dir_atom} <- validate_atom(direction, @valid_sort_directions) do
      socket =
        socket
        |> assign(:sort_field, field_atom)
        |> assign(:sort_direction, dir_atom)
        |> assign(:pools_page, 1)
        |> sync_pools_page()

      notify_parent({:url_params_changed, pools_sort_params(field_atom, dir_atom)})

      {:noreply, socket}
    else
      :error ->
        Logger.warning(
          "Ignoring pools sort on #{inspect(field)} #{inspect(direction)}: not a sortable column"
        )

        {:noreply, socket}
    end
  end

  # The Hosts table: same shape as the pools table above, under its own URL
  # prefix. A search or a sort sends it back to page 1.
  def handle_event("search_summary_hosts", %{"summary_host" => search}, socket) do
    socket =
      socket
      |> assign(:summary_search, search)
      |> assign(:summary_page, 1)
      |> sync_summary_page()

    notify_parent({:url_params_changed, %{@summary_host_param => search}})

    {:noreply, socket}
  end

  def handle_event("change_summary_page", %{"page" => page}, socket) do
    {:noreply,
     socket
     |> assign(:summary_page, SafeParams.to_page(page))
     |> sync_summary_page()}
  end

  def handle_event("sort_summary", %{"field" => field, "direction" => direction}, socket) do
    with {:ok, field_atom} <- validate_atom(field, @summary_sort_fields),
         {:ok, dir_atom} <- validate_atom(direction, @valid_sort_directions) do
      socket =
        socket
        |> assign(:summary_sort_field, field_atom)
        |> assign(:summary_sort_direction, dir_atom)
        |> assign(:summary_page, 1)
        |> sync_summary_page()

      notify_parent({:url_params_changed, summary_sort_params(field_atom, dir_atom)})

      {:noreply, socket}
    else
      :error ->
        Logger.warning(
          "Ignoring host summary sort on #{inspect(field)} #{inspect(direction)}: not a sortable column"
        )

        {:noreply, socket}
    end
  end

  # The Pipelines section's table: same shape again, under its own prefix.
  def handle_event("search_pipelines", %{"pipelines_name" => search}, socket) do
    socket =
      socket
      |> assign(:pipelines_search, search)
      |> assign(:pipelines_page, 1)
      |> sync_pipelines_page()

    notify_parent({:url_params_changed, %{@pipelines_name_param => search}})

    {:noreply, socket}
  end

  def handle_event("change_pipelines_page", %{"page" => page}, socket) do
    {:noreply,
     socket
     |> assign(:pipelines_page, SafeParams.to_page(page))
     |> sync_pipelines_page()}
  end

  def handle_event("sort_pipelines", %{"field" => field, "direction" => direction}, socket) do
    with {:ok, field_atom} <- validate_atom(field, @pipelines_sort_fields),
         {:ok, dir_atom} <- validate_atom(direction, @valid_sort_directions) do
      socket =
        socket
        |> assign(:pipelines_sort_field, field_atom)
        |> assign(:pipelines_sort_direction, dir_atom)
        |> assign(:pipelines_page, 1)
        |> sync_pipelines_page()

      notify_parent({:url_params_changed, pipelines_sort_params(field_atom, dir_atom)})

      {:noreply, socket}
    else
      :error ->
        Logger.warning(
          "Ignoring pipelines sort on #{inspect(field)} #{inspect(direction)}: not a sortable column"
        )

        {:noreply, socket}
    end
  end

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_time_range", %{"time_range" => ""}, socket), do: {:noreply, socket}

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        timezone
      )

    socket =
      socket
      |> assign(:zoom_history, [])
      |> assign(:time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:custom_range, true)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})

    notify_parent(
      {:url_params_changed,
       %{
         "time_range" => "custom",
         "time_at" => "",
         "date_from" => date_from,
         "date_to" => date_to
       }}
    )

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    socket =
      socket
      |> assign(:zoom_history, [])
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(
        :time_range_minutes,
        effective_minutes(socket, time_range, nil, nil)
      )
      |> assign(:custom_range, false)
      |> assign(:timeline_cache, %{})
      |> load_pool_data()
      |> load_metrics()
      |> load_timeline_data()

    notify_parent({:url_params_changed, %{"time_range" => time_range_str, "time_at" => ""}})

    {:noreply, socket}
  end

  def handle_event("unzoom_timeline", _params, socket) do
    case socket.assigns.zoom_history do
      [previous | rest] ->
        socket =
          socket
          |> assign(:zoom_history, rest)
          |> assign(previous)
          |> assign(:filter_errors, %{})
          |> assign(:timeline_cache, %{})
          |> load_pool_data()
          |> load_metrics()
          |> load_timeline_data()

        notify_parent({:url_params_changed, range_url_params(previous)})

        {:noreply, socket}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event("change_metrics_date_range", %{"metrics_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_metrics_date_range", %{"metrics_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  # Timeline event handlers

  def handle_event("toggle_timeline", _params, socket) do
    collapsed? = !socket.assigns.timeline_collapsed
    socket = assign(socket, :timeline_collapsed, collapsed?)

    # Collapsing removes the chart hook from the DOM, so every append pushed
    # while it is gone is lost. Reload on expand rather than re-pushing the
    # cache, which would be missing those minutes.
    socket = if collapsed?, do: socket, else: load_timeline_data(socket)

    {:noreply, socket}
  end

  def handle_event("switch_timeline_graph", %{"graph" => graph_type}, socket) do
    graph_type = valid_graph(graph_type)
    cache = socket.assigns.timeline_cache

    socket =
      if Map.has_key?(cache, graph_type) do
        # The cache paints the chart instantly, but it is frozen at its write
        # time: minutes flushed since then are missing and its window ends in
        # the past. Follow it with a fresh load so the graph catches up to now.
        cached = cache[graph_type]

        socket
        |> assign(:timeline_graph, graph_type)
        |> assign(:timeline_resolution, cached.resolution)
        |> assign(:timeline_bucket_duration, cached.bucket_duration_seconds)
        |> assign(:timeline_total_count, cached.total_count)
        |> assign(:timeline_has_data, cached.total_count > 0)
        |> push_cached_timeline_data(graph_type, cached)
        |> load_timeline_data()
      else
        socket
        |> assign(:timeline_graph, graph_type)
        |> load_timeline_data()
      end

    notify_parent({:url_params_changed, %{"metric_timeline_graph" => graph_type}})

    {:noreply, socket}
  end

  def handle_event("switch_metrics_node", %{"node" => node}, socket) do
    # "" is the "All nodes" option. An unknown node is treated the same way:
    # narrowing to a node that wrote nothing would show an empty page with no
    # obvious way back. `load_metrics` re-checks against the node list.
    node = if node in socket.assigns.metrics_nodes, do: node, else: nil

    socket =
      socket
      |> select_node(node)
      # The cache is keyed by graph alone, so a cached chart would be the wrong
      # node's. Drop it and reload.
      |> assign(:timeline_cache, %{})
      # The filter is page-wide: the aggregate tiles have to move with it, not
      # just the chart. Forcing the reload past `maybe_reload_aggregates/1`'s
      # once-a-minute gate is the point — the window did not change, the
      # population did.
      |> load_metrics()
      |> load_timeline_data()

    # The URL parameter keeps its original name: it is a public surface that
    # existing links already carry, and renaming it would break them.
    notify_parent({:url_params_changed, %{"metric_timeline_node" => node || ""}})

    {:noreply, socket}
  end

  @impl true
  def handle_async(:load_host_summary, {:ok, {:ok, rows}}, socket) do
    {:noreply,
     socket
     |> assign(:host_summary, rows)
     |> assign(:host_summary_loaded?, true)
     |> assign(:host_summary_failed?, false)
     |> sync_summary_page()}
  end

  # A failed read keeps the previous rows and says so: with none, the section
  # shows a read error rather than the "nothing recorded" empty state, which
  # would claim a measurement nobody made.
  def handle_async(:load_host_summary, {:ok, {:error, _reason}}, socket) do
    # Already logged by HostTrafficSummary with the failing read named.
    {:noreply, host_summary_failed(socket)}
  end

  def handle_async(:load_host_summary, {:exit, reason}, socket) do
    Logger.error("Host summary load crashed: #{inspect(reason)}")
    {:noreply, host_summary_failed(socket)}
  end

  def handle_async(:load_pipeline_rows, {:ok, rows}, socket) do
    {:noreply,
     socket
     |> assign(:pipeline_rows, rows)
     |> assign(:pipeline_rows_loaded?, true)
     |> sync_pipelines_page()}
  end

  # A crashed read keeps the previous rows: a pipeline that ran must not
  # vanish from the table because one reload failed.
  def handle_async(:load_pipeline_rows, {:exit, reason}, socket) do
    Logger.error("[MetricsTab] Per-pipeline metrics load crashed: #{inspect(reason)}")
    {:noreply, assign(socket, :pipeline_rows_loaded?, true)}
  end

  def handle_async(:load_timeline, {:ok, {:ok, result}}, socket) do
    %{graph_type: graph_type, buckets: buckets, from: from, to: to} = result
    total_count = length(buckets)

    socket =
      socket
      |> push_event("timeline:init", %{
        graph_type: graph_type,
        resolution: "minutes",
        bucket_duration_seconds: 60,
        from: DateTime.to_iso8601(from),
        to: DateTime.to_iso8601(to),
        # A relative window follows the wall clock, so the chart advances it
        # every minute on its own — a minute with no traffic produces no
        # snapshot and no broadcast, and the graph would otherwise stall there.
        # A custom range must NOT advance: every zoom lands there, and a window
        # that walks back to now takes the zoomed-in minutes off the left edge
        # the moment the next live point arrives.
        live: live_window?(socket),
        paused: socket.assigns[:paused_at] != nil,
        # The axis is labelled in the same zone the range filters are written
        # in, which is the viewer's setting — never the browser's guess.
        timezone: socket.assigns.timezone,
        theme: "light"
      })
      |> push_event("timeline:data", %{
        graph_type: graph_type,
        buckets: buckets,
        mode: "replace",
        has_more: false,
        total_count: total_count
      })
      |> assign(:timeline_loading, false)
      |> assign(:timeline_has_data, buckets != [])
      |> assign(:timeline_resolution, :minutes)
      |> assign(:timeline_bucket_duration, 60)
      |> assign(:timeline_total_count, total_count)
      |> cache_timeline_data(graph_type, %{
        buckets: buckets,
        from: from,
        to: to,
        total_count: total_count
      })

    {:noreply, socket}
  end

  @impl true
  def handle_async(:load_timeline, {:ok, {:error, reason}}, socket) do
    Logger.error("Failed to load metric snapshots: #{inspect(reason)}")

    socket =
      socket
      |> assign(:timeline_loading, false)
      |> push_event("timeline:error", %{message: "Failed to load timeline data"})

    {:noreply, socket}
  end

  @impl true
  def handle_async(
        :flushed_append,
        {:ok, {:ok, %{graph_type: graph_type, buckets: buckets}}},
        socket
      ) do
    # The graph may have been switched, or the window pinned, while the read
    # ran; a bucket of the old series has no place on the new chart.
    socket =
      if graph_type == socket.assigns.timeline_graph and live_window?(socket) and buckets != [] do
        buckets
        |> Enum.reduce(socket, fn bucket, acc ->
          push_event(acc, "timeline:append", %{graph_type: graph_type, bucket: bucket})
        end)
        |> assign(:timeline_has_data, true)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_async(:flushed_append, {:ok, {:error, reason}}, socket) do
    Logger.error("[MetricsTab] Failed to read the flushed minute's snapshots: #{inspect(reason)}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:flushed_append, {:exit, reason}, socket) do
    Logger.error("[MetricsTab] Flushed-minute append task crashed: #{inspect(reason)}")
    {:noreply, socket}
  end

  @impl true
  def handle_async(:load_timeline, {:exit, reason}, socket) do
    Logger.error("Timeline load task crashed: #{inspect(reason)}")
    {:noreply, assign(socket, :timeline_loading, false)}
  end

  defp host_summary_failed(socket) do
    socket
    |> assign(:host_summary_loaded?, true)
    |> assign(:host_summary_failed?, true)
  end

  defp validate_atom(value, allowlist) do
    atom = String.to_existing_atom(value)
    if atom in allowlist, do: {:ok, atom}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp handle_timeline_zoom(socket, from_iso, to_iso) do
    with {:ok, from, _} <- DateTime.from_iso8601(from_iso),
         {:ok, to, _} <- DateTime.from_iso8601(to_iso) do
      diff_seconds = DateTime.diff(to, from, :second)
      minutes = max(1, div(diff_seconds, 60))

      # Format as datetime-local strings for the date picker inputs
      date_from = FilterHelpers.format_datetime_local(from, socket.assigns.timezone)
      date_to = FilterHelpers.format_datetime_local(to, socket.assigns.timezone)

      socket =
        socket
        |> assign(
          :zoom_history,
          FilterHelpers.push_zoom_history(socket.assigns.zoom_history, current_range(socket))
        )
        |> assign(:time_range, :custom)
        |> assign(:time_anchor, nil)
        |> assign(:custom_range, true)
        |> assign(:date_from, date_from)
        |> assign(:date_to, date_to)
        |> assign(:time_range_minutes, minutes)
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_metrics()
        |> load_timeline_data()

      notify_parent(
        {:url_params_changed,
         %{
           "time_range" => "custom",
           "time_at" => "",
           "date_from" => date_from,
           "date_to" => date_to
         }}
      )

      socket
    else
      _ -> socket
    end
  end

  # Everything that says which window the tab shows, so a zoom out puts back
  # exactly the range the zoom left, preset or custom.
  defp current_range(socket) do
    Map.take(socket.assigns, [
      :time_range,
      :time_anchor,
      :custom_range,
      :date_from,
      :date_to,
      :time_range_minutes
    ])
  end

  # The parent answers every URL patch by pushing the range back in through
  # `set_time_range`, including the patch a zoom out itself made. That echo
  # carries the range the tab already shows, so only a different range means
  # the stack no longer leads back to where the user is.
  defp range_url_params(%{time_range: :custom, date_from: date_from, date_to: date_to}),
    do: %{
      "time_range" => "custom",
      "time_at" => "",
      "date_from" => date_from,
      "date_to" => date_to
    }

  defp range_url_params(%{time_range: range} = previous),
    do: %{
      "time_range" => to_string(range),
      "time_at" => Periods.to_param(previous[:time_anchor]) || ""
    }

  defp forget_zoom_history_unless(socket, true), do: socket
  defp forget_zoom_history_unless(socket, false), do: assign(socket, :zoom_history, [])

  defp handle_date_range_change(socket, date_from, date_to) do
    # The URL is sent the dates as they were picked, so the page can say that
    # it shortened them; the tab shows and reads the shortened ones.
    {picked_from, picked_to} = {date_from, date_to}

    {date_from, date_to} =
      RangeLimit.dates(
        date_from,
        date_to,
        socket.assigns.range_limit,
        socket.assigns.timezone,
        socket.assigns[:paused_at]
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:zoom_history, [])
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    if map_size(filter_errors) == 0 do
      time_range_minutes = effective_minutes(socket, :custom, date_from, date_to)

      socket =
        socket
        |> assign(:time_range_minutes, time_range_minutes)
        |> assign(:timeline_cache, %{})
        |> load_pool_data()
        |> load_metrics()
        |> load_timeline_data()

      notify_parent({:url_params_changed, %{"date_from" => picked_from, "date_to" => picked_to}})

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # ------------------------------------------------------------------
  # Pool table helpers (filtering / sorting / pagination)
  # ------------------------------------------------------------------

  def filtered_pools(tenant_pools, host_search) do
    if host_search == "" do
      tenant_pools
    else
      search_lower = String.downcase(host_search)

      Enum.filter(tenant_pools, fn pool ->
        String.contains?(String.downcase(pool.host), search_lower)
      end)
    end
  end

  def sorted_pools(pools, sort_field, sort_direction) do
    Enum.sort_by(pools, &Map.get(&1, sort_field), sort_direction)
  end

  def paginated_pools(pools, page, per_page) do
    pools
    |> Enum.drop((page - 1) * per_page)
    |> Enum.take(per_page)
  end

  def total_pages(total_count, per_page) do
    max(1, ceil(total_count / per_page))
  end

  defp pools_sort_params(@default_sort_field, @default_sort_direction),
    do: %{@sort_param => "", @sort_dir_param => ""}

  defp pools_sort_params(field, direction),
    do: %{@sort_param => Atom.to_string(field), @sort_dir_param => Atom.to_string(direction)}

  defp summary_sort_params(@summary_default_sort_field, @summary_default_sort_direction),
    do: %{@summary_sort_param => "", @summary_sort_dir_param => ""}

  defp summary_sort_params(field, direction),
    do: %{
      @summary_sort_param => Atom.to_string(field),
      @summary_sort_dir_param => Atom.to_string(direction)
    }

  defp pipelines_sort_params(@pipelines_default_sort_field, @pipelines_default_sort_direction),
    do: %{@pipelines_sort_param => "", @pipelines_sort_dir_param => ""}

  defp pipelines_sort_params(field, direction),
    do: %{
      @pipelines_sort_param => Atom.to_string(field),
      @pipelines_sort_dir_param => Atom.to_string(direction)
    }

  # As `sync_summary_page/1`, for the per-pipeline table.
  defp sync_pipelines_page(socket) do
    total_count =
      socket.assigns.pipeline_rows
      |> filtered_pipelines(socket.assigns.pipelines_search)
      |> length()

    page =
      min(socket.assigns.pipelines_page, total_pages(total_count, socket.assigns.pools_per_page))

    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{@pipelines_page_param => if(page > 1, do: to_string(page), else: "")}}}
    )

    assign(socket, :pipelines_page, page)
  end

  @doc "Narrows the per-pipeline rows to names containing the search, any case."
  def filtered_pipelines(rows, ""), do: rows

  def filtered_pipelines(rows, search) do
    search_lower = String.downcase(search)
    Enum.filter(rows, &String.contains?(String.downcase(&1.name), search_lower))
  end

  @doc "Filters, sorts and pages the per-pipeline rows for one render."
  def pipelines_page_view(rows, search, sort_field, sort_direction, page, per_page) do
    sorted =
      rows
      |> filtered_pipelines(search)
      |> Enum.sort_by(&pipeline_sort_value(&1, sort_field), sort_direction)

    total_count = length(sorted)

    %{
      rows: paginated_pools(sorted, page, per_page),
      total_count: total_count,
      total_pages: total_pages(total_count, per_page)
    }
  end

  # A row read before step timeouts were counted has no `timeouts`: it
  # sorts as none rather than as `nil`, which would sort before every count.
  defp pipeline_sort_value(row, :timeouts), do: Map.get(row, :timeouts) || 0
  defp pipeline_sort_value(row, field), do: Map.get(row, field)

  # At most this many step-timeout rows under the per-pipeline table; the
  # rest are counted in an "and N more" line.
  @step_timeout_rows_shown 50

  defp step_timeouts_view(pipeline_rows) do
    rows = step_timeout_rows(pipeline_rows)

    %{
      rows: Enum.take(rows, @step_timeout_rows_shown),
      more: max(length(rows) - @step_timeout_rows_shown, 0)
    }
  end

  @doc """
  The step timeouts of every per-pipeline row, flattened into one list: each
  entry of a row's `step_timeouts` with the row's `pipeline_id` and `name`
  (as `:pipeline_name`) and a DOM id of its own (`:dom_id`), sorted by count,
  most first, then by pipeline name and step id. A row without
  `step_timeouts` (one read before they were counted) adds nothing.
  """
  def step_timeout_rows(pipeline_rows) do
    pipeline_rows
    |> Enum.flat_map(fn row ->
      for entry <- Map.get(row, :step_timeouts) || [] do
        entry
        |> Map.put(:pipeline_id, row.pipeline_id)
        |> Map.put(:pipeline_name, Map.get(row, :name) || to_string(row.pipeline_id))
        |> Map.put(:dom_id, step_timeout_dom_id(row.pipeline_id, entry))
      end
    end)
    |> Enum.sort_by(&{-&1.count, &1.pipeline_name, &1.step_id || "", &1.phase || ""})
  end

  # Unique per pipeline, step, plugin, phase and how the step was stopped,
  # which is what a row of `step_timeouts` is keyed by; anything outside
  # `[A-Za-z0-9_-]` becomes `_` and a nil part `none`.
  defp step_timeout_dom_id(pipeline_id, entry) do
    parts =
      [pipeline_id, entry.step_id, entry.plugin, entry.phase, entry.stopped_by]
      |> Enum.map(fn
        nil -> "none"
        part -> String.replace(to_string(part), ~r/[^A-Za-z0-9_-]/, "_")
      end)

    Enum.join(["step-timeout" | parts], "-")
  end

  @doc ~s(A step-timeout phase in words: `"request_body"` is "request body"; nil is "—".)
  def step_timeout_phase_label("request"), do: "request"
  def step_timeout_phase_label("request_body"), do: "request body"
  def step_timeout_phase_label("response"), do: "response"
  def step_timeout_phase_label("response_body"), do: "response body"
  def step_timeout_phase_label(nil), do: "—"
  def step_timeout_phase_label(other), do: to_string(other)

  @doc """
  How a step that ran past its timeout was stopped, in words: `"killed"` is
  the watchdog's kill, `"stopped"` the step ending itself at its time.
  """
  def step_timeout_stopped_label("killed"), do: "Killed by the watchdog"
  def step_timeout_stopped_label("stopped"), do: "Stopped at its timeout"
  def step_timeout_stopped_label(other), do: to_string(other)

  @doc """
  The title of a per-pipeline row's Timeouts value: its split between the
  watchdog's kills and steps stopped at their timeout.
  """
  def pipeline_timeouts_title(row) do
    "Killed by the watchdog: #{Map.get(row, :timeouts_killed) || 0} · " <>
      "stopped at its timeout: #{Map.get(row, :timeouts_stopped) || 0}"
  end

  @doc """
  The title of a per-pipeline row's Async full value: its split between
  steps that failed with `async_full` and steps skipped (`when_full`).
  """
  def pipeline_async_full_title(row) do
    "Async steps that found no slot free. Failed: #{row.async_refused} · " <>
      "skipped: #{row.async_skipped}"
  end

  # As `sync_pools_page/1`, for the Hosts table: the rows change on every
  # reload of the range, so the page is clamped to what there is and
  # republished through the plain-merge path.
  defp sync_summary_page(socket) do
    total_count =
      socket.assigns.host_summary
      |> filtered_pools(socket.assigns.summary_search)
      |> length()

    page =
      min(socket.assigns.summary_page, total_pages(total_count, socket.assigns.pools_per_page))

    send(
      self(),
      {:row_expansion,
       {:expansion_changed, %{@summary_page_param => if(page > 1, do: to_string(page), else: "")}}}
    )

    assign(socket, :summary_page, page)
  end

  # Clamps the page to the rows there are and publishes it. The rows are
  # node-local live state that changes on every 5s tick, so a page from the
  # URL, or one the user was on when pools closed, can point past the end;
  # the last page is shown rather than an empty table.
  #
  # The page goes through the parent's plain-merge `{:row_expansion, ...}`
  # handler rather than `{:url_params_changed, ...}`: it only patches when the
  # URL actually changes, and replaces the history entry, so a tick
  # republishing the same page costs nothing.
  defp sync_pools_page(socket) do
    total_count =
      socket.assigns.tenant_pools
      |> filtered_pools(socket.assigns.host_search)
      |> length()

    page = min(socket.assigns.pools_page, total_pages(total_count, socket.assigns.pools_per_page))

    send(
      self(),
      {:row_expansion,
       {:expansion_changed, %{@page_param => if(page > 1, do: to_string(page), else: "")}}}
    )

    assign(socket, :pools_page, page)
  end

  # ------------------------------------------------------------------
  # Per-section state (FR-016)
  #
  # `:data`    — something was measured in this window
  # `:zero`    — snapshots exist, every counter is genuinely zero
  # `:no_data` — nothing was recorded at all (no snapshots, no live samples)
  #
  # The old header badge keyed off a single "last broadcast that carried
  # data" timestamp, which is why "No data yet" rendered beside populated
  # cards. Each section now decides its own label from its own numbers.
  # ------------------------------------------------------------------

  @doc false
  def section_state(true, _snapshot_count), do: :data
  def section_state(false, snapshot_count) when snapshot_count > 0, do: :zero
  def section_state(false, _snapshot_count), do: :no_data

  @doc """
  Per-section emptiness, computed once per render from the two aggregate maps.
  """
  def section_states(perf, system) do
    perf_count = Map.get(perf, :snapshot_count, 0)
    system_count = Map.get(system, :snapshot_count, 0)

    %{
      traffic: section_state(num(perf, :total_requests) > 0, perf_count),
      pipelines:
        section_state(
          num(perf, :pipeline_exchanges) + num(perf, :pipeline_executions_written) > 0,
          perf_count
        ),
      speed:
        section_state(
          num(perf, :latency_samples) + num(perf, :checkout_samples) +
            num(perf, :h2_acquire_samples) + num(perf, :ssl_handshake_samples) +
            num(perf, :reverse_handshakes) + num(perf, :upstream_handshake_samples) > 0,
          perf_count
        ),
      front_doors:
        section_state(
          num(system, :secure_handshakes) + num(system, :secure_refusals) +
            num(system, :reverse_accepts) + num(system, :reverse_handshake_refusals) +
            num(system, :reverse_unattributed_refusals) + num(system, :admission_rejected) +
            num(system, :accept_worker_rejected) + num(system, :plaintext_refusals) +
            num(system, :client_cert_refusals) + num(perf, :front_door_refusals) +
            num(perf, :reverse_handshakes) + num(perf, :tenant_quota_rejections) > 0,
          perf_count + system_count
        ),
      outbound:
        section_state(
          num(perf, :h2_connections_opened) + num(perf, :h2_streams_opened) +
            num(perf, :h2_bridge_allowed) + num(perf, :h2_bridge_refused) +
            num(perf, :h2_connection_failures) + num(perf, :h2_streams_refused) +
            num(perf, :h2_send_queue_overflows) + num(perf, :checkout_full_count) +
            num(perf, :pool_drain_failures) > 0,
          perf_count
        ),
      websocket:
        section_state(
          num(perf, :ws_sessions_opened) + num(perf, :ws_sessions_closed) +
            num(perf, :ws_messages_c2u) + num(perf, :ws_messages_u2c) +
            num(perf, :ws_upgrade_failures) + num(perf, :ws_upgrade_samples) > 0,
          perf_count
        ),
      recording:
        section_state(
          num(system, :recording_errors) > 0 or max_depth(system) > 0 or
            db_signal?(system),
          system_count
        )
    }
  end

  # The database box lives in the recording section, so a pool SHEDDING
  # checkouts while the buffers happen to be empty would otherwise be badged
  # "no activity in this window" — the exact window worth looking at.
  #
  # Deliberately only the timeout counters: `db_queue_samples` counts every
  # query on both repos, so it is non-zero in any window that served anything
  # at all, and including it would mark this section active unconditionally
  # rather than when the pool is actually in trouble.
  defp db_signal?(system) do
    num(system, :db_main_queue_timeouts) > 0 or num(system, :db_traffic_queue_timeouts) > 0
  end

  defp max_depth(system) do
    system
    |> Map.get(:depth, %{})
    |> Enum.map(fn {_prefix, gauge} -> Map.get(gauge, :max) || 0 end)
    |> Enum.max(fn -> 0 end)
  end

  @doc """
  Reduces a per-buffer depth map (`%{prefix => %{min:, avg:, max:}}`) to one
  value per buffer: the deepest that buffer got in the interval.

  The chart draws a line per buffer rather than a folded min/avg/max triple.
  Folding hid the thing the graph exists to show — the min band sat at zero
  whenever any one buffer was idle, and averaging four unrelated queues
  diluted a single saturated one until it was invisible.
  """
  def peak_depth_by_buffer(depth) when is_map(depth) do
    Map.new(@recording_buffers, fn {prefix, _label} ->
      {prefix, get_in(depth, [prefix, :max]) || 0}
    end)
  end

  def peak_depth_by_buffer(_), do: Map.new(@recording_buffers, fn {p, _} -> {p, 0} end)

  # ------------------------------------------------------------------
  # Format helpers for templates
  # ------------------------------------------------------------------

  @doc "All refusals of the held-bytes budget's claims, by every reason."
  def held_refused(budget) do
    Map.get(budget, :timed_out, 0) + Map.get(budget, :line_full, 0) +
      Map.get(budget, :refused, 0)
  end

  @doc "The average and longest wait of the claims that waited: `avg 1.2 s, max 9.8 s`."
  def format_held_waits(budget) do
    case Map.get(budget, :waited, 0) do
      0 ->
        ""

      waited ->
        avg = div(Map.get(budget, :wait_ms_total, 0), waited)
        "avg #{format_wait_ms(avg)}, max #{format_wait_ms(Map.get(budget, :wait_ms_max, 0))}"
    end
  end

  @doc "The refusals by reason, when any: `3 timed out, 1 line full, 2 at once`."
  def format_held_refusals(budget) do
    [
      {Map.get(budget, :timed_out, 0), "timed out"},
      {Map.get(budget, :line_full, 0), "line full"},
      {Map.get(budget, :refused, 0), "at once"}
    ]
    |> Enum.reject(fn {count, _what} -> count == 0 end)
    |> Enum.map_join(", ", fn {count, what} -> "#{count} #{what}" end)
  end

  @doc """
  The held-bytes figure of the "Held for pipeline bodies" card: held / limit,
  or "off" when the limit is 0 (the budget is off and counts nothing).
  """
  def format_held_bytes(%{limit_bytes: 0}), do: "off"

  def format_held_bytes(%{held_bytes: held, limit_bytes: limit}),
    do: "#{format_bytes(held)} / #{format_bytes(limit)}"

  @doc "Label for a protocol chip in the Hosts table."
  def protocol_label(:http1), do: "HTTP/1.1"
  def protocol_label(:http2), do: "HTTP/2"
  def protocol_label(:websocket), do: "WebSocket"
  def protocol_label(:passthrough), do: "Passthrough"
  def protocol_label(:tls), do: "TLS"

  @doc """
  Which of the Hosts section's states to draw.

  `:no_tenant` comes first: the mount can carry no tenant (a user whose
  default tenant could not be loaded gets the installation-wide view), and
  then no read is started, so "still reading" would be a spinner that never
  stops. `:stale` is a table with a note: the previous rows are still true,
  the last read just failed.
  """
  def host_summary_state(nil, _rows, _loaded?, _failed?), do: :no_tenant
  def host_summary_state(_tenant, [], false, _failed?), do: :reading
  def host_summary_state(_tenant, [], true, true), do: :failed
  def host_summary_state(_tenant, [], true, false), do: :empty
  def host_summary_state(_tenant, _rows, _loaded?, true), do: :stale
  def host_summary_state(_tenant, _rows, _loaded?, false), do: :rows

  @doc "Filters, sorts and pages the Hosts rows for one render."
  def summary_page(rows, search, sort_field, sort_direction, page, per_page) do
    sorted =
      rows
      |> filtered_pools(search)
      |> sorted_pools(sort_field, sort_direction)

    total_count = length(sorted)

    %{
      rows: paginated_pools(sorted, page, per_page),
      total_count: total_count,
      total_pages: total_pages(total_count, per_page)
    }
  end

  @doc "A sampled percentage, or a dash when nothing was sampled."
  def format_percent(value) when is_number(value), do: "#{Float.round(value / 1, 1)} %"
  def format_percent(_), do: "-"

  @doc """
  Host load per core, to two decimals.

  Not `format_number/1`: that rounds to one decimal, and the difference
  between 0.41 and 0.44 per core is exactly the resolution this number is read
  at.
  """
  def format_load(value) when is_number(value), do: "#{Float.round(value / 1, 2)}"
  def format_load(_), do: "-"

  @doc """
  A reduction count in compact form: `1.2M`, `24.3k`.

  Rates run from millions to billions a second and costs in the tens of
  thousands per request, so the magnitude is the reading and the digits past
  the first three are noise.
  """
  def format_reductions(value) when is_number(value) do
    cond do
      value >= 1_000_000_000 -> "#{Float.round(value / 1_000_000_000, 1)}G"
      value >= 1_000_000 -> "#{Float.round(value / 1_000_000, 1)}M"
      value >= 1_000 -> "#{Float.round(value / 1_000, 1)}k"
      true -> "#{round(value)}"
    end
  end

  def format_reductions(_), do: "-"

  @doc "A count against the limit the runtime would refuse at."
  def format_against_limit(count, limit) when is_integer(count) and is_integer(limit),
    do: "#{format_number(count)} / #{format_number(limit)}"

  def format_against_limit(_, _), do: "-"

  @doc """
  Which limit the runtime memory ceiling came from.

  The distinction is load-bearing: inside a container the host's total RAM is
  not a ceiling this process can reach, and the Memory / Window graph shows
  exactly that host figure.
  """
  def ceiling_label(:container), do: "container limit"
  def ceiling_label(:host), do: "host total"
  def ceiling_label(_), do: nil

  @doc """
  Socket ports per open connection.

  Never a connection count: a TLS connection holds more than one port, so a
  healthy proxy reads above 1:1. The number to watch is the trend, not the
  value.
  """
  def format_ratio(ratio) when is_number(ratio), do: "#{Float.round(ratio / 1, 2)} : 1"
  def format_ratio(_), do: "-"

  def format_rps(rps) when is_number(rps) do
    cond do
      rps >= 1_000_000 -> "#{Float.round(rps / 1_000_000, 2)}M"
      rps >= 1_000 -> "#{Float.round(rps / 1_000, 1)}K"
      rps >= 1 -> "#{Float.round(rps / 1.0, 1)}"
      rps > 0 -> "#{Float.round(rps / 1.0, 2)}"
      true -> "0"
    end
  end

  def format_rps(_), do: "0"

  @doc "Reads an aggregate key, returning nil when the metric does not exist."
  def metric(map, key), do: Map.get(map, key)

  # ------------------------------------------------------------------
  # Reusable presentation pieces
  # ------------------------------------------------------------------

  attr :source, :atom, required: true, values: [:aggregated, :recorded, :live]

  attr :node, :string,
    default: nil,
    doc: """
    This node's name, always rendered in place of the anonymous "this
    instance". Behind a load balancer the operator does not choose which
    backend serves the page — a sticky cookie does, silently, and the answer
    differs per browser session — so a badge that only says "this instance"
    cannot be acted on. Falls back to the generic phrase when unknown.
    """

  attr :excluded, :boolean,
    default: false,
    doc: """
    True when the node filter names an instance other than this one, so a
    `:live` section is outside the filtered view. The badge then says so
    outright — the numbers are still live and still correct, they are simply
    about a different machine than the filter names.
    """

  @doc """
  Says where a section's numbers come from. Snapshot-backed sections span
  every instance sharing the database; live sections are this node only.
  """
  def source_badge(assigns) do
    ~H"""
    <span
      :if={@source == :aggregated}
      data-source="aggregated"
      title="Snapshot-backed. Saved every minute and shared by every instance using this database."
      class="alternera-pill alternera-pill-blue gap-1"
    >
      <.icon name="hero-circle-stack" class="w-3 h-3" /> aggregated
    </span>
    <span
      :if={@source == :recorded && !@excluded}
      data-source="recorded"
      title="Read from the recorded connection tables, shared by every instance using this database. A connection's bytes land when it closes; a WebSocket session's are refreshed every second."
      class="alternera-pill alternera-pill-indigo gap-1"
    >
      <.icon name="hero-globe-alt" class="w-3 h-3" /> recorded, all instances
    </span>
    <span
      :if={@source == :recorded && @excluded}
      data-source="recorded"
      data-recorded-excluded
      title="Read from the recorded connection tables. Rows carry the recorder's instance id, which need not be a node name, so the node filter does not apply to them."
      class="alternera-pill alternera-pill-amber gap-1"
    >
      <.icon name="hero-globe-alt" class="w-3 h-3" /> recorded, all instances — not filtered
    </span>
    <span
      :if={@source == :live && !@excluded}
      data-source="live"
      title="Point-in-time read from the instance serving this page. Other instances sharing this database are not included."
      class="alternera-pill alternera-pill-emerald gap-1"
    >
      <.icon name="hero-bolt" class="w-3 h-3" />
      {@node || "this instance"}, live
    </span>
    <span
      :if={@source == :live && @excluded}
      data-source="live"
      data-live-excluded
      title="Point-in-time read from the instance serving this page. It cannot be read for another node, so the node filter does not apply to it."
      class="alternera-pill alternera-pill-amber gap-1"
    >
      <.icon name="hero-bolt" class="w-3 h-3" />
      {@node || "this instance"}, live — not filtered
    </span>
    """
  end

  attr :excluded, :boolean, required: true

  @doc """
  One line under a `:live` section header, shown only while the node filter
  names a different instance, explaining why this section did not move with it.
  """
  def live_scope_note(assigns) do
    ~H"""
    <p
      :if={@excluded}
      data-live-scope-note
      class="-mt-2 mb-4 text-xs text-amber-700 dark:text-amber-300"
    >
      Live state can only be read on the instance serving this page.
    </p>
    """
  end

  @doc """
  Card chrome for a node-local live section.

  Under a foreign node filter the section is still live, still correct and
  still worth reading — it simply is not part of what the filter selected. Only
  the FRAME says so. The numbers keep full contrast on purpose: dimming them
  would assert "stale" or "degraded" about a reading that is neither, which is
  the same class of lie as showing them unlabelled.
  """
  def live_section_class(true),
    do: "alternera-card border-dashed border-amber-300 dark:border-amber-700"

  def live_section_class(_),
    do: "alternera-card"

  attr :state, :atom, required: true, values: [:data, :zero, :no_data]

  @doc "Section-level emptiness label. Renders nothing when data is present."
  def section_state_badge(assigns) do
    ~H"""
    <span
      :if={@state == :zero}
      class="text-xs text-gray-500 dark:text-gray-300"
      title="Snapshots exist for this window; every counter measured zero."
    >
      no activity in this window
    </span>
    <span :if={@state == :no_data} class="text-xs text-gray-500 dark:text-gray-300">
      No data yet
    </span>
    """
  end

  attr :message, :string, default: "Nothing has been recorded in this window yet."
  attr :waits, :boolean, default: false, doc: "what is recorded, while the database is away"

  @doc "Explicit no-data body, rendered INSTEAD of a grid of zeros."
  def section_empty(assigns) do
    ~H"""
    <div class="rounded-lg border border-dashed border-gray-300 dark:border-gray-600 py-6 text-center">
      <p class="text-sm text-gray-500 dark:text-gray-300">
        {if @waits, do: "These figures wait for the database.", else: @message}
      </p>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :tone, :string, default: "text-gray-900 dark:text-white"
  attr :hint, :string, default: nil

  def stat_tile(assigns) do
    ~H"""
    <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-4">
      <div class="text-sm font-medium text-gray-500 dark:text-gray-300">{@label}</div>
      <div class={["mt-1 text-2xl font-semibold", @tone]}>{@value}</div>
      <div :if={@hint} class="text-xs text-gray-600 dark:text-gray-300 mt-1">{@hint}</div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :tone, :string, default: "text-gray-900 dark:text-white"
  attr :divider, :boolean, default: false

  attr :scope, :atom,
    required: true,
    values: [:tenant, :installation],
    doc: """
    Which population this number describes: `:tenant` for a figure read off
    `PerformanceMetricSnapshot` (this tenant's, or the sum across tenants when
    no tenant is selected), `:installation` for one off `SystemMetricSnapshot`,
    which no tenant can ever claim.

    Required rather than defaulted on purpose. The Front Doors section mixes
    both, and scope used to live only in hand-written label prefixes and the
    section's prose — which then drifted twice behind the data. A row that
    cannot state its own scope should not render.
    """

  attr :mark_scope, :boolean,
    default: false,
    doc: """
    Render the scope as a visible chip. Set it on cards that MIX scopes, where
    a reader otherwise has to infer which population a row belongs to. Uniform
    cards leave it off — chipping every row there is noise, and the section
    heading already says what they are.
    """

  def stat_row(assigns) do
    ~H"""
    <div class={[
      "flex justify-between items-center gap-2 text-sm",
      @divider && "pt-2 border-t border-gray-200 dark:border-gray-600"
    ]}>
      <span class="text-gray-500 dark:text-gray-300 flex items-center gap-1.5 min-w-0">
        <span class="truncate">{@label}</span>
        <span
          :if={@mark_scope}
          data-scope={@scope}
          class={[
            "shrink-0 px-1 py-px rounded text-[10px] font-medium uppercase tracking-wide",
            scope_chip_class(@scope)
          ]}
        >
          {scope_chip_label(@scope)}
        </span>
      </span>
      <span class={["font-mono shrink-0", @tone]}>{@value}</span>
    </div>
    """
  end

  defp scope_chip_label(:tenant), do: "this tenant"
  defp scope_chip_label(:installation), do: "installation"

  defp scope_chip_class(:tenant),
    do: "alternera-pill-amber"

  defp scope_chip_class(:installation),
    do: "bg-gray-200 text-gray-600 dark:bg-gray-600 dark:text-gray-300"

  attr :title, :string, required: true
  attr :metrics, :map, required: true
  attr :prefix, :atom, required: true
  attr :percentiles, :list, default: [:p50, :p95, :p99]

  attr :samples_key, :atom,
    default: nil,
    doc:
      "Aggregate key holding this group's sample count. Defaults to `<prefix>_samples`; " <>
        "reverse handshakes carry theirs as `reverse_handshakes` because the count is also " <>
        "a front-door figure in its own right."

  @doc """
  A latency card. Percentiles the aggregate genuinely lacks (checkout has no
  p99, the handshake groups have neither p50 nor p99) render as "–" — they are
  never fabricated as 0, which is the defect this replaces.
  """
  def latency_card(assigns) do
    ~H"""
    <div>
      <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-300 mb-2">{@title}</h4>
      <div class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-3 space-y-2">
        <.stat_row
          scope={:tenant}
          label="Average"
          value={format_us(metric(@metrics, :"#{@prefix}_avg"), "–")}
        />
        <.stat_row
          :if={:p50 in @percentiles}
          scope={:tenant}
          label="P50"
          value={format_us(metric(@metrics, :"#{@prefix}_p50"), "–")}
        />
        <.stat_row
          :if={:p50 not in @percentiles}
          scope={:tenant}
          label="P50"
          value="–"
          tone="text-gray-600 dark:text-gray-300"
        />
        <.stat_row
          scope={:tenant}
          label="P95"
          value={format_us(metric(@metrics, :"#{@prefix}_p95"), "–")}
          tone="text-yellow-700 dark:text-yellow-400"
        />
        <.stat_row
          :if={:p99 in @percentiles}
          scope={:tenant}
          label="P99"
          value={format_us(metric(@metrics, :"#{@prefix}_p99"), "–")}
          tone="text-orange-700 dark:text-orange-300"
        />
        <.stat_row
          :if={:p99 not in @percentiles}
          scope={:tenant}
          label="P99"
          value="–"
          tone="text-gray-600 dark:text-gray-300"
        />
        <.stat_row
          scope={:tenant}
          label="Max"
          value={format_us(metric(@metrics, :"#{@prefix}_max"), "–")}
          tone="text-red-600 dark:text-red-300"
        />
        <.stat_row
          scope={:tenant}
          label="Samples"
          value={format_number(metric(@metrics, @samples_key || :"#{@prefix}_samples") || 0)}
          tone="text-gray-600 dark:text-gray-300"
          divider
        />
        <p class="text-xs text-gray-600 dark:text-gray-300">
          Worst minute P95: {format_us(metric(@metrics, :"#{@prefix}_p95_worst"), "–")}
        </p>
      </div>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :avg, :any, required: true
  attr :p95, :any, required: true
  attr :tooltip, :string, default: nil, doc: "Title attribute on the card's heading."

  attr :p95_worst, :any,
    default: :none,
    doc: "The worst minute's p95, shown under the rows as the latency cards show it."

  attr :unit, :atom,
    default: :us,
    values: [:us, :reductions],
    doc: "What the figures count: µs, or reductions (`Plugin.Provisional.Reductions`)."

  attr :outside_note, :string,
    default: nil,
    doc:
      "The `!` mark's title beside the heading when the counts leave work outside the BEAM out."

  attr :rest, :global

  def overhead_card(assigns) do
    ~H"""
    <div
      class="bg-gray-50 dark:bg-gray-700 border border-gray-200 dark:border-gray-700 rounded-lg p-3"
      {@rest}
    >
      <h4
        class="text-xs font-semibold text-gray-500 dark:text-gray-300 uppercase tracking-wider mb-2"
        title={@tooltip}
      >
        {@title}<OutsideMark.outside_mark
          :if={@outside_note}
          title={@outside_note}
          data-outside-tile
        />
      </h4>
      <div class="space-y-1">
        <.stat_row scope={:tenant} label="Avg" value={format_overhead(@avg, @unit)} />
        <.stat_row
          scope={:tenant}
          label="P95"
          value={format_overhead(@p95, @unit)}
          tone="text-yellow-700 dark:text-yellow-400"
        />
      </div>
      <p :if={@p95_worst != :none} class="mt-2 text-xs text-gray-600 dark:text-gray-300">
        Worst minute P95: {format_overhead(@p95_worst, @unit)}
      </p>
    </div>
    """
  end

  defp format_overhead(value, :us), do: format_us(value, "–")
  defp format_overhead(value, :reductions), do: format_reductions(value)

  @doc """
  The `!` mark's title for reductions that leave out `n` exchanges' work
  outside the BEAM (`pipeline_outside`, a pipeline row's `outside`), nil
  when there were none. `span` names the stretch the figure covers.
  """
  def outside_note(n, span \\ "in this range")

  def outside_note(n, span) when is_integer(n) and n > 0 do
    exchanges = if n == 1, do: "1 exchange", else: "#{n} exchanges"

    "Incomplete: on #{exchanges} #{span} the steps ran work outside the BEAM " <>
      "(WebAssembly steps, plugin hosts), which reductions do not count. " <>
      "Compare such steps on time, not reductions."
  end

  def outside_note(_n, _span), do: nil

  @doc """
  The share of the window's requests a pipeline applied to, as a tile hint,
  or nil when nothing was served.
  """
  def pipeline_share_hint(perf) do
    total = num(perf, :total_requests)

    if total > 0 do
      "#{format_percent(num(perf, :pipeline_exchanges) / total * 100)} of requests"
    end
  end

  # ------------------------------------------------------------------
  # Timeline
  # ------------------------------------------------------------------

  # The chart of a window or graph that was never read is not the one on screen.
  defp load_timeline_data(%{assigns: %{away?: true}} = socket) do
    if is_map_key(socket.assigns.timeline_cache, socket.assigns.timeline_graph),
      do: socket,
      else: assign(socket, timeline_has_data: false, timeline_total_count: 0)
  end

  defp load_timeline_data(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id && connected?(socket) do
      graph_type = socket.assigns.timeline_graph
      {from, to} = get_timeline_date_range(socket)
      # A pinned window ends in the past, so the current minute is not a point
      # in it — appending one would draw a bar outside the range that was asked
      # for. A frozen window is pinned for the same reason.
      selected_node = socket.assigns[:metrics_node]

      # The live point is always THIS node's state, so it has no place on a
      # chart narrowed to a different one. `live_excluded` is the SAME flag the
      # "this instance, live" sections hide behind, so the chart's last bar and
      # those cards can never disagree about whose node is on screen.
      skip_provisional? =
        socket.assigns[:paused_at] != nil or not live_window?(socket) or
          socket.assigns[:live_excluded]

      live = live_state(socket)

      socket
      |> assign(:timeline_loading, true)
      |> start_async(:load_timeline, fn ->
        case load_metric_snapshots(graph_type, tenant_id, from, to) do
          {:ok, snapshots} ->
            # `selected_node` was already validated against the window's node
            # list by `load_metrics/1`; the picker is page-wide, so the chart
            # is a consumer of that decision rather than a second authority on
            # it.
            rows = filter_by_node(snapshots, selected_node)

            buckets =
              format_snapshots_as_buckets(graph_type, rows) ++
                provisional_buckets(graph_type, tenant_id, skip_provisional?, live)

            {:ok, %{graph_type: graph_type, buckets: buckets, from: from, to: to}}

          {:error, reason} ->
            {:error, reason}
        end
      end)
    else
      socket
    end
  end

  # A window that follows the wall clock. A custom range is pinned where the
  # operator put it — by typing dates, or by dragging a zoom, which is the same
  # thing once `handle_timeline_zoom/3` has written the selection into the date
  # fields.
  defp live_window?(socket),
    do: socket.assigns.time_range != :custom and is_nil(socket.assigns[:time_anchor])

  # While paused the timeline ends at the pause anchor, so reopening the tab
  # redraws the same window instead of scrolling on to fresh snapshots.
  defp get_timeline_date_range(socket) do
    paused_at = socket.assigns[:paused_at]

    limit = socket.assigns.range_limit

    case RangeLimit.range(socket.assigns.time_range, limit) do
      :custom ->
        :custom
        |> DatetimeHelpers.calculate_date_range(
          socket.assigns.date_from,
          socket.assigns.date_to,
          socket.assigns.timezone
        )
        |> RangeLimit.window(:custom, limit, socket.assigns.timezone, paused_at)
        |> case do
          {%DateTime{} = from, %DateTime{} = to} ->
            FrozenWindow.cap_range({from, to}, paused_at)

          _ ->
            FrozenWindow.relative_range(60, paused_at)
        end

      # Minutes, Today and the other periods, and a window the range's ‹ ›
      # stepped back to — see `DatetimeHelpers.window/7`.
      range ->
        DatetimeHelpers.window(
          range,
          nil,
          nil,
          socket.assigns.timezone,
          paused_at,
          socket.assigns.time_range_minutes,
          socket.assigns[:time_anchor]
        )
    end
  end

  # The node-scoped series are installation-global: they live in the system
  # table, not in the tenant's rows.
  defp load_metric_snapshots(graph_type, _tenant_id, from, to)
       when graph_type in @system_timeline_graphs do
    {:ok,
     SystemMetricSnapshot.in_range!(%{from_time: from, to_time: to}, actor: SystemActor.new())}
  rescue
    e -> {:error, e}
  end

  defp load_metric_snapshots(_graph_type, tenant_id, from, to) do
    snapshots =
      PerformanceMetricSnapshot.for_tenant_in_range!(
        %{tenant_id: tenant_id, from_time: from, to_time: to},
        actor: SystemActor.new(),
        tenant: tenant_id
      )

    {:ok, snapshots}
  rescue
    e -> {:error, e}
  end

  # The current minute has not been flushed yet, so a chart built only from
  # rows always trails the tiles by up to a minute. Append it as a marked
  # provisional bucket instead — unless the window is pinned (paused, or a
  # custom range), where the current minute is simply not part of the view.
  defp provisional_buckets(_graph_type, _tenant_id, true, _live), do: []

  # The state-backed series read the same live values the 5s tick pushes, so
  # the full load and the tick agree on the current minute.
  defp provisional_buckets(graph_type, _tenant_id, false, live)
       when graph_type in @live_state_graphs do
    case live_bucket(graph_type, live) do
      nil -> []
      bucket -> [bucket]
    end
  end

  defp provisional_buckets(graph_type, tenant_id, false, _live) do
    # `from: now` puts the lower id bound past every flushed row, so this
    # returns the in-memory window alone.
    case PerformanceMetrics.get_metrics_for_tenant(tenant_id, from: DateTime.utc_now()) do
      %{snapshot_count: count} = live when count > 0 ->
        if lacks_samples_for?(graph_type, live) do
          []
        else
          graph_type
          |> format_snapshots_as_buckets([Map.put(live, :snapshot_at, current_minute())])
          |> Enum.map(&Map.put(&1, :provisional, true))
        end

      _ ->
        []
    end
  rescue
    e ->
      Logger.error("[MetricsTab] Failed to build provisional timeline bucket: #{inspect(e)}")
      []
  end

  defp current_minute do
    now = DateTime.utc_now()
    %{now | second: 0, microsecond: {0, 0}}
  end

  defp provisional_at(bucket) do
    bucket
    |> Map.put(:t, DateTime.to_iso8601(current_minute()))
    |> Map.put(:provisional, true)
  end

  defp gauge_peak(gauges, key) do
    case Map.get(gauges, key) do
      %{max: max} -> max
      _ -> 0
    end
  end

  # The live values the state-backed series plot for the current minute. Shaped
  # like the 5s broadcast payload so the tick and a full load build the
  # provisional point through the same clauses.
  defp live_state(socket) do
    %{
      system: socket.assigns[:system_live],
      stream_budget: socket.assigns[:stream_budget],
      memory_pressure: socket.assigns[:memory_pressure],
      instance_health: socket.assigns[:instance_health],
      summary: pool_summary(socket.assigns[:tenant_pools])
    }
  end

  defp pool_summary(pools) when is_list(pools) do
    %{
      total_http1_pools: Enum.sum(Enum.map(pools, &num(&1, :http1_count))),
      total_http1_registered: Enum.sum(Enum.map(pools, &num(&1, :http1_registered))),
      total_http2_pools: Enum.sum(Enum.map(pools, &num(&1, :http2_count))),
      total_http2_registered: Enum.sum(Enum.map(pools, &num(&1, :http2_registered)))
    }
  end

  defp pool_summary(_pools), do: nil

  # The 5s live broadcast doubles as the timeline's tick: the payload already
  # carries this node's current window aggregated in snapshot-row shape
  # (`perf_metrics`) and the installation depth gauges (`system.depth`), so
  # the current minute's provisional point can be re-pushed on every broadcast
  # with no database or aggregator round trip. The hook replaces the point in
  # place, and the flushed row later supersedes it via `new_snapshot`.
  #
  # Skipped while a full load is in flight (the load appends its own
  # provisional bucket) and while collapsed (the hook is out of the DOM, so
  # the event would be dropped; expanding reloads instead).
  defp push_provisional_bucket(socket, stats) do
    # `live_excluded` belongs here as much as in the full-load path: the 5s tick
    # carries THIS node's readings, and appending them to a chart the operator
    # has narrowed to another node would draw one machine's numbers as if they
    # were another's. Both paths read the same flag so they cannot disagree.
    if socket.assigns[:paused_at] != nil or socket.assigns.timeline_loading or
         socket.assigns.timeline_collapsed or socket.assigns[:live_excluded] or
         not live_window?(socket) do
      socket
    else
      graph_type = socket.assigns.timeline_graph

      case live_bucket(graph_type, stats) do
        nil ->
          socket

        bucket ->
          socket
          |> assign(:timeline_has_data, true)
          |> push_event("timeline:append", %{graph_type: graph_type, bucket: bucket})
      end
    end
  end

  defp live_bucket("recording_depth", %{system: %{depth: depth}}) when is_map(depth) do
    depth
    |> peak_depth_by_buffer()
    |> provisional_at()
  end

  defp live_bucket("recording_depth", _stats), do: nil

  defp live_bucket("queue_pressure", %{system: %{queues: queues}}) when is_map(queues) do
    %{
      inbound: gauge_peak(queues, :inbound),
      outbound_http1: gauge_peak(queues, :outbound_http1),
      outbound_http2_streams: gauge_peak(queues, :outbound_http2_streams),
      db_main: gauge_peak(queues, :db_main),
      db_traffic: gauge_peak(queues, :db_traffic)
    }
    |> provisional_at()
  end

  defp live_bucket("queue_pressure", _stats), do: nil

  defp live_bucket("pools", %{summary: summary}) when is_map(summary) do
    %{
      http1_live: Map.get(summary, :total_http1_pools, 0),
      http1_registered: Map.get(summary, :total_http1_registered, 0),
      http2_live: Map.get(summary, :total_http2_pools, 0),
      http2_registered: Map.get(summary, :total_http2_registered, 0)
    }
    |> provisional_at()
  end

  defp live_bucket("pools", _stats), do: nil

  defp live_bucket("stream_budget", %{stream_budget: budget}) when is_map(budget) do
    %{
      active: Map.get(budget, :active_streams, 0),
      budget: Map.get(budget, :budget),
      initial: Map.get(budget, :initial, 0)
    }
    |> provisional_at()
  end

  defp live_bucket("stream_budget", _stats), do: nil

  # `{0, 0}` is MemoryPressure's pre-first-poll sentinel — plotting it would
  # draw a node that has run out of memory.
  defp live_bucket("memory_window", %{memory_pressure: %{available_bytes: 0, total_bytes: 0}}),
    do: nil

  defp live_bucket("memory_window", %{memory_pressure: memory}) when is_map(memory) do
    %{
      memory_available: Map.get(memory, :available_bytes),
      h2_window: Map.get(memory, :window_bytes)
    }
    |> provisional_at()
  end

  defp live_bucket("memory_window", _stats), do: nil

  # The current minute's point is the budget now; its refusals are the
  # flush's to count, so none is drawn until the minute is written.
  defp live_bucket("held_memory", %{held_bytes_budget: %{limit_bytes: limit} = budget})
       when is_integer(limit) and limit > 0 do
    %{
      held: Map.get(budget, :held_bytes, 0),
      limit: limit,
      waiting: Map.get(budget, :waiting, 0),
      refused: nil
    }
    |> provisional_at()
  end

  defp live_bucket("held_memory", _stats), do: nil

  # No sample yet, or the scheduler counters have nothing to say — either way
  # there is no current-minute point to draw. A zero would be a claim.
  defp live_bucket("cpu", %{instance_health: %{cpu: %{available: false}}}), do: nil

  defp live_bucket("cpu", %{instance_health: %{cpu: cpu}}) when is_map(cpu) do
    %{
      normal: Map.get(cpu, :normal),
      dirty_cpu: Map.get(cpu, :dirty_cpu),
      dirty_io: Map.get(cpu, :dirty_io),
      load_per_core: Map.get(cpu, :load_per_core)
    }
    |> provisional_at()
  end

  defp live_bucket("cpu", _stats), do: nil

  # nil while collection is off: the window counts nothing, and a 0 rate
  # would draw an idle node.
  defp live_bucket("reductions", %{instance_health: %{reductions: reductions}})
       when is_map(reductions) do
    %{
      per_second: Map.get(reductions, :per_second),
      per_request: Map.get(reductions, :per_request)
    }
    |> provisional_at()
  end

  defp live_bucket("reductions", _stats), do: nil

  defp live_bucket("beam_memory", %{instance_health: %{memory: memory}}) when is_map(memory) do
    %{
      total: Map.get(memory, :total),
      processes: Map.get(memory, :processes),
      binary: Map.get(memory, :binary),
      ets: Map.get(memory, :ets)
    }
    |> provisional_at()
  end

  defp live_bucket("beam_memory", _stats), do: nil

  defp live_bucket("ports_processes", %{instance_health: %{ports: ports, processes: processes}})
       when is_map(ports) and is_map(processes) do
    %{
      ports: Map.get(ports, :count),
      sockets: Map.get(ports, :sockets),
      processes: Map.get(processes, :count)
    }
    |> provisional_at()
  end

  defp live_bucket("ports_processes", _stats), do: nil

  defp live_bucket(graph_type, %{perf_metrics: perf}) when is_map(perf) do
    if lacks_samples_for?(graph_type, perf) do
      nil
    else
      case format_snapshots_as_buckets(graph_type, [
             Map.put(perf, :snapshot_at, current_minute())
           ]) do
        [bucket] -> Map.put(bucket, :provisional, true)
        _ -> nil
      end
    end
  end

  # `:no_update` (no samples this minute): leave the last provisional value
  # standing — the flush will settle the bucket either way.
  defp live_bucket(_graph_type, _stats), do: nil

  # The value-shaped series gap with null, never 0 — "0µs latency" from a
  # minute with no samples is the lie this tab was rebuilt to stop telling.
  # A window can be structurally non-empty (WS frames, pool events) while
  # having no samples for the selected graph; skip the push and let the
  # flush settle the bucket.
  defp lacks_samples_for?("response_time", perf), do: num(perf, :latency_samples) == 0

  defp lacks_samples_for?("ssl_handshake", perf) do
    num(perf, :ssl_handshake_samples) + num(perf, :upstream_handshake_samples) == 0
  end

  defp lacks_samples_for?("proxy_overhead", perf), do: num(perf, :total_requests) == 0
  defp lacks_samples_for?("pipeline_cost", perf), do: num(perf, :pipeline_exchanges) == 0

  defp lacks_samples_for?(_graph_type, _perf), do: false

  @doc """
  Shapes snapshot rows into timeline buckets for one series (data-model §5).

  `requests_per_sec`, `response_time`, `proxy_overhead`, `pipeline_cost`, `errors_refusals`,
  `websocket_throughput` and `ssl_handshake` read `PerformanceMetricSnapshot`
  rows; `recording_depth` reads `SystemMetricSnapshot` rows. Durations stay in
  microseconds — the chart formats them.
  """
  def format_snapshots_as_buckets("requests_per_sec", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      %{
        t: DateTime.to_iso8601(at),
        avg: rate_across_nodes(rows, &num(&1, :total_requests)),
        # Summed, like the rate: each node's busiest second, so the total
        # bounds the cluster's busiest second from above and never sits under
        # the minute's average the way the largest single node's peak can.
        peak: sum_across_nodes(rows, :max_requests_per_second)
      }
    end)
  end

  # The tenant series below fold a minute's node rows with
  # `PerformanceMetrics.merge_node_rows/1`: counts summed, averages weighted by
  # their sample counts, percentiles and maxima the worst node's.
  def format_snapshots_as_buckets("response_time", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      merged = PerformanceMetrics.merge_node_rows(rows)

      %{
        t: DateTime.to_iso8601(at),
        avg: measured(merged, :latency_avg, :latency_samples),
        p95: measured(merged, :latency_p95, :latency_samples),
        max: measured(merged, :latency_max, :latency_samples)
      }
    end)
  end

  # The overhead columns carry no sample count of their own, so the minute's
  # request count is the gate: no requests, nothing was timed.
  def format_snapshots_as_buckets("proxy_overhead", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      merged = PerformanceMetrics.merge_node_rows(rows)

      %{
        t: DateTime.to_iso8601(at),
        auth: measured(merged, :overhead_auth_avg, :total_requests),
        pipelines: measured(merged, :overhead_routing_avg, :total_requests),
        tests: measured(merged, :overhead_test_matching_avg, :total_requests),
        auth_p95: measured(merged, :overhead_auth_p95, :total_requests),
        pipelines_p95: measured(merged, :overhead_routing_p95, :total_requests),
        tests_p95: measured(merged, :overhead_test_matching_p95, :total_requests)
      }
    end)
  end

  # Gated on the exchanges a pipeline applied to: a minute with none timed
  # nothing, and its 0.0 columns must draw a gap, not a 0µs floor.
  def format_snapshots_as_buckets("pipeline_cost", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      merged = PerformanceMetrics.merge_node_rows(rows)

      %{
        t: DateTime.to_iso8601(at),
        match: measured(merged, :pipeline_match_avg, :pipeline_exchanges),
        request: measured(merged, :pipeline_request_avg, :pipeline_exchanges),
        response: measured(merged, :pipeline_response_avg, :pipeline_exchanges),
        outbound: measured(merged, :pipeline_outbound_avg, :pipeline_exchanges),
        match_p95: measured(merged, :pipeline_match_p95, :pipeline_exchanges),
        request_p95: measured(merged, :pipeline_request_p95, :pipeline_exchanges),
        response_p95: measured(merged, :pipeline_response_p95, :pipeline_exchanges),
        outbound_p95: measured(merged, :pipeline_outbound_p95, :pipeline_exchanges)
      }
    end)
  end

  def format_snapshots_as_buckets("errors_refusals", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      %{
        t: DateTime.to_iso8601(at),
        errors_5xx: sum_across_nodes(rows, :responses_5xx),
        refusals: sum_across_nodes(rows, :front_door_refusals)
      }
    end)
  end

  def format_snapshots_as_buckets("websocket_throughput", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      %{
        t: DateTime.to_iso8601(at),
        messages_per_sec:
          rate_across_nodes(rows, &(num(&1, :ws_messages_c2u) + num(&1, :ws_messages_u2c))),
        bytes_per_sec: rate_across_nodes(rows, &(num(&1, :ws_bytes_c2u) + num(&1, :ws_bytes_u2c)))
      }
    end)
  end

  def format_snapshots_as_buckets("ssl_handshake", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      merged = PerformanceMetrics.merge_node_rows(rows)

      # The two legs are metered independently: a minute can terminate client
      # TLS without dialing anyone, and an upstream 0µs there reads as an
      # impossibly fast handshake rather than as no handshake at all.
      %{
        t: DateTime.to_iso8601(at),
        avg: measured(merged, :ssl_handshake_avg, :ssl_handshake_samples),
        p95: measured(merged, :ssl_handshake_p95, :ssl_handshake_samples),
        upstream_avg: measured(merged, :upstream_handshake_avg, :upstream_handshake_samples),
        upstream_p95: measured(merged, :upstream_handshake_p95, :upstream_handshake_samples)
      }
    end)
  end

  def format_snapshots_as_buckets("recording_depth", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      @recording_buffers
      |> Map.new(fn {prefix, _label} ->
        {prefix, sum_across_nodes(rows, :"#{prefix}_depth_max")}
      end)
      |> Map.put(:t, DateTime.to_iso8601(at))
    end)
  end

  def format_snapshots_as_buckets("queue_pressure", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # The peak, not the average: a backlog that cleared inside the minute is
      # still the backlog that made requests wait. Across nodes it sums —
      # work waiting on one node is work waiting.
      %{
        t: DateTime.to_iso8601(at),
        inbound: sum_across_nodes(rows, :inbound_queue_max),
        outbound_http1: sum_across_nodes(rows, :outbound_http1_queue_max),
        outbound_http2_streams: sum_across_nodes(rows, :outbound_http2_streams_max),
        db_main: sum_across_nodes(rows, :db_main_pool_queue_max),
        db_traffic: sum_across_nodes(rows, :db_traffic_pool_queue_max)
      }
    end)
  end

  def format_snapshots_as_buckets("memory_window", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # Both columns are nil when the interval had no samples, and both are
      # plotted straight through: 0 would claim the machine ran out of RAM and
      # the window collapsed.
      #
      # Across nodes this takes the MINIMUM, never a sum: free RAM does not add
      # up across machines — the total is true of no node — and the node
      # closest to its limit is the one worth seeing.
      %{
        t: DateTime.to_iso8601(at),
        memory_available: min_across_nodes(rows, :memory_available_min),
        h2_window: min_across_nodes(rows, :h2_window_bytes_min)
      }
    end)
  end

  def format_snapshots_as_buckets("held_memory", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # One budget per node, so the installation's is the nodes' added
      # together: each node's peak (and lowest limit) in the minute first,
      # since a node that flushed more than once in it (a reset) has more
      # than one row, then their sum. The counts are deltas and add up as
      # they are. A minute no node sampled (budget off) is a gap, not 0.
      sampled = Enum.reject(rows, &is_nil(Map.get(&1, :held_memory_held_max)))

      %{
        t: DateTime.to_iso8601(at),
        held: if(sampled != [], do: sum_node_peaks(sampled, :held_memory_held_max, &max/2)),
        limit: if(sampled != [], do: sum_node_peaks(sampled, :held_memory_limit_min, &min/2)),
        waiting: sum_node_peaks(rows, :held_memory_waiting_max, &max/2),
        refused:
          sum_across_nodes(rows, :held_memory_timed_out) +
            sum_across_nodes(rows, :held_memory_line_full) +
            sum_across_nodes(rows, :held_memory_refused)
      }
    end)
  end

  def format_snapshots_as_buckets("cpu", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # The AVERAGE over the minute, not the peak. Utilisation is a rate, and
      # its level over a minute is the mean — the peak is whichever single
      # 500ms sample happened to catch a burst, which on an otherwise idle node
      # draws a 35 % spike across a minute that actually ran at 0.3 %. (Queue
      # depth is the opposite case and takes the peak: a backlog that cleared
      # inside the minute still made requests wait.)
      #
      # Across nodes this takes the MAXIMUM, never a sum: a percentage does not
      # add up — two nodes at 60 % are not a cluster at 120 % — and the busiest
      # node is the one about to run out of headroom. nil stays nil: a minute
      # with fewer than two samples has no delta to report, and 0 % would draw
      # an idle node over exactly the window nobody measured.
      %{
        t: DateTime.to_iso8601(at),
        normal: max_across_nodes(rows, :cpu_normal_avg),
        dirty_cpu: max_across_nodes(rows, :cpu_dirty_cpu_avg),
        dirty_io: max_across_nodes(rows, :cpu_dirty_io_avg),
        load_per_core: max_across_nodes(rows, :load_per_core_avg)
      }
    end)
  end

  def format_snapshots_as_buckets("reductions", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      reductions = sum_across_nodes(rows, :reductions)
      requests = sum_across_nodes(rows, :requests)

      # Work SUMS across nodes, unlike a CPU percentage: two nodes running a
      # million reductions a second each are a cluster running two million.
      # Per request divides the sums, never averages the nodes' ratios — an
      # idle node's ratio is its background work over a handful of requests,
      # and would weigh as much as the node carrying the traffic.
      #
      # A minute whose rows all read 0 reductions was not measured: the rows
      # predate the columns, which default to 0. A running node always does
      # some work, so 0 here is never a reading, and drawing it would claim
      # an idle cluster.
      if reductions == 0 do
        %{t: DateTime.to_iso8601(at), per_second: nil, per_request: nil}
      else
        %{
          t: DateTime.to_iso8601(at),
          per_second: round(rate_across_nodes(rows, &num(&1, :reductions))),
          per_request:
            if(requests >= PerformanceMetrics.reductions_min_requests(),
              do: round(reductions / requests)
            )
        }
      end
    end)
  end

  def format_snapshots_as_buckets("beam_memory", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # Memory sums across nodes: this is the runtime's own footprint, and two
      # instances really do hold both.
      #
      # The CEILING is deliberately not plotted, for the same reason the port
      # and process limits are not: a 32 GB host ceiling against a 344 MB heap
      # owns the axis and flattens every line that moves. It is recorded per
      # minute and rendered on the Instance Health card, where the comparison
      # is a single reading against a single limit.
      %{
        t: DateTime.to_iso8601(at),
        total: sum_across_nodes(rows, :beam_memory_total_max),
        processes: sum_across_nodes(rows, :beam_memory_processes_max),
        binary: sum_across_nodes(rows, :beam_memory_binary_max),
        ets: sum_across_nodes(rows, :beam_memory_ets_max)
      }
    end)
  end

  def format_snapshots_as_buckets("ports_processes", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      # Counts sum across nodes: a port open on one node is a port open.
      #
      # The LIMITS are deliberately not plotted. They are constants six orders
      # of magnitude above the counts — a process limit of ~1M against ~900 live
      # processes — so on a shared axis they flatten every line that actually
      # moves to zero, which is the one thing this graph exists to show. The
      # limits live on the live tile, where each count is rendered against its
      # own ceiling and headroom needs no arithmetic.
      %{
        t: DateTime.to_iso8601(at),
        ports: sum_across_nodes(rows, :port_count_max),
        sockets: sum_across_nodes(rows, :socket_ports_max),
        processes: sum_across_nodes(rows, :process_count_max)
      }
    end)
  end

  def format_snapshots_as_buckets("pools", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      %{
        t: DateTime.to_iso8601(at),
        http1_live: sum_across_nodes(rows, :pool_http1_live_avg),
        http1_registered: sum_across_nodes(rows, :pool_http1_registered_max),
        http2_live: sum_across_nodes(rows, :pool_http2_live_avg),
        http2_registered: sum_across_nodes(rows, :pool_http2_registered_max)
      }
    end)
  end

  def format_snapshots_as_buckets("stream_budget", snapshots) do
    snapshots
    |> group_by_minute()
    |> Enum.map(fn {at, rows} ->
      %{
        t: DateTime.to_iso8601(at),
        active: sum_across_nodes(rows, :stream_budget_active_max),
        # The most constrained node is the story — averaging would hide one
        # node backing off hard while the others idled.
        budget: min_across_nodes(rows, :stream_budget_min),
        initial: Enum.reduce(rows, 0, &max(num(&1, :stream_budget_initial), &2))
      }
    end)
  end

  def format_snapshots_as_buckets(graph_type, _snapshots) do
    message = "[MetricsTab] unknown timeline graph type: #{inspect(graph_type)}"

    if @raise_on_unknown_graph do
      raise ArgumentError, message
    else
      Logger.error(message)
      []
    end
  end

  # Every node writes its own row for the same minute, so a series has to fold
  # them into one point. Two points stacked on one minute draw a sawtooth that
  # never happened — and the chart keeps one of them, which is one node's
  # numbers standing in for the cluster's.
  #
  # The key is the MINUTE, not the stamp: `snapshot_at` is each node's own
  # interval start, so two nodes' rows for one minute differ by the seconds
  # between their flush timers and never compare equal. The chart floors every
  # timestamp to its bucket the same way.
  defp group_by_minute(snapshots) do
    snapshots
    |> Enum.group_by(&minute_of(Map.fetch!(&1, :snapshot_at)))
    |> Enum.sort_by(fn {at, _rows} -> at end, DateTime)
  end

  # The precision is kept so a floored usec stamp prints as one.
  defp minute_of(%DateTime{microsecond: {_, precision}} = at),
    do: %{at | second: 0, microsecond: {0, precision}}

  # By compare, not `==`: two stamps of one instant can differ in precision.
  defp in_minute?(row, minute),
    do: DateTime.compare(minute_of(Map.fetch!(row, :snapshot_at)), minute) == :eq

  defp sum_across_nodes(rows, field), do: Enum.reduce(rows, 0, &(num(&1, field) + &2))

  # Each node's rows folded with `pick` (its peak, or its low-water mark),
  # then the nodes added together.
  defp sum_node_peaks(rows, field, pick) do
    rows
    |> Enum.group_by(&Map.get(&1, :node))
    |> Enum.map(fn {_node, node_rows} ->
      node_rows |> Enum.map(&num(&1, field)) |> Enum.reduce(pick)
    end)
    |> Enum.sum()
  end

  # nil is "this node did not measure it", not zero — one silent node must not
  # drag the cluster's low-water mark down to nothing.
  defp min_across_nodes(rows, field) do
    rows
    |> Enum.map(&Map.get(&1, field))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      values -> Enum.min(values)
    end
  end

  # The twin of `min_across_nodes/2` for series where the busiest node is the
  # story rather than the most constrained one.
  defp max_across_nodes(rows, field) do
    rows
    |> Enum.map(&Map.get(&1, field))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      values -> Enum.max(values)
    end
  end

  defp interval_seconds(snapshot) do
    case Map.get(snapshot, :interval_seconds) do
      seconds when is_number(seconds) and seconds > 0 -> seconds
      _ -> 60
    end
  end

  # Each row's count over its own interval, then summed: the nodes' intervals
  # differ, so a summed count over one of them would misstate the other.
  defp rate_across_nodes(rows, count) do
    rows
    |> Enum.reduce(0.0, fn row, acc -> acc + count.(row) / interval_seconds(row) end)
    |> Float.round(2)
  end

  # Live append of a freshly flushed minute, merged across nodes.
  #
  # The broadcast is THIS node's row alone: the stream buffer is node-local,
  # and every node flushes the minute on its own timer. Appending the payload
  # as-is drew one node's numbers over a minute the others also served, and
  # the chart keeps the last bucket per minute, so whichever arrived last won.
  # The payload also omits the sample counts the timing series gate on. So
  # the minute is re-read from the table, where every node that has flushed
  # it so far has a row, and sent merged; the chart replaces its point for the
  # minute with it.
  #
  # The minute before is re-read too. A node whose timer runs later than this
  # one writes its row for that minute after this node's broadcast went out,
  # and this node's next flush is the first time anything here hears of it.
  # A minute after this one is not sent: only some nodes can have flushed it,
  # and a partial bucket there would replace the provisional point.
  defp start_flushed_append(%{assigns: %{tenant_id: nil}} = socket, _graph_type, _data),
    do: socket

  defp start_flushed_append(socket, graph_type, snapshot_data) do
    tenant_id = socket.assigns.tenant_id
    selected_node = socket.assigns[:metrics_node]
    # The payload is this node's row; it stands in for the minute only when
    # the table has nothing for it (an idle tenant's zero broadcast writes no
    # row) and the chart is not narrowed to another node.
    payload_fallback = if socket.assigns[:live_excluded], do: [], else: [snapshot_data]
    minute = minute_of(Map.fetch!(snapshot_data, :snapshot_at))
    previous = DateTime.add(minute, -60, :second)

    start_async(socket, :flushed_append, fn ->
      # Row ids carry the WRITE instant, and a minute's rows are written after
      # it ends, so the lower bound alone is enough; no upper bound keeps a
      # row written a moment ago in reach.
      case load_metric_snapshots(graph_type, tenant_id, previous, nil) do
        {:ok, snapshots} ->
          rows = filter_by_node(snapshots, selected_node)
          previous_rows = Enum.filter(rows, &in_minute?(&1, previous))

          minute_rows =
            case Enum.filter(rows, &in_minute?(&1, minute)) do
              [] -> payload_fallback
              found -> found
            end

          {:ok,
           %{
             graph_type: graph_type,
             buckets: format_snapshots_as_buckets(graph_type, previous_rows ++ minute_rows)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  defp cache_timeline_data(socket, graph_type, data) do
    cache_entry = %{
      buckets: data.buckets,
      resolution: :minutes,
      bucket_duration_seconds: 60,
      from: data.from,
      to: data.to,
      total_count: data.total_count
    }

    updated_cache = Map.put(socket.assigns.timeline_cache, graph_type, cache_entry)
    assign(socket, :timeline_cache, updated_cache)
  end

  defp push_cached_timeline_data(socket, graph_type, cached) do
    socket =
      push_event(socket, "timeline:init", %{
        graph_type: graph_type,
        resolution: "minutes",
        bucket_duration_seconds: 60,
        from: DateTime.to_iso8601(cached.from),
        to: DateTime.to_iso8601(cached.to),
        live: true,
        paused: socket.assigns[:paused_at] != nil,
        theme: "light"
      })

    push_event(socket, "timeline:data", %{
      graph_type: graph_type,
      buckets: cached.buckets,
      mode: "replace",
      has_more: false,
      total_count: cached.total_count
    })
  end

  defp notify_parent(msg), do: send(self(), {:metrics_tab, msg})

  defp initial_memory_pressure do
    {available, total} = MemoryPressure.read_system_memory()
    window_bytes = FlowControlConfig.effective_window_bytes()
    %{window_bytes: window_bytes, available_bytes: available, total_bytes: total}
  end

  defp initial_stream_budget do
    initial = StreamBudget.initial_budget()
    stats = StreamBudget.stats()
    total_active = Enum.reduce(stats, 0, fn %{active: a}, acc -> acc + a end)

    current_budget =
      case stats do
        [] -> initial
        tenants -> Enum.min_by(tenants, & &1.budget) |> Map.get(:budget)
      end

    %{
      active_streams: total_active,
      budget: current_budget,
      initial: initial,
      tenant_count: length(stats),
      reclaimed: StreamBudget.total_reclaimed()
    }
  end
end
