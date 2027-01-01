/**
 * TimelineChart Hook
 *
 * Renders an interactive timeline chart using ApexCharts.
 * Supports:
 * - Multiple graph types (requests, status_codes, response_time, body_size,
 *   and for the WebSocket Messages search type: messages, bytes; for the SSL
 *   Errors search type: errors, error_directions; for the WebSocket Sessions
 *   search type: sessions, transfer_bytes; for the two connection search
 *   types: connections, transfer_bytes)
 * - Progressive data loading
 * - Click-and-drag zoom selection (ApexCharts built-in)
 * - Dark/light theme switching
 */
import ApexCharts from "apexcharts";
import { formatMicroseconds } from "../duration";

const TimelineChart = {
  chart: null,
  config: null,
  rawData: {},   // accumulated raw {x, y} points keyed by series index
  graphType: "requests",
  provisionalTimestamps: null,  // bucket starts that are not yet flushed to the DB
  windowSpanMs: 0,   // configured width of the view, held constant as it slides
  live: false,       // window follows the wall clock (metrics tab), vs. a fixed
                     // historical range (search) that must never scroll
  paused: false,     // frozen window: the tick must not scroll past the anchor
  tickTimer: null,

  // How often the window is checked for a bucket rollover. The check is a
  // comparison; a redraw only happens when the wall clock actually crosses
  // into a new bucket.
  TICK_INTERVAL_MS: 1000,

  // Padding the whole window is what keeps the geometry stable, but a very
  // wide window at a fine resolution would emit tens of thousands of points.
  // Past this many buckets we fall back to padding the data's own extent.
  MAX_WINDOW_BUCKETS: 2000,

  // Colour schemes.
  //
  // The line palette is the Okabe–Ito set, which is built to stay separable
  // under the common colour-vision deficiencies. Where a pair of series belong
  // together (client vs upstream, avg vs max) the pairing is carried by hue and
  // the member by lightness.
  //
  // Bar charts keep their conventional colours: the bars are stacked and
  // positioned, so they are not read by hue alone.
  OKABE_ITO: {
    blue: "#0072B2",
    sky: "#56B4E9",
    orange: "#E69F00",
    vermillion: "#D55E00",
    green: "#009E73",
    mauve: "#CC79A7"
  },

  colors: {
    requests: ["#3B82F6"],  // Blue (bar)
    requests_per_sec: ["#0072B2", "#E69F00"],  // Blue (avg), Orange (peak)
    // Bar, stacked: conventional status colours, read by position not hue.
    status_codes: ["#10B981", "#3B82F6", "#F59E0B", "#EF4444"],  // 2xx, 3xx, 4xx, 5xx
    response_time: ["#0072B2", "#E69F00", "#D55E00"],  // Blue (avg), Orange (p95), Vermillion (max)
    // The Pipeline Executions type's reductions per execution: the same
    // avg / p95 / max trio as response_time, counted instead of timed.
    step_reductions: ["#0072B2", "#E69F00", "#D55E00"],
    // Cool = the client leg, warm = upstream; the second shade of each pair is its P95.
    ssl_handshake: ["#0072B2", "#56B4E9", "#E69F00", "#D55E00"],
    // Same three as response_time: the overhead stages are its components.
    proxy_overhead: ["#0072B2", "#E69F00", "#D55E00"],  // Authentication, Pipelines, Test matching
    // Same three again: matching, then the request and response phases; then
    // the part of those two spent waiting on outbound calls.
    pipeline_cost: ["#0072B2", "#E69F00", "#D55E00", "#009E73"],  // Match, Request, Response, Outbound
    errors_refusals: ["#D55E00", "#0072B2"],  // Vermillion (5xx), Blue (refusals)
    websocket_throughput: ["#0072B2", "#E69F00"],  // Blue (messages/sec), Orange (bytes/sec)
    // One line per recording buffer, in @recording_buffers order.
    recording_depth: ["#0072B2", "#56B4E9", "#E69F00", "#009E73", "#CC79A7"],
    // Inbound, outbound H1, outbound H2, then the two database queues. Warm =
    // outbound, cool = inbound and storage; the palette differs from
    // recording_depth's on purpose, since an operator flips between the two.
    queue_pressure: ["#56B4E9", "#E69F00", "#D55E00", "#0072B2", "#CC79A7"],
    // Cool = HTTP/1.1, warm = HTTP/2; the lighter shade of each pair is the
    // registered count that its live count sits inside.
    pools: ["#0072B2", "#56B4E9", "#D55E00", "#E69F00"],
    // Active, the budget it is spending against, and the starting reference.
    stream_budget: ["#0072B2", "#E69F00", "#9CA3AF"],
    // RAM and the window it sets, on their own axes.
    memory_window: ["#009E73", "#CC79A7"],
    // Bytes held against the limit (dashed), then the waiting line and the
    // refusals on the count axis. Refused is vermilion, the warm end.
    held_memory: ["#0072B2", "#9CA3AF", "#E69F00", "#D55E00"],
    // Scheduler classes, then host load on its own axis. Dirty CPU is warm
    // because it is the class that saturates first under TLS and crypto.
    cpu: ["#0072B2", "#D55E00", "#E69F00", "#9CA3AF"],
    // The rate, then the cost per request on its own axis.
    reductions: ["#0072B2", "#D55E00"],
    // Total, then the three classes that make it up.
    beam_memory: ["#0072B2", "#56B4E9", "#D55E00", "#009E73"],
    // Cool = the port family (sockets are a subset of ports), warm = processes
    // on the opposite axis.
    ports_processes: ["#0072B2", "#56B4E9", "#D55E00"],
    // Cool = request, warm = response; the second shade of each pair is its max.
    body_size: ["#0072B2", "#E69F00", "#56B4E9", "#D55E00"],
    // WebSocket Messages search type. One bar series, same blue as requests.
    messages: ["#3B82F6"],
    // Avg and max are the same population (cool, then its extreme); total is
    // a different quantity — a sum, not a per-message size — so it is warm.
    bytes: ["#0072B2", "#D55E00", "#E69F00"],
    // SSL Errors search type. The count is vermillion: every bar is a failure.
    errors: ["#D55E00"],
    // Stacked, in ssl_handshake's convention: warm = upstream, cool = client.
    error_directions: ["#E69F00", "#0072B2"],
    // WebSocket Sessions search type: the count in requests' blue, then
    // the bytes each way, client → upstream cool and upstream → client warm.
    sessions: ["#3B82F6"],
    connections: ["#3B82F6"],
    transfer_bytes: ["#0072B2", "#E69F00"],
    // Pipeline Executions search type, stacked: the Observatory's pass/fail
    // pair (ObservatoryLive.StatusColours), sky for a pass and orange for a
    // failure, which red-green colour blindness keeps apart.
    executions: ["#56B4E9", "#E69F00"]
  },

  // A graph id a search type names that draws exactly like another graph:
  // the Pipeline Executions type's processing time is avg / p95 / max in
  // microseconds, the response-time chart. The server keeps the id; the
  // chart reads the kind.
  GRAPH_ALIASES: {
    processing_time: "response_time"
  },

  chartKind(graphType) {
    return this.GRAPH_ALIASES[graphType] || graphType;
  },

  // No dot per bucket, on any series, at any width. A minute is a point on a
  // line, and at the densities these windows reach — twelve hours is 720
  // minutes across a plot a few hundred pixels wide — the dots pack tighter
  // than they are wide, merge into a band and hide the line they were drawn
  // on.
  //
  // `showNullDataPoints` is ApexCharts' own exception to that: on by default,
  // it draws a dot on every point that follows a null, which on a gapping
  // series is every segment start after a quiet minute. The lone points it was
  // there for are marked below instead.
  markerConfig() {
    return { size: 0, strokeWidth: 0, showNullDataPoints: false };
  },

  // Two kinds of point are still marked, so that a handful of dots mean
  // something instead of every bucket meaning nothing: an isolated
  // measurement, which has no neighbour to draw a segment to and would
  // otherwise render as nothing at all, and the provisional current minute,
  // which is an estimate rather than a reading.
  //
  // They are point annotations, not `markers.discrete`. A non-empty discrete
  // list makes ApexCharts emit a marker node for EVERY point of every series,
  // size 0 or not, so it can style the chosen few, and it also takes the line
  // off its fast straight-path loop. A 7-day CPU graph of 40,320 points drew
  // 22,080 invisible markers for 492 visible ones: 44,336 nodes in all.
  // An annotation is a node or two per dot, and is placed on the same y-axis
  // as its line through the chart's own series-to-axis map.
  //
  // A series hidden from the legend takes its dots with it. ApexCharts skips
  // an annotation only for a series in `collapsedSeriesIndices`, but a series
  // whose axis is pinned with `showAlways` (CPU's "Normal") is hidden through
  // `ancillaryCollapsedSeriesIndices` instead, so both are filtered here.
  //
  // Bars take no dots: a stacked bar has no single y to put one at.
  pointAnnotations(series) {
    if (!this.chart || this.getChartType(this.graphType) !== "line") return [];

    const g = this.chart.w?.globals || {};
    const axisOf = g.seriesYAxisReverseMap || [];
    const hidden = new Set([
      ...(g.collapsedSeriesIndices || []),
      ...(g.ancillaryCollapsedSeriesIndices || [])
    ]);

    // Keyed by series and x so the provisional pass overwrites an isolated
    // point at the same minute: the current minute reads as provisional.
    const byPoint = new Map();
    [...this.isolatedPoints(series), ...this.provisionalPoints(series)].forEach(p => {
      if (!hidden.has(p.seriesIndex)) byPoint.set(`${p.seriesIndex}:${p.x}`, p);
    });

    return Array.from(byPoint.values(), p => ({
      x: p.x,
      y: p.y,
      seriesIndex: p.seriesIndex,
      yAxisIndex: axisOf[p.seriesIndex] ?? 0,
      marker: {
        size: p.size,
        fillColor: p.fillColor,
        strokeColor: p.strokeColor,
        strokeWidth: p.strokeWidth
      },
      label: { text: undefined, borderWidth: 0, style: { background: "transparent" } }
    }));
  },

  // A measured minute with a gap on either side. Drawing a line needs two
  // points, so a lone sample has nothing to connect to and disappears — which
  // is exactly the shape a latency graph takes on a quiet tenant, since those
  // series are only sampled in the minutes that served traffic. Only the
  // gapping series can produce one; the count-shaped series are continuous by
  // construction, so they never enter the loop.
  isolatedPoints(series) {
    if (this.gapValueFor(this.graphType) !== null) return [];

    const colors = this.colors[this.graphType] || this.colors.requests;
    const found = [];

    series.forEach((s, seriesIndex) => {
      const points = s.data || [];
      const color = colors[seriesIndex] || colors[0];

      points.forEach((p, dataPointIndex) => {
        if (p.y == null) return;

        const prev = points[dataPointIndex - 1];
        const next = points[dataPointIndex + 1];
        if ((prev && prev.y != null) || (next && next.y != null)) return;

        found.push({
          seriesIndex,
          x: p.x,
          y: p.y,
          fillColor: color,
          strokeColor: color,
          strokeWidth: 0,
          size: 3
        });
      });
    });

    return found;
  },

  // Cursor-following and shared: with nothing drawn to aim at, a tooltip that
  // opens only on a point would never open. It names every series at the
  // hovered minute, which is also how the reader compares two lines.
  tooltipConfig(graphType) {
    return {
      shared: true,
      intersect: false,
      x: { formatter: this.getTooltipDateFormatter() },
      theme: "dark",
      y: {
        formatter: this.getTooltipFormatter(graphType)
      }
    };
  },

  // An event reaches every chart on the page. One that names its chart
  // (`chart_id`) is that chart's alone, and a chart with `data-own-events`
  // takes no other: Search has one on its page and one in each Workbench tab,
  // over any page with a timeline of its own.
  onTimeline(name, handle) {
    this.handleEvent(`timeline:${name}`, (payload) => {
      const chart = payload && payload.chart_id;
      if (chart ? chart === this.el.id : !this.el.hasAttribute("data-own-events")) handle(payload);
    });
  },

  mounted() {
    this.chartEl = this.shadowContainer();

    // Subscribe to server events
    this.onTimeline("init", (config) => this.handleInit(config));
    this.onTimeline("data", (data) => this.handleData(data));
    // timeline:append is used by metrics_tab (real-time streaming); search uses timeline:data
    this.onTimeline("append", (data) => this.handleAppend(data));
    this.onTimeline("loading", (state) => this.handleLoading(state));
    this.onTimeline("error", (error) => this.handleError(error));

    // Listen for legend toggle events from the DOM
    this.el.addEventListener("timeline:toggle-series", (e) => {
      this.handleToggleSeries(e.detail);
    });

    // Snapshots only exist for minutes that had traffic, so nothing at all is
    // pushed across a quiet stretch. Without a clock of its own the chart just
    // stops at the last bucket that happened to arrive and drifts behind the
    // tiles until traffic resumes, then jumps several minutes at once.
    this.tickTimer = setInterval(() => this.tickWindow(), this.TICK_INTERVAL_MS);
  },

  // The chart draws inside a shadow root, out of reach of the page's
  // stylesheet. Every SVG node ApexCharts creates is otherwise matched
  // against all of app.css, and a chart is thousands of nodes. No page rule
  // targets the chart: its colours are all options, and ApexCharts puts its
  // own stylesheet into the root when it finds itself in one.
  //
  // Two divs, not one: ApexCharts watches the chart element's *parent* for
  // resizes, and a shadow root is not an element a ResizeObserver can watch.
  // The root is reused because attachShadow throws on a second call, and a
  // hook can mount again on the same element (a reconnect keeps an ignored
  // element). The chart div is found by marker, not position: ApexCharts
  // prepends its <style> to the root, so the first child is not ours.
  shadowContainer() {
    const root = this.el.shadowRoot || this.el.attachShadow({ mode: "open" });
    const existing = root.querySelector("[data-timeline-chart]");
    if (existing) return existing;

    const wrapper = document.createElement("div");
    wrapper.style.cssText = "width: 100%; height: 100%;";
    const chart = document.createElement("div");
    chart.setAttribute("data-timeline-chart", "");
    wrapper.appendChild(chart);
    root.appendChild(wrapper);
    return chart;
  },

  // The server's own answer, read from an attribute rather than a push.
  //
  // "No data" is a server-rendered overlay beside this element and the chart
  // is ApexCharts' inside it, so the two have different owners and can drift:
  // a chart left over from the previous search, or ApexCharts' own "No data
  // in this window" text, would sit under an overlay that says the same thing
  // in other words. Attributes are patched even on a phx-update="ignore"
  // element, and LiveView runs this after every patch that reaches it, so the
  // overlay's own condition is what clears the chart.
  updated() {
    if (this.serverSaysEmpty()) this.clearChart();
  },

  serverSaysEmpty() {
    return this.el.dataset.hasData === "false";
  },

  destroyed() {
    if (this.tickTimer) {
      clearInterval(this.tickTimer);
      this.tickTimer = null;
    }

    this.destroyChart();
  },

  // ApexCharts 7's destroy() also cancels the redraw its resize handler has
  // queued; 5 left it running, and it mounted an empty SVG over the chart
  // that replaced this one.
  destroyChart() {
    if (!this.chart) return;

    this.chart.destroy();
    this.chart = null;
  },

  // Drop the drawing and the points behind it, but keep `config`: the window a
  // later push draws into is still the one the last init described.
  clearChart() {
    this.destroyChart();
    this.rawData = {};
    this.drawnSeries = null;
    this.provisionalTimestamps = null;
    this.updateTotal();
  },

  // The graphs whose bars are counts per bucket, so adding them up across the
  // window means something: "how many requests in this range". Everything else
  // here is a rate, a size, a latency or a gauge — a total of requests/sec, of
  // response times or of a queue depth sampled each minute is a large number
  // that describes nothing — so those leave the total empty.
  countGraph(graphType) {
    return [
      "requests",
      "messages",
      "errors",
      "sessions",
      "connections",
      "status_codes",
      "error_directions",
      "errors_refusals",
      "executions"
    ].includes(graphType);
  },

  // The chart's grand total beside its legend: every count it draws, less the
  // series hidden in the legend, so it always describes the bars on screen.
  // Read off the same two hidden lists `pointAnnotations` does.
  updateTotal() {
    const el = document.getElementById(`${this.el.id}-total`);
    if (!el) return;

    const series = this.drawnSeries;
    if (!series || !this.countGraph(this.graphType)) {
      el.textContent = "";
      return;
    }

    const g = this.chart?.w?.globals || {};
    const hidden = new Set([
      ...(g.collapsedSeriesIndices || []),
      ...(g.ancillaryCollapsedSeriesIndices || [])
    ]);

    const total = series.reduce((sum, s, i) => {
      if (hidden.has(i)) return sum;
      return sum + (s.data || []).reduce((acc, p) => acc + (Number(p?.y) || 0), 0);
    }, 0);

    el.textContent = `Total ${total.toLocaleString()}`;
  },

  getChartType(graphType) {
    switch (graphType) {
      case "requests":
      case "messages":
      case "errors":
      case "error_directions":
      case "executions":
      case "sessions":
      case "connections":
        return "bar";
      case "requests_per_sec":
        return "line";  // Line chart to show both avg and peak
      case "status_codes":
        return "bar";
      case "response_time":
      case "step_reductions":
      case "ssl_handshake":
      case "proxy_overhead":
      case "pipeline_cost":
      case "errors_refusals":
      case "websocket_throughput":
      case "recording_depth":
      case "queue_pressure":
      case "pools":
      case "stream_budget":
      case "memory_window":
      case "held_memory":
      case "cpu":
      case "reductions":
      case "beam_memory":
      case "ports_processes":
        return "line";
      case "body_size":
      case "transfer_bytes":
      case "bytes":
        return "line";
      default:
        return "bar";
    }
  },

  // What a minute with nothing in it is worth — used both for a bucket with no
  // row at all and for a row whose metric was never sampled.
  //
  // A latency of 0µs is a lie: nothing was timed, so the honest answer is a
  // gap. A request count of 0, a throughput of 0, and a queue depth of 0 are
  // all facts — the queue really was empty — so those series stay continuous.
  gapValueFor(graphType) {
    switch (graphType) {
      case "response_time":
      // A bucket with no execution that ran a step counted no reductions:
      // a gap, as for a minute nobody timed.
      case "step_reductions":
      case "ssl_handshake":
      case "proxy_overhead":
      case "pipeline_cost":
      // A pool count, a stream budget, an amount of free RAM and a window size
      // are all real at 0 — "no pools", "budget exhausted", "out of memory",
      // "the window collapsed". None of those may be invented for a minute
      // nobody measured.
      case "pools":
      case "stream_budget":
      case "memory_window":
      // Bytes held and the limit are real at 0 too; a minute nobody sampled
      // (the budget off, the node down) is a gap.
      case "held_memory":
      // Same rule for the instance-health series. 0 % utilisation says the
      // node was idle, 0 bytes says the runtime holds nothing, and a limit of
      // 0 says nothing may be opened at all — none of which may be invented
      // for a minute that was never sampled.
      case "cpu":
      case "reductions":
      case "beam_memory":
      case "ports_processes":
        return null;
      // `messages` and `bytes` take the default on purpose: a bucket with no
      // message carried 0 messages and 0 bytes, which is a fact, not an
      // unmeasured minute — the same judgement `requests` and `body_size` make.
      default:
        return 0;
    }
  },

  getSeriesConfig(graphType) {
    switch (graphType) {
      case "requests":
        return [{ name: "Requests", data: [] }];
      case "messages":
        return [{ name: "Messages", data: [] }];
      case "errors":
        return [{ name: "Errors", data: [] }];
      case "sessions":
        return [{ name: "Sessions", data: [] }];
      case "connections":
        return [{ name: "Connections", data: [] }];
      case "transfer_bytes":
        return [
          { name: "Sent", data: [] },
          { name: "Received", data: [] }
        ];
      case "error_directions":
        return [
          { name: "Upstream", data: [] },
          { name: "Client", data: [] }
        ];
      case "executions":
        return [
          { name: "Succeeded", data: [] },
          { name: "Failed", data: [] }
        ];
      case "requests_per_sec":
        return [
          { name: "Avg Req/sec", data: [] },
          { name: "Peak Req/sec", data: [] }
        ];
      case "status_codes":
        return [
          { name: "2xx", data: [] },
          { name: "3xx", data: [] },
          { name: "4xx", data: [] },
          { name: "5xx", data: [] }
        ];
      case "response_time":
      case "step_reductions":
        return [
          { name: "Average", data: [] },
          { name: "P95", data: [] },
          { name: "Max", data: [] }
        ];
      case "ssl_handshake":
        return [
          { name: "Client avg", data: [] },
          { name: "Client P95", data: [] },
          { name: "Upstream avg", data: [] },
          { name: "Upstream P95", data: [] }
        ];
      case "proxy_overhead":
        return [
          { name: "Authentication", data: [] },
          { name: "Pipelines", data: [] },
          { name: "Test matching", data: [] }
        ];
      case "pipeline_cost":
        return [
          { name: "Match", data: [] },
          { name: "Request", data: [] },
          { name: "Response", data: [] },
          { name: "Outbound", data: [] }
        ];
      case "errors_refusals":
        return [
          { name: "5xx Responses", data: [] },
          { name: "Front-door Refusals", data: [] }
        ];
      case "websocket_throughput":
        return [
          { name: "Messages/sec", data: [] },
          { name: "Bytes/sec", data: [] }
        ];
      case "recording_depth":
        return [
          { name: "HTTP exchanges", data: [] },
          { name: "Connections", data: [] },
          { name: "WebSocket messages", data: [] },
          { name: "WebSocket sessions", data: [] },
          { name: "Test executions", data: [] }
        ];
      case "queue_pressure":
        return [
          { name: "Inbound", data: [] },
          { name: "Outbound HTTP/1.1", data: [] },
          { name: "Outbound HTTP/2 streams", data: [] },
          { name: "Database", data: [] },
          { name: "Recording database", data: [] }
        ];
      case "pools":
        return [
          { name: "HTTP/1.1 live", data: [] },
          { name: "HTTP/1.1 registered", data: [] },
          { name: "HTTP/2 live", data: [] },
          { name: "HTTP/2 registered", data: [] }
        ];
      case "stream_budget":
        return [
          { name: "Active streams", data: [] },
          { name: "Budget", data: [] },
          { name: "Starting budget", data: [] }
        ];
      case "memory_window":
        return [
          { name: "RAM available", data: [] },
          { name: "H2 window", data: [] }
        ];
      case "held_memory":
        return [
          { name: "Held", data: [] },
          { name: "Limit", data: [] },
          { name: "Waiting", data: [] },
          { name: "Refused", data: [] }
        ];
      case "cpu":
        return [
          { name: "Normal", data: [] },
          { name: "Dirty CPU", data: [] },
          { name: "Dirty IO", data: [] },
          { name: "Load / core", data: [] }
        ];
      case "reductions":
        return [
          { name: "Reductions / sec", data: [] },
          { name: "Per request", data: [] }
        ];
      case "beam_memory":
        return [
          { name: "Total", data: [] },
          { name: "Processes", data: [] },
          { name: "Binary", data: [] },
          { name: "ETS", data: [] }
        ];
      case "ports_processes":
        return [
          { name: "Ports", data: [] },
          { name: "Sockets", data: [] },
          { name: "Processes", data: [] }
        ];
      case "body_size":
        return [
          { name: "Avg Request", data: [] },
          { name: "Avg Response", data: [] },
          { name: "Max Request", data: [] },
          { name: "Max Response", data: [] }
        ];
      case "bytes":
        return [
          { name: "Avg payload", data: [] },
          { name: "Max payload", data: [] },
          { name: "Total payload", data: [] }
        ];
      default:
        return [{ name: "Requests", data: [] }];
    }
  },

  getTooltipFormatter(graphType) {
    switch (graphType) {
      case "requests":
        return (val) => `${val} requests`;
      case "messages":
        return (val) => `${val} messages`;
      case "errors":
        return (val) => `${val} errors`;
      case "sessions":
        return (val) => `${val} sessions`;
      case "connections":
        return (val) => `${val} connections`;
      case "transfer_bytes":
        return (val, { seriesIndex }) => {
          const labels = ["sent", "received"];
          return `${this.formatBytes(val)} ${labels[seriesIndex]}`;
        };
      case "error_directions":
        return (val, { seriesIndex }) => {
          const legs = ["upstream", "client"];
          return `${val} ${legs[seriesIndex]} errors`;
        };
      case "executions":
        return (val, { seriesIndex }) => {
          const outcomes = ["succeeded", "failed"];
          return `${val} ${outcomes[seriesIndex]}`;
        };
      case "requests_per_sec":
        return (val, { seriesIndex }) => {
          const labels = ["avg", "peak"];
          return `${val.toFixed(2)} req/sec (${labels[seriesIndex]})`;
        };
      case "status_codes":
        return (val, { seriesIndex }) => {
          const codes = ["2xx", "3xx", "4xx", "5xx"];
          return `${val} ${codes[seriesIndex]} responses`;
        };
      case "response_time":
      case "ssl_handshake":
        return (val) => this.formatMicroseconds(val);
      case "step_reductions":
        return (val, { seriesIndex }) => {
          const labels = ["avg", "p95", "max"];
          return val == null
            ? "no steps ran"
            : `${this.formatCount(val)} reductions (${labels[seriesIndex]})`;
        };
      case "proxy_overhead":
      case "pipeline_cost":
        // The lines are the averages; each stage's p95 rides along in the
        // tooltip, looked up by the hovered minute.
        return (val, { seriesIndex, dataPointIndex, w }) => {
          if (val == null) {
            return graphType === "pipeline_cost" ? "no pipeline applied" : "no requests";
          }
          const avg = this.formatMicroseconds(val);
          const x = w && w.globals.seriesX[seriesIndex]
            ? w.globals.seriesX[seriesIndex][dataPointIndex]
            : null;
          const p95s = this.overheadP95 && this.overheadP95.get(this.snapToBucket(x));
          const p95 = p95s ? p95s[seriesIndex] : null;
          return p95 == null ? `${avg} avg` : `${avg} avg, ${this.formatMicroseconds(p95)} p95`;
        };
      case "errors_refusals":
        return (val, { seriesIndex }) => {
          const labels = ["5xx responses", "front-door refusals"];
          return `${val} ${labels[seriesIndex]}`;
        };
      case "websocket_throughput":
        return (val, { seriesIndex }) =>
          seriesIndex === 1
            ? `${this.formatBytes(val)}/sec`
            : `${val} messages/sec`;
      case "recording_depth":
        return (val) => `${val} rows queued (peak)`;
      case "queue_pressure":
        return (val, { seriesIndex }) => {
          const units = ["connections", "checkouts", "streams", "checkouts", "checkouts"];
          return `${val} ${units[seriesIndex]} waiting (peak)`;
        };
      case "pools":
        return (val, { seriesIndex }) =>
          seriesIndex % 2 === 0 ? `${val} live` : `${val} registered`;
      case "stream_budget":
        return (val, { seriesIndex }) => {
          const labels = ["active streams", "budget", "starting budget"];
          return `${val} ${labels[seriesIndex]}`;
        };
      case "memory_window":
        return (val, { seriesIndex }) =>
          seriesIndex === 0
            ? `${this.formatBytes(val)} available`
            : `${this.formatBytes(val)} window`;
      case "held_memory":
        return (val, { seriesIndex }) => {
          if (val == null) return "not sampled";
          if (seriesIndex === 0) return `${this.formatBytes(val)} held at most`;
          if (seriesIndex === 1) return `${this.formatBytes(val)} limit`;
          if (seriesIndex === 2) return `${val} waiting at most`;
          return `${val} refused`;
        };
      case "cpu":
        return (val, { seriesIndex }) => {
          if (val == null) return "not sampled";
          // The fourth series is a ratio, not a percentage — labelling it
          // "%" would invite reading 1.2 as near-idle when it means the box
          // is oversubscribed.
          if (seriesIndex === 3) return `${val} per core`;
          const labels = ["normal", "dirty CPU", "dirty IO"];
          return `${val} % ${labels[seriesIndex]} schedulers`;
        };
      case "reductions":
        return (val, { seriesIndex }) => {
          // Per request is nil below the request floor while the rate is
          // still measured, so "not sampled" would misstate it.
          if (val == null) return seriesIndex === 1 ? "too few requests" : "not sampled";
          return seriesIndex === 0
            ? `${this.formatCount(val)} reductions/sec`
            : `${this.formatCount(val)} reductions per request`;
        };
      case "beam_memory":
        return (val, { seriesIndex }) => {
          if (val == null) return "not sampled";
          const labels = ["total", "processes", "binary", "ETS"];
          return `${this.formatBytes(val)} ${labels[seriesIndex]}`;
        };
      case "ports_processes":
        return (val, { seriesIndex }) => {
          if (val == null) return "not sampled";
          const labels = ["ports", "sockets", "processes"];
          return `${val} ${labels[seriesIndex]}`;
        };
      case "body_size":
        return (val) => this.formatBytes(val);
      case "bytes":
        return (val, { seriesIndex }) => {
          const labels = ["avg", "max", "total"];
          return `${this.formatBytes(val)} (${labels[seriesIndex]})`;
        };
      default:
        return (val) => val;
    }
  },

  formatBytes(bytes) {
    if (bytes == null || isNaN(bytes)) return '—';
    if (bytes === 0) return '0 B';
    const k = 1024;
    const sizes = ['B', 'KB', 'MB', 'GB', 'TB'];

    // A throughput axis routinely sits below one byte per second, and log() of
    // a fraction is negative: unclamped that indexed off the front of the table
    // and the axis rendered "512 undefined". The top end is clamped for the
    // same reason.
    const exp = Math.floor(Math.log(bytes) / Math.log(k));
    const i = Number.isFinite(exp) ? Math.min(sizes.length - 1, Math.max(0, exp)) : 0;

    return parseFloat((bytes / Math.pow(k, i)).toFixed(1)) + ' ' + sizes[i];
  },

  // A large count in compact form: 1.2M, 24.3k. Reduction rates run from
  // millions to billions a second and their cost per request in the tens of
  // thousands, where every digit past the first three is noise. Decimal
  // steps, not 1024: these are counts, not bytes.
  formatCount(n) {
    if (n == null || isNaN(n)) return '—';
    const abs = Math.abs(n);
    if (abs >= 1e9) return parseFloat((n / 1e9).toFixed(1)) + 'G';
    if (abs >= 1e6) return parseFloat((n / 1e6).toFixed(1)) + 'M';
    if (abs >= 1e3) return parseFloat((n / 1e3).toFixed(1)) + 'k';
    return String(Math.round(n));
  },

  // The app's one time scale (`../duration`).
  formatMicroseconds,

  // Counts are whole numbers. On a small range Apex picks half-step ticks, and
  // rounding those produced DUPLICATE labels — a 0..2 axis read "0 1 1 2 2".
  // Blank the fractional ticks instead: the gridline stays, the label doesn't
  // claim a value the series can never hold.
  integerAxisLabel(val) {
    if (val == null || isNaN(val)) return '';
    return Number.isInteger(val) ? String(val) : '';
  },

  // Rates genuinely take fractional values, so a 0.5 tick is real and gets one
  // decimal rather than being rounded into a duplicate of its neighbour.
  rateAxisLabel(val) {
    if (val == null || isNaN(val)) return '';
    return Number.isInteger(val) ? String(val) : val.toFixed(1);
  },

  // Per-series stroke, where one line in a chart is a different KIND of thing
  // from the others.
  strokeConfig(graphType) {
    switch (graphType) {
      case "memory_window":
        // The window is a tier function: it holds a value until RAM crosses a
        // threshold, then jumps. A straight segment between two tiers draws
        // window sizes that never existed.
        return { curve: ["straight", "stepline"], width: 2 };
      case "stream_budget":
        // The starting budget is configuration, not a measurement — dashed, so
        // it reads as the line the other two are judged against.
        return { curve: "straight", width: 2, dashArray: [0, 0, 4] };
      case "held_memory":
        // The limit is the line Held is judged against: dashed, and stepped,
        // since it only moves when memory pressure scales it.
        return {
          curve: ["straight", "stepline", "straight", "straight"],
          width: 2,
          dashArray: [0, 4, 0, 0]
        };
      default:
        return { curve: "straight", width: 2 };
    }
  },

  getYAxisFormatter(graphType) {
    switch (graphType) {
      case "body_size":
      case "transfer_bytes":
      case "bytes":
      case "memory_window":
      case "beam_memory":
        return (val) => this.formatBytes(val);
      case "pools":
        // A pool count averaged over the minute is genuinely fractional.
        return (val) => this.rateAxisLabel(val);
      case "response_time":
      case "ssl_handshake":
      case "proxy_overhead":
      case "pipeline_cost":
        return (val) => this.formatMicroseconds(val);
      case "requests_per_sec":
        return (val) => this.rateAxisLabel(val);
      case "step_reductions":
        return (val) => this.formatCount(val);
      default:
        return (val) => this.integerAxisLabel(val);
    }
  },

  // A two-axis chart is unreadable until each axis says which line it belongs
  // to: the numbers alone give no clue which side to read a series against.
  // Both the title and the tick labels take the series colour, so the mapping
  // is visible without consulting the legend.
  dualAxis(name, color, formatter, opts = {}) {
    return {
      seriesName: opts.seriesName || name,
      min: 0,
      ...(opts.max == null ? {} : { max: opts.max }),
      // A series that shares another's scale still needs an entry here (Apex
      // maps entries to series by position), but drawing its axis would stack a
      // second identical ruler beside the first.
      ...(opts.show === false ? { show: false } : {}),
      // An axis several series read against must outlive its own series being
      // toggled off in the legend. Without this, hiding "Normal" takes the
      // whole utilisation ruler with it and leaves the two dirty-scheduler
      // lines measured against nothing.
      ...(opts.showAlways ? { showAlways: true } : {}),
      opposite: !!opts.opposite,
      title: { text: name, style: { color: color, fontSize: "10px", fontWeight: 500 } },
      labels: { show: true, style: { colors: color, fontSize: "10px" }, formatter: formatter }
    };
  },

  // Charts that plot two different units at once get a second (opposite) axis
  // instead of squashing both onto one scale.
  getYAxisConfig(graphType) {
    const labelStyle = { colors: "#9CA3AF", fontSize: "10px" };
    const bytes = (val) => this.formatBytes(val);

    // Both series are bytes, but a machine's free RAM is three orders of
    // magnitude above a per-connection window: on one linear axis the window
    // is a flat line pinned to zero.
    if (graphType === "memory_window") {
      return [
        this.dualAxis("RAM available", "#009E73", bytes),
        this.dualAxis("H2 window", "#CC79A7", bytes, { opposite: true })
      ];
    }

    // Utilisation is a percentage and load per core is a ratio around 1. On
    // one axis the load line is pinned flat against a 0-100 scale, so it gets
    // its own.
    if (graphType === "cpu") {
      // No forced 0-100 ceiling. A proxy idles in the low single digits, and
      // pinning the axis at 100 collapses every tick label to "0 %" — the
      // reader loses the shape of the line and gains nothing, since the unit is
      // already in the axis title.
      const percent = (val) => `${this.rateAxisLabel(val)} %`;

      // ONE ENTRY PER SERIES. Apex maps yaxis entries to series by position,
      // so a short array leaves the later series without an axis and the whole
      // chart fails to render — the CPU graph came up blank on exactly this.
      // The three scheduler classes share the percent ruler; only the first
      // draws it.
      return [
        this.dualAxis("Utilisation %", "#0072B2", percent, { showAlways: true }),
        this.dualAxis("Utilisation %", "#D55E00", percent, {
          seriesName: "Dirty CPU",
          show: false
        }),
        this.dualAxis("Utilisation %", "#E69F00", percent, {
          seriesName: "Dirty IO",
          show: false
        }),
        this.dualAxis("Load / core", "#9CA3AF", (val) => this.rateAxisLabel(val), {
          opposite: true,
          seriesName: "Load / core"
        })
      ];
    }

    // Ports and processes are different populations an order of magnitude
    // apart — tens of ports against hundreds of processes — so one axis buries
    // the port lines. The runtime limits are not plotted at all: constants six
    // orders of magnitude above the counts flatten everything that moves.
    if (graphType === "ports_processes") {
      const counts = (val) => this.integerAxisLabel(val);

      // The left ruler carries BOTH port series, so it is titled for both —
      // labelling it "Ports" would say the socket line is measured against
      // something else.
      return [
        this.dualAxis("Ports / Sockets", "#0072B2", counts, {
          seriesName: "Ports",
          showAlways: true
        }),
        // Sockets are a subset of ports and belong on the ports ruler, so this
        // entry exists only to bind the series to that scale.
        this.dualAxis("Ports / Sockets", "#56B4E9", counts, {
          seriesName: "Sockets",
          show: false
        }),
        this.dualAxis("Processes", "#D55E00", counts, {
          opposite: true,
          seriesName: "Processes"
        })
      ];
    }

    // A node's rate runs in millions a second and its cost per request in
    // tens of thousands, two orders of magnitude apart: on one axis the cost
    // is a flat line at the floor.
    if (graphType === "reductions") {
      const counts = (val) => this.formatCount(val);

      return [
        this.dualAxis("Reductions / sec", "#0072B2", counts),
        this.dualAxis("Per request", "#D55E00", counts, { opposite: true })
      ];
    }

    // Bytes on the left, held against the limit; the waiting line and the
    // refusals are counts, on the right.
    if (graphType === "held_memory") {
      const count = (val) => this.integerAxisLabel(val);
      return [
        this.dualAxis("Bytes", "#0072B2", bytes, { seriesName: "Held", showAlways: true }),
        this.dualAxis("Bytes", "#9CA3AF", bytes, { seriesName: "Limit", show: false }),
        this.dualAxis("Claims", "#E69F00", count, {
          seriesName: "Waiting",
          opposite: true,
          showAlways: true
        }),
        this.dualAxis("Claims", "#D55E00", count, {
          seriesName: "Refused",
          opposite: true,
          show: false
        })
      ];
    }

    if (graphType === "websocket_throughput") {
      return [
        this.dualAxis("Messages/sec", "#0072B2", (val) => this.rateAxisLabel(val)),
        this.dualAxis("Bytes/sec", "#E69F00", bytes, { opposite: true })
      ];
    }

    return {
      labels: { show: true, style: labelStyle, formatter: this.getYAxisFormatter(graphType) },
      min: 0
    };
  },

  initChart(graphType = "requests") {
    const self = this;
    this.graphType = graphType;
    const chartType = this.getChartType(graphType);
    const isStackedBar =
      graphType === "status_codes" || graphType === "error_directions" || graphType === "executions";

    // Chart options with built-in zoom
    const options = {
      chart: {
        type: chartType,
        height: 160,
        stacked: isStackedBar,
        sparkline: { enabled: false },
        toolbar: {
          show: false,
          tools: {
            download: false,
            selection: true,
            zoom: false,
            zoomin: false,
            zoomout: false,
            pan: false,
            reset: false
          },
          autoSelected: 'selection'
        },
        zoom: {
          enabled: false,
          type: 'x',
          autoScaleYaxis: true
        },
        selection: {
          enabled: true,
          type: 'x',
          fill: {
            color: '#3B82F6',
            opacity: 0.1
          },
          stroke: {
            width: 1,
            color: '#3B82F6'
          }
        },
        background: "transparent",
        animations: {
          enabled: true,
          speed: 300
        },
        events: {
          // The range arrives in axis values as drawn. ApexCharts 5 reported
          // bar-chart selections off by the bar padding (apexcharts.js#2718)
          // and this handler added it back; 7 maps the pointer from the plot
          // origin itself, so the correction would now shift every zoom.
          selection: function(_chartContext, { xaxis }) {
            if (xaxis && xaxis.min && xaxis.max) {
              const selectedFrom = new Date(xaxis.min).toISOString();
              const selectedTo = new Date(xaxis.max).toISOString();
              self.pushEvent("timeline_zoom", { from: selectedFrom, to: selectedTo });
            }
          }
        }
      },
      plotOptions: {
        bar: {
          borderRadius: 2,
          columnWidth: "80%"
        }
      },
      // Straight, not smooth. A spline over bucketed measurements invents
      // values between the minutes that were actually measured — and worse,
      // ApexCharts cannot draw one over a sparse series at all: with five real
      // points among sixty nulls it emitted `M 0 y L 0 y` and no markers, so a
      // latency graph on a quiet tenant rendered as nothing. Straight segments
      // draw the same data correctly and only claim what was measured.
      stroke: chartType === "line" ? this.strokeConfig(graphType) : {},
      xaxis: this.buildXAxisConfig(),
      yaxis: this.getYAxisConfig(graphType),
      markers: this.markerConfig(),
      colors: this.colors[graphType] || this.colors.requests,
      dataLabels: { enabled: false },
      // An empty window says so, rather than autoscaling an all-zero series
      // to a meaningless 0–2 axis (the "0–2µs latency" defect).
      noData: {
        text: "No data in this window",
        align: "center",
        verticalAlign: "middle",
        style: { color: "#9CA3AF", fontSize: "12px" }
      },
      legend: {
        show: false  // Legend shown in footer instead
      },
      tooltip: this.tooltipConfig(graphType),
      grid: {
        borderColor: "#374151",
        strokeDashArray: 3,
        xaxis: { lines: { show: false } },
        yaxis: { lines: { show: true } }
      },
      series: this.getSeriesConfig(graphType)
    };

    // Create chart instance
    this.chart = new ApexCharts(this.chartEl, options);
    this.chart.render();
  },

  // The axis is pinned to the requested window rather than auto-ranged to the
  // data: snapshots exist only for minutes with traffic, so auto-ranging makes
  // a freshly created chart end at the last recorded bucket — a view that
  // reads as "behind" when the newest minutes were simply quiet.
  buildXAxisConfig() {
    const xaxis = {
      type: "datetime",
      labels: {
        datetimeUTC: false,
        formatter: this.getTimeFormatter(),
        style: {
          colors: "#9CA3AF",
          fontSize: "10px"
        }
      },
      axisBorder: { show: false },
      axisTicks: { show: false }
    };

    if (this.config) {
      const minTime = new Date(this.config.from).getTime();
      const maxTime = new Date(this.config.to).getTime();
      if (!isNaN(minTime) && !isNaN(maxTime)) {
        xaxis.min = minTime;
        xaxis.max = maxTime;
      }
    }

    return xaxis;
  },

  // Axis and tooltip labels are rendered in the viewer's configured timezone —
  // the same one the range filters are written and read in. Formatting from the
  // browser's own zone (`getHours()`) put the two in different zones whenever
  // they disagreed, so the labels and the From/To fields described the same
  // window with times an offset apart, and a zoom looked like it had jumped.
  getDateParts(value) {
    const opts = {
      month: "short",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false
    };

    const tz = this.config?.timezone;
    if (tz) opts.timeZone = tz;

    let parts;
    try {
      parts = new Intl.DateTimeFormat("en-US", opts).formatToParts(new Date(value));
    } catch (_e) {
      // A zone name this browser does not know must not take the axis down with
      // it: an exception thrown inside a label formatter leaves the chart blank.
      delete opts.timeZone;
      parts = new Intl.DateTimeFormat("en-US", opts).formatToParts(new Date(value));
    }

    const get = (type) => parts.find(p => p.type === type)?.value || "";
    const hour = get("hour");

    return {
      month: get("month"),
      day: parseInt(get("day"), 10),
      // `hour12: false` renders midnight as "24" on some engines.
      hour: hour === "24" ? "00" : hour,
      minute: get("minute"),
      second: get("second")
    };
  },

  getTimeFormatter() {
    return (value) => {
      const resolution = this.config?.resolution;
      const d = this.getDateParts(value);

      if (resolution === "one_second" || resolution === "seconds") {
        return `${d.hour}:${d.minute}:${d.second}`;
      }
      if (resolution === "four_hours") return `${d.month} ${d.day} ${d.hour}:${d.minute}`;
      if (resolution === "days") return `${d.month} ${d.day}`;
      return `${d.hour}:${d.minute}`;
    };
  },

  getTooltipDateFormatter() {
    return (value) => {
      // A point is drawn at the CENTRE of its bucket, so that a bar covers the
      // minute it measures rather than starting at it. The tooltip names the
      // bucket, not the pixel, so floor it back: a 1-minute bucket otherwise
      // reads "09:57:30", a time nothing was ever measured at.
      const bucketMs = this.bucketMs();
      const start = bucketMs > 0 ? Math.floor(value / bucketMs) * bucketMs : value;
      const d = this.getDateParts(start);
      const resolution = this.config?.resolution;
      const clock =
        resolution === "one_second" || resolution === "seconds"
          ? `${d.hour}:${d.minute}:${d.second}`
          : `${d.hour}:${d.minute}`;

      return `${d.month} ${d.day}, ${clock}`;
    };
  },

  handleInit(config) {
    this.config = config;
    const graphType = this.chartKind(config.graph_type || "requests");

    // The span is captured once per window and then held: sliding the view
    // keeps this width, so a zoom or a range change is the only thing that
    // ever resizes it.
    const fromMs = new Date(config.from).getTime();
    const toMs = new Date(config.to).getTime();
    this.windowSpanMs = !isNaN(fromMs) && !isNaN(toMs) ? toMs - fromMs : 0;

    // Only a window that is meant to follow the wall clock ticks. Search
    // draws a fixed historical range and must never scroll, so this is
    // opt-in: an init without the flag pins the view where the server put it.
    this.live = !!config.live;

    // A frozen window must not scroll either: while paused the server draws
    // the range that ended at the pause anchor, and the tick leaves it be.
    this.paused = !!config.paused;

    // Recreate chart if graph type changed to ensure correct formatters
    if (this.chart && this.graphType !== graphType) {
      this.clearChart();
    }

    // Pushed events run after the patch that came with them, so the attribute
    // already describes this window. With nothing to draw, the overlay speaks
    // for it and no chart is made; the first push with data creates one.
    if (!this.chart) {
      this.graphType = graphType;
      if (!this.serverSaysEmpty()) this.initChart(graphType);
    } else {
      // Same graph type - clear stale data and update x-axis range for new search
      this.rawData = {};

      // The legend redraws from this. Left set, a toggle before the new
      // search's first batch lands would paint the previous search's points
      // across the new window.
      this.drawnSeries = null;
      this.updateTotal();

      // One update, not two: an axis change followed by a separate series
      // clear renders the old points across the new range first, which reads
      // as the chart lurching before it reloads.
      this.chart.updateOptions(
        {
          xaxis: this.buildXAxisConfig(),
          annotations: { points: [] },
          series: this.getSeriesConfig(graphType)
        },
        false,
        false
      );
    }
  },

  handleData(data) {
    const graphType = this.chartKind(data.graph_type || this.graphType || "requests");

    // A window the server calls empty is drawn by its overlay, not by us.
    if (this.serverSaysEmpty()) {
      this.clearChart();
      this.graphType = graphType;
      return;
    }

    if (!this.chart) {
      this.initChart(graphType);
    }

    this.trackProvisional(data.buckets, data.mode);

    // Skip animation for intermediate batches to avoid conflicting animations.
    // Only animate the final batch when has_more is false.
    this.redraw(
      this.transformDataForGraphType(graphType, data.buckets, data.mode),
      !data.has_more
    );
  },

  // Every update goes through here, and every update is exactly one render.
  // Painting the axis, the series and the markers in three separate calls
  // showed the old points spread across an already-widened axis before the
  // new bucket landed — the chart appeared to jump twice per append.
  redraw(series, animate = false) {
    if (!this.chart || !series) return;

    // Kept whole for the legend: a toggle redraws from it.
    this.drawnSeries = series;

    this.chart.updateOptions(
      {
        xaxis: this.buildXAxisConfig(),
        annotations: { points: this.pointAnnotations(series) },
        tooltip: this.tooltipConfig(this.graphType),
        series: this.withoutHiddenSeries(series)
      },
      false,
      animate
    );

    // After the update, so a legend toggle — which redraws through here —
    // is already in the hidden lists the total reads.
    this.updateTotal();
  },

  // A series hidden from the legend has to stay hidden when fresh data lands.
  // ApexCharts keeps two lists: a series whose axis is pinned with
  // `showAlways` (CPU's "Normal", "Ports") goes into
  // `ancillaryCollapsedSeriesIndices` so its axis stays up, every other one
  // into `collapsedSeriesIndices`. The legend toggle empties both, but an
  // update carrying `series` re-empties only the second
  // (Series.emptyCollapsedSeries), so the pinned series was drawn again on
  // the next append while its legend button still read hidden. The hook
  // empties that one itself; an empty series still leaves its axis standing.
  withoutHiddenSeries(series) {
    const hidden = this.chart?.w?.globals?.ancillaryCollapsedSeriesIndices || [];
    if (hidden.length === 0) return series;

    return series.map((s, i) => (hidden.includes(i) ? { ...s, data: [] } : s));
  },

  // The server may append the still-unflushed current minute so the chart and
  // the tiles agree. Those points are drawn hollow so they read as estimates.
  trackProvisional(buckets, mode) {
    if (mode === "replace" || !this.provisionalTimestamps) {
      this.provisionalTimestamps = new Set();
    }

    (buckets || []).forEach(b => {
      if (!b || !b.provisional) return;
      const t = this.snapToBucket(new Date(b.t).getTime());
      if (!isNaN(t)) this.provisionalTimestamps.add(t);
    });
  },

  // Hollow: a white centre inside a ring of the series colour. The ring needs
  // its own stroke width; as a discrete marker this inherited the chart-wide
  // 0 and drew a borderless white disc, which read as a hole in the line.
  provisionalPoints(series) {
    const stamps = this.provisionalTimestamps;
    const bucketMs = this.bucketMs();
    if (!stamps || stamps.size === 0 || !bucketMs) return [];

    const half = bucketMs / 2;
    const colors = this.colors[this.graphType] || this.colors.requests;
    const found = [];

    series.forEach((s, seriesIndex) => {
      (s.data || []).forEach(p => {
        if (p.y == null) return;
        if (!stamps.has(this.snapToBucket(p.x - half))) return;
        found.push({
          seriesIndex,
          x: p.x,
          y: p.y,
          fillColor: "#FFFFFF",
          strokeColor: colors[seriesIndex] || colors[0],
          strokeWidth: 2,
          size: 4
        });
      });
    });

    return found;
  },

  bucketMs() {
    const seconds = this.config && this.config.bucket_duration_seconds;
    return seconds ? seconds * 1000 : 0;
  },

  // Every timestamp that reaches `rawData` is floored to its bucket start, so
  // a provisional push (already minute-floored) and the flushed row that
  // supersedes it (whose snapshot_at carries fractional seconds) land on the
  // same key instead of becoming two neighbouring points.
  snapToBucket(ms) {
    const bucketMs = this.bucketMs();
    if (!bucketMs || isNaN(ms)) return ms;
    return Math.floor(ms / bucketMs) * bucketMs;
  },

  windowBounds() {
    if (!this.config) return null;

    const from = new Date(this.config.from).getTime();
    const to = new Date(this.config.to).getTime();
    if (isNaN(from) || isNaN(to) || to <= from) return null;

    return { from, to };
  },

  // Slide the window; never grow it. The axis min is pinned at load time, so
  // pushing only `max` forward widened the view by a bucket every minute and
  // re-laid out every bar in it. Moving both ends together keeps the span —
  // and therefore the bar geometry — constant.
  advanceWindowTo(bucketStart) {
    const bucketMs = this.bucketMs();
    const bounds = this.windowBounds();
    if (!bucketMs || !bounds) return false;

    const bucketEnd = bucketStart + bucketMs;
    if (bucketEnd <= bounds.to) return false;

    const span = this.windowSpanMs || bounds.to - bounds.from;
    const newFrom = bucketEnd - span;

    this.config.to = new Date(bucketEnd).toISOString();
    this.config.from = new Date(newFrom).toISOString();
    this.pruneRawData(newFrom - bucketMs);

    return true;
  },

  // Points that have scrolled off the left edge are never drawn again, and a
  // tab left open for hours would otherwise accumulate them forever.
  pruneRawData(cutoff) {
    Object.keys(this.rawData).forEach(slot => {
      const points = this.rawData[slot];
      if (Array.isArray(points)) {
        this.rawData[slot] = points.filter(p => p.x >= cutoff);
      }
    });

    if (this.provisionalTimestamps) {
      this.provisionalTimestamps.forEach(t => {
        if (t < cutoff) this.provisionalTimestamps.delete(t);
      });
    }
  },

  // Move the window on the wall clock, not on the arrival of data. A minute
  // with no traffic produces no snapshot and no broadcast, so without this the
  // chart stalls at the last bucket that happened to arrive.
  tickWindow() {
    if (!this.chart || !this.config || !this.live || this.paused) return;
    if (typeof document !== "undefined" && document.hidden) return;

    const bucketMs = this.bucketMs();
    if (!bucketMs) return;

    if (!this.advanceWindowTo(Math.floor(Date.now() / bucketMs) * bucketMs)) return;

    this.redraw(this.transformDataForGraphType(this.graphType, [], "append"));
  },

  // Used by metrics_tab for real-time streaming updates (not used by search)
  handleAppend(data) {
    const graphType = this.chartKind(data.graph_type || this.graphType || "requests");
    const bucket = data.bucket;

    if (!this.config || !bucket) {
      return;
    }

    // The chart is cleared while the window is empty, and the append that
    // ends that (the server flips has_data with it) has to bring it back.
    if (!this.chart) {
      if (this.serverSaysEmpty()) return;
      this.initChart(graphType);
    }

    const timestamp = new Date(bucket.t).getTime();
    if (isNaN(timestamp)) return;

    if (!this.provisionalTimestamps) this.provisionalTimestamps = new Set();

    const bucketStart = this.snapToBucket(timestamp);

    if (bucket.provisional) {
      // A live re-push of the still-growing current minute: drawn hollow so
      // it reads as an estimate. The same bucket is replaced on every push.
      this.provisionalTimestamps.add(bucketStart);
    } else {
      // The minute just landed in the database, so any provisional point for
      // it is superseded.
      this.provisionalTimestamps.delete(bucketStart);
    }

    // Only a window that follows the clock may be moved by an arriving point.
    // A pinned window — a custom range, and a zoom selection is one — stays
    // where the server put it: advancing it here dragged the axis back to now
    // on the very first live append after a zoom, scrolling the minutes the
    // operator had just selected off the left edge.
    //
    // Floor before moving the axis. A flushed row's snapshot_at carries
    // fractional seconds, so extending to the raw timestamp put the edge off
    // the bucket grid — and the next provisional push snapped it back, giving
    // two differently aligned axis jumps every minute.
    if (this.live && !this.paused) this.advanceWindowTo(bucketStart);

    // Appends go through the same merge-and-fill path as a load. Writing
    // straight into the rendered series left `rawData` behind, so the next
    // reload silently discarded every appended minute, and skipping the fill
    // let quiet minutes open uneven gaps that changed the bar width.
    this.redraw(this.transformDataForGraphType(graphType, [bucket], "append"));
  },

  transformDataForGraphType(graphType, buckets, mode) {
    switch (graphType) {
      case "requests":
        return this.transformRequestsData(buckets, mode, "Requests");
      case "messages":
        return this.transformRequestsData(buckets, mode, "Messages");
      case "errors":
        return this.transformRequestsData(buckets, mode, "Errors");
      case "sessions":
        return this.transformRequestsData(buckets, mode, "Sessions");
      case "connections":
        return this.transformRequestsData(buckets, mode, "Connections");
      case "transfer_bytes":
        return this.transformSeriesData(
          buckets,
          mode,
          ["sent", "received"],
          ["Sent", "Received"],
          graphType
        );
      case "error_directions":
        return this.transformSeriesData(
          buckets,
          mode,
          ["upstream", "client_handshake"],
          ["Upstream", "Client"],
          graphType
        );
      case "executions":
        return this.transformSeriesData(
          buckets,
          mode,
          ["succeeded", "failed"],
          ["Succeeded", "Failed"],
          graphType
        );
      case "requests_per_sec":
        return this.transformRequestsPerSecData(buckets, mode);
      case "status_codes":
        return this.transformStatusCodesData(buckets, mode);
      case "response_time":
        return this.transformResponseTimeData(buckets, mode);
      case "step_reductions":
        return this.transformSeriesData(
          buckets,
          mode,
          ["avg", "p95", "max"],
          ["Average", "P95", "Max"],
          graphType
        );
      case "ssl_handshake":
        return this.transformSeriesData(
          buckets,
          mode,
          ["avg", "p95", "upstream_avg", "upstream_p95"],
          ["Client avg", "Client P95", "Upstream avg", "Upstream P95"],
          graphType
        );
      case "proxy_overhead":
        return this.transformProxyOverheadData(buckets, mode);
      case "pipeline_cost":
        return this.transformPipelineCostData(buckets, mode);
      case "errors_refusals":
        return this.transformPairData(
          buckets,
          mode,
          ["errors_5xx", "refusals"],
          ["5xx Responses", "Front-door Refusals"],
          graphType
        );
      case "websocket_throughput":
        return this.transformPairData(
          buckets,
          mode,
          ["messages_per_sec", "bytes_per_sec"],
          ["Messages/sec", "Bytes/sec"],
          graphType
        );
      case "recording_depth":
        return this.transformRecordingDepthData(buckets, mode);
      case "queue_pressure":
        return this.transformSeriesData(
          buckets,
          mode,
          ["inbound", "outbound_http1", "outbound_http2_streams", "db_main", "db_traffic"],
          [
            "Inbound",
            "Outbound HTTP/1.1",
            "Outbound HTTP/2 streams",
            "Database",
            "Recording database"
          ],
          graphType
        );
      case "pools":
        return this.transformSeriesData(
          buckets,
          mode,
          ["http1_live", "http1_registered", "http2_live", "http2_registered"],
          ["HTTP/1.1 live", "HTTP/1.1 registered", "HTTP/2 live", "HTTP/2 registered"],
          graphType
        );
      case "stream_budget":
        return this.transformSeriesData(
          buckets,
          mode,
          ["active", "budget", "initial"],
          ["Active streams", "Budget", "Starting budget"],
          graphType
        );
      case "memory_window":
        return this.transformSeriesData(
          buckets,
          mode,
          ["memory_available", "h2_window"],
          ["RAM available", "H2 window"],
          graphType
        );
      case "held_memory":
        return this.transformSeriesData(
          buckets,
          mode,
          ["held", "limit", "waiting", "refused"],
          ["Held", "Limit", "Waiting", "Refused"],
          graphType
        );
      case "cpu":
        return this.transformSeriesData(
          buckets,
          mode,
          ["normal", "dirty_cpu", "dirty_io", "load_per_core"],
          ["Normal", "Dirty CPU", "Dirty IO", "Load / core"],
          graphType
        );
      case "reductions":
        return this.transformSeriesData(
          buckets,
          mode,
          ["per_second", "per_request"],
          ["Reductions / sec", "Per request"],
          graphType
        );
      case "beam_memory":
        return this.transformSeriesData(
          buckets,
          mode,
          ["total", "processes", "binary", "ets"],
          ["Total", "Processes", "Binary", "ETS"],
          graphType
        );
      case "ports_processes":
        return this.transformSeriesData(
          buckets,
          mode,
          ["ports", "sockets", "processes"],
          ["Ports", "Sockets", "Processes"],
          graphType
        );
      case "body_size":
        return this.transformBodySizeData(buckets, mode);
      case "bytes":
        return this.transformBytesData(buckets, mode);
      default:
        return this.transformRequestsData(buckets, mode, "Requests");
    }
  },

  // Merge new raw points into an existing raw series and sort ascending by timestamp.
  // Batches arrive newest→oldest, so the sort is the critical step here.
  // A point at an x already present REPLACES it. The metrics tab relies on that:
  // a flushed minute is sent merged across nodes, and sent again on the next
  // flush to pick up a node that flushed it later; the provisional current
  // minute is re-pushed every few seconds.
  mergePoints(existing, newPoints) {
    // x is validated to skip malformed timestamps; y is intentionally allowed to be null
    // (ApexCharts renders null y as a gap, which is correct for sparse response-time buckets)
    const map = new Map((existing || []).map(p => [p.x, p.y]));
    newPoints.forEach(p => { if (p.x != null && !isNaN(p.x)) map.set(p.x, p.y); });
    return Array.from(map.entries(), ([x, y]) => ({ x, y })).sort((a, b) => a.x - b.x);
  },

  transformRequestsData(buckets, mode, name = "Requests") {
    const newPoints = buckets.map(b => ({ x: this.snapToBucket(new Date(b.t).getTime()), y: b.count }));

    if (mode === "replace") {
      this.rawData = { s0: this.mergePoints([], newPoints) };
    } else {
      this.rawData.s0 = this.mergePoints(this.rawData.s0, newPoints);
    }

    return [{ name, data: this.fillEmptyBuckets(this.rawData.s0) }];
  },

  // Used by metrics_tab; not wired to search graph types
  transformRequestsPerSecData(buckets, mode) {
    const s0 = [], s1 = [];
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      s0.push({ x: t, y: b.avg || 0 });
      s1.push({ x: t, y: b.peak || 0 });
    });

    if (mode === "replace") {
      this.rawData = { s0: this.mergePoints([], s0), s1: this.mergePoints([], s1) };
    } else {
      this.rawData.s0 = this.mergePoints(this.rawData.s0, s0);
      this.rawData.s1 = this.mergePoints(this.rawData.s1, s1);
    }

    return [
      { name: "Avg Req/sec", data: this.fillEmptyBuckets(this.rawData.s0, 0) },
      { name: "Peak Req/sec", data: this.fillEmptyBuckets(this.rawData.s1, 0) }
    ];
  },

  transformStatusCodesData(buckets, mode) {
    const s0 = [], s1 = [], s2 = [], s3 = [];
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      s0.push({ x: t, y: b.status_2xx || 0 });
      s1.push({ x: t, y: b.status_3xx || 0 });
      s2.push({ x: t, y: b.status_4xx || 0 });
      s3.push({ x: t, y: b.status_5xx || 0 });
    });

    if (mode === "replace") {
      this.rawData = {
        s0: this.mergePoints([], s0),
        s1: this.mergePoints([], s1),
        s2: this.mergePoints([], s2),
        s3: this.mergePoints([], s3)
      };
    } else {
      this.rawData.s0 = this.mergePoints(this.rawData.s0, s0);
      this.rawData.s1 = this.mergePoints(this.rawData.s1, s1);
      this.rawData.s2 = this.mergePoints(this.rawData.s2, s2);
      this.rawData.s3 = this.mergePoints(this.rawData.s3, s3);
    }

    return [
      { name: "2xx", data: this.fillEmptyBuckets(this.rawData.s0, 0) },
      { name: "3xx", data: this.fillEmptyBuckets(this.rawData.s1, 0) },
      { name: "4xx", data: this.fillEmptyBuckets(this.rawData.s2, 0) },
      { name: "5xx", data: this.fillEmptyBuckets(this.rawData.s3, 0) }
    ];
  },

  transformResponseTimeData(buckets, mode) {
    const s0 = [], s1 = [], s2 = [];
    const gap = this.gapValueFor("response_time");
    // Server sends response times in microseconds, as response_time_us stores them
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      // `?? gap`, not `|| 0`: the server sends null for a minute it never
      // measured, and coercing that to 0 is what drew the 0µs floor.
      s0.push({ x: t, y: b.avg ?? gap });
      s1.push({ x: t, y: b.p95 ?? gap });
      s2.push({ x: t, y: b.max ?? gap });
    });

    if (mode === "replace") {
      this.rawData = {
        s0: this.mergePoints([], s0),
        s1: this.mergePoints([], s1),
        s2: this.mergePoints([], s2)
      };
    } else {
      this.rawData.s0 = this.mergePoints(this.rawData.s0, s0);
      this.rawData.s1 = this.mergePoints(this.rawData.s1, s1);
      this.rawData.s2 = this.mergePoints(this.rawData.s2, s2);
    }

    return [
      { name: "Average", data: this.fillEmptyBuckets(this.rawData.s0, gap) },
      { name: "P95", data: this.fillEmptyBuckets(this.rawData.s1, gap) },
      { name: "Max", data: this.fillEmptyBuckets(this.rawData.s2, gap) }
    ];
  },

  // Two-series metrics series (metrics_tab only): TLS handshake, errors vs
  // refusals, and WebSocket throughput all share this shape.
  transformPairData(buckets, mode, fields, names, graphType) {
    return this.transformSeriesData(buckets, mode, fields, names, graphType);
  },

  // Any number of series, one bucket field each.
  transformSeriesData(buckets, mode, fields, names, graphType) {
    const points = fields.map(() => []);
    const gap = this.gapValueFor(graphType);

    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      // A bucket that exists but carries no value for this field is the same
      // statement as a bucket that is not there at all, so it gets the same
      // answer: a gap for the timed series, a zero for the counted ones.
      fields.forEach((field, i) => points[i].push({ x: t, y: b[field] ?? gap }));
    });

    const slots = fields.map((_f, i) => `s${i}`);

    if (mode === "replace") {
      this.rawData = {};
      slots.forEach((slot, i) => {
        this.rawData[slot] = this.mergePoints([], points[i]);
      });
    } else {
      slots.forEach((slot, i) => {
        this.rawData[slot] = this.mergePoints(this.rawData[slot], points[i]);
      });
    }

    return names.map((name, i) => ({
      name,
      data: this.fillEmptyBuckets(this.rawData[slots[i]], gap)
    }));
  },

  // Used by metrics_tab; not wired to search graph types.
  // Three average lines; the p95 of each stage is kept beside them, keyed by
  // bucket start, for the tooltip — a p95 line per stage would double the
  // chart for a number the reader only wants on hover.
  transformProxyOverheadData(buckets, mode) {
    if (mode === "replace" || !this.overheadP95) this.overheadP95 = new Map();
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      if (t != null && !isNaN(t)) {
        this.overheadP95.set(t, [b.auth_p95 ?? null, b.pipelines_p95 ?? null, b.tests_p95 ?? null]);
      }
    });

    return this.transformSeriesData(
      buckets,
      mode,
      ["auth", "pipelines", "tests"],
      ["Authentication", "Pipelines", "Test matching"],
      "proxy_overhead"
    );
  },

  // Used by metrics_tab; not wired to search graph types.
  // As proxy_overhead: an average line per part, each part's p95 kept for
  // the tooltip. Outbound is within Request and Response, not added to them. It shares `overheadP95`: only one graph is drawn at a time, and
  // switching graphs replaces the data.
  transformPipelineCostData(buckets, mode) {
    if (mode === "replace" || !this.overheadP95) this.overheadP95 = new Map();
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      if (t != null && !isNaN(t)) {
        this.overheadP95.set(t, [
          b.match_p95 ?? null,
          b.request_p95 ?? null,
          b.response_p95 ?? null,
          b.outbound_p95 ?? null
        ]);
      }
    });

    return this.transformSeriesData(
      buckets,
      mode,
      ["match", "request", "response", "outbound"],
      ["Match", "Request", "Response", "Outbound"],
      "pipeline_cost"
    );
  },

  // Used by metrics_tab; not wired to search graph types.
  // One series per recording buffer — a single backed-up queue has to stay
  // visible rather than being averaged away by the quiet ones.
  transformRecordingDepthData(buckets, mode) {
    const fields = ["exchange", "connection", "ws_message", "ws_session", "test_execution"];
    const names = [
      "HTTP exchanges",
      "Connections",
      "WebSocket messages",
      "WebSocket sessions",
      "Test executions"
    ];
    return this.transformSeriesData(buckets, mode, fields, names, "recording_depth");
  },

  transformBodySizeData(buckets, mode) {
    const s0 = [], s1 = [], s2 = [], s3 = [];
    buckets.forEach(b => {
      const t = this.snapToBucket(new Date(b.t).getTime());
      s0.push({ x: t, y: b.request_size || 0 });
      s1.push({ x: t, y: b.response_size || 0 });
      s2.push({ x: t, y: b.max_request_size || 0 });
      s3.push({ x: t, y: b.max_response_size || 0 });
    });

    if (mode === "replace") {
      this.rawData = {
        s0: this.mergePoints([], s0),
        s1: this.mergePoints([], s1),
        s2: this.mergePoints([], s2),
        s3: this.mergePoints([], s3)
      };
    } else {
      this.rawData.s0 = this.mergePoints(this.rawData.s0, s0);
      this.rawData.s1 = this.mergePoints(this.rawData.s1, s1);
      this.rawData.s2 = this.mergePoints(this.rawData.s2, s2);
      this.rawData.s3 = this.mergePoints(this.rawData.s3, s3);
    }

    return [
      { name: "Avg Request", data: this.fillEmptyBuckets(this.rawData.s0, 0) },
      { name: "Avg Response", data: this.fillEmptyBuckets(this.rawData.s1, 0) },
      { name: "Max Request", data: this.fillEmptyBuckets(this.rawData.s2, 0) },
      { name: "Max Response", data: this.fillEmptyBuckets(this.rawData.s3, 0) }
    ];
  },

  // WebSocket message payload bytes per bucket: `{t, avg, max, total}`. A
  // missing value fills with 0 (gapValueFor's default), as body_size does —
  // an empty bucket really did carry 0 bytes — so the three lines stay
  // continuous across quiet minutes.
  transformBytesData(buckets, mode) {
    return this.transformSeriesData(
      buckets,
      mode,
      ["avg", "max", "total"],
      ["Avg payload", "Max payload", "Total payload"],
      "bytes"
    );
  },

  /**
   * Pad a raw series across the whole configured window.
   *
   * Every render emits a point for every bucket in the window, so the point
   * count and the spacing never change as data arrives. That matters more
   * than it sounds: ApexCharts derives bar width from the smallest gap
   * between points and then offsets the entire numeric axis by half a bar
   * (`barPadForNumericAxis`), so a ragged series re-lays the whole plot out
   * sideways every time a bucket lands.
   *
   * An empty series still returns nothing, so the chart keeps its "No data in
   * this window" state instead of autoscaling an all-zero series to a
   * meaningless 0–2 axis labelled in µs.
   *
   * A missing bucket is filled with `defaultValue`, and that value is the whole
   * judgement: `gapValueFor` gives 0 to the count-shaped series and null to the
   * value-shaped ones. A tenant's snapshot row is only written for minutes that
   * had samples, so "no row" means "this tenant served nothing that minute" —
   * which is zero requests, not an unknown number of them. Latency is the other
   * way round: nothing was measured, so null (a gap) is the only honest answer.
   *
   * There used to be a run-length rule here that blanked any quiet stretch
   * longer than three buckets, meaning to tell a proxy restart from an idle
   * minute. It cannot: both look identical in a tenant's rows, and it was the
   * common case — a quiet tenant — that came out wrong, as a line that simply
   * stopped.
   *
   * Points sit half a bucket past the bucket start so bars visually span
   * bucket_start to bucket_end instead of being centered on bucket_start.
   *
   * @param {Array} dataWithCounts - Array of {x: timestamp, y: value} objects
   * @param {number|null} defaultValue - Value for short in-between gaps
   */
  fillEmptyBuckets(dataWithCounts, defaultValue = 0) {
    const points = (dataWithCounts || []).filter(p => p && p.x != null && !isNaN(p.x));

    // No real buckets: render nothing rather than a fabricated flat window.
    if (points.length === 0) return [];

    const bucketMs = this.bucketMs();
    if (!bucketMs) return points;

    const halfBucketMs = bucketMs / 2;

    const dataMap = new Map();
    points.forEach(point => {
      dataMap.set(Math.floor(point.x / bucketMs) * bucketMs, point.y);
    });

    const range = this.fillRange(dataMap, bucketMs);
    const filled = [];

    for (let t = range.start; t <= range.end; t += bucketMs) {
      filled.push({
        x: t + halfBucketMs,
        y: dataMap.has(t) ? dataMap.get(t) : defaultValue
      });
    }

    // A window whose every bucket is null measured nothing at all, which is
    // the same statement as having no buckets — so say so the same way. Left
    // as points it draws no line and no marker, but it is still a non-empty
    // series, so the chart skips its "No data" state and autoscales the axis
    // to a range it invented: an empty latency graph labelled 0µs to 1.00s.
    if (filled.every(p => p.y === null)) return [];

    return filled;
  },

  // The window the padding covers: the configured range when it is sane, the
  // data's own extent otherwise. A very wide window at a fine resolution would
  // emit tens of thousands of points, so it falls back too.
  fillRange(dataMap, bucketMs) {
    const times = Array.from(dataMap.keys()).sort((a, b) => a - b);
    const dataRange = { start: times[0], end: times[times.length - 1] };

    const bounds = this.windowBounds();
    if (!bounds) return dataRange;

    const start = Math.floor(bounds.from / bucketMs) * bucketMs;
    const end = Math.floor((bounds.to - 1) / bucketMs) * bucketMs;
    if (end < start) return dataRange;

    if (Math.round((end - start) / bucketMs) + 1 > this.MAX_WINDOW_BUCKETS) {
      return dataRange;
    }

    // Data outside the configured window (a provisional bucket pushed just
    // past `to`) still has to be drawn, or it would vanish until the next tick.
    return {
      start: Math.min(start, dataRange.start),
      end: Math.max(end, dataRange.end)
    };
  },

  handleLoading(state) {
    // Could show/hide loading indicator
    // For now, the component handles loading state via assigns
  },

  handleError(error) {
    console.error("Timeline error:", error.message);
    // Could show error message in chart area
  },

  handleToggleSeries(detail) {
    if (!this.chart) return;

    const { series, label } = detail;

    // Toggle series visibility in ApexCharts (by series name)
    this.chart.toggleSeries(label);

    // Redraw from the whole series. An update records the data it carries as
    // what a hidden series is restored to, and redraw sends a pinned hidden
    // series empty, so a series shown again comes back with nothing until data
    // is sent again; this sends it now. The dots follow in the same render:
    // pointAnnotations drops those of the series just hidden.
    if (this.drawnSeries) this.redraw(this.drawnSeries);

    // Update legend button visual state
    // Find the button that triggered this (by data-series attribute)
    const footer = this.el.closest('.bg-white, .dark\\:bg-gray-800')?.querySelector('.border-t');
    if (footer) {
      const button = footer.querySelector(`button[data-series="${series}"]`);
      if (button) {
        button.classList.toggle('series-hidden');
      }
    }
  }
};

export default TimelineChart;
