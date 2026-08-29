/**
 * TimelineChart Hook
 *
 * Renders an interactive timeline chart using ApexCharts.
 * Supports:
 * - Multiple graph types (requests, status_codes, response_time, body_size)
 * - Progressive data loading
 * - Click-and-drag zoom selection (ApexCharts built-in)
 * - Dark/light theme switching
 */
import ApexCharts from "apexcharts";

const TimelineChart = {
  chart: null,
  config: null,
  rawData: {},   // accumulated raw {x, y} points keyed by series index
  graphType: "requests",
  provisionalTimestamps: null,  // bucket starts that are not yet flushed to the DB

  // A run of missing buckets longer than this is a hole in the data (a proxy
  // restart, a stopped node) rather than a quiet minute, and is drawn as a
  // gap instead of being filled in.
  MAX_FILL_BUCKETS: 3,

  // Color schemes for different graph types
  colors: {
    requests: ["#3B82F6"],  // Blue
    requests_per_sec: ["#3B82F6", "#EF4444"],  // Blue (avg), Red (peak)
    status_codes: ["#10B981", "#3B82F6", "#F59E0B", "#EF4444"],  // Green, Blue, Yellow, Red (2xx, 3xx, 4xx, 5xx)
    response_time: ["#10B981", "#F59E0B", "#EF4444"],  // Green (avg), Amber (p95), Red (max)
    // Inbound (client) then upstream, avg before p95 in each pair.
    ssl_handshake: ["#10B981", "#F59E0B", "#3B82F6", "#8B5CF6"],  // Green/Amber (client avg,p95), Blue/Violet (upstream avg,p95)
    errors_refusals: ["#EF4444", "#F59E0B"],  // Red (5xx), Amber (refusals)
    websocket_throughput: ["#3B82F6", "#8B5CF6"],  // Blue (messages/sec), Violet (bytes/sec)
    // One line per recording buffer, in @recording_buffers order.
    recording_depth: ["#3B82F6", "#8B5CF6", "#06B6D4", "#F59E0B"],  // Blue (exchanges), Violet (WS messages), Cyan (WS sessions), Amber (test executions)
    body_size: ["#06B6D4", "#F97316", "#8B5CF6", "#EC4899"]  // Cyan (avg req), Orange (avg resp), Purple (max req), Pink (max resp)
  },

  mounted() {
    // Subscribe to server events
    this.handleEvent("timeline:init", (config) => this.handleInit(config));
    this.handleEvent("timeline:data", (data) => this.handleData(data));
    // timeline:append is used by metrics_tab (real-time streaming); search uses timeline:data
    this.handleEvent("timeline:append", (data) => this.handleAppend(data));
    this.handleEvent("timeline:loading", (state) => this.handleLoading(state));
    this.handleEvent("timeline:error", (error) => this.handleError(error));

    // Listen for legend toggle events from the DOM
    this.el.addEventListener("timeline:toggle-series", (e) => {
      this.handleToggleSeries(e.detail);
    });
  },

  updated() {
    // Handle DOM updates if needed
  },

  destroyed() {
    // Cleanup chart instance
    if (this.chart) {
      this.chart.destroy();
      this.chart = null;
    }
  },

  getChartType(graphType) {
    switch (graphType) {
      case "requests":
        return "bar";
      case "requests_per_sec":
        return "line";  // Line chart to show both avg and peak
      case "status_codes":
        return "bar";
      case "response_time":
      case "ssl_handshake":
      case "errors_refusals":
      case "websocket_throughput":
      case "recording_depth":
        return "line";
      case "body_size":
        return "line";
      default:
        return "bar";
    }
  },

  // Series whose missing minutes mean "nothing was measured" rather than
  // "zero happened". A latency of 0μs is a lie; a request count of 0 is a
  // fact, so only the value-shaped series gap-fill with null.
  gapValueFor(graphType) {
    switch (graphType) {
      case "response_time":
      case "ssl_handshake":
      case "recording_depth":
        return null;
      default:
        return 0;
    }
  },

  getSeriesConfig(graphType) {
    switch (graphType) {
      case "requests":
        return [{ name: "Requests", data: [] }];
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
          { name: "WebSocket messages", data: [] },
          { name: "WebSocket sessions", data: [] },
          { name: "Test executions", data: [] }
        ];
      case "body_size":
        return [
          { name: "Avg Request", data: [] },
          { name: "Avg Response", data: [] },
          { name: "Max Request", data: [] },
          { name: "Max Response", data: [] }
        ];
      default:
        return [{ name: "Requests", data: [] }];
    }
  },

  getTooltipFormatter(graphType) {
    switch (graphType) {
      case "requests":
        return (val) => `${val} requests`;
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
      case "body_size":
        return (val) => this.formatBytes(val);
      default:
        return (val) => val;
    }
  },

  formatBytes(bytes) {
    if (bytes == null || isNaN(bytes)) return '—';
    if (bytes === 0) return '0 B';
    const k = 1024;
    const sizes = ['B', 'KB', 'MB', 'GB'];
    const i = Math.floor(Math.log(bytes) / Math.log(k));
    return parseFloat((bytes / Math.pow(k, i)).toFixed(1)) + ' ' + sizes[i];
  },

  formatMicroseconds(us) {
    if (us == null || isNaN(us)) return '—';
    if (us === 0) return '0μs';
    if (us < 1000) return Math.round(us) + 'μs';
    if (us < 1000000) return (us / 1000).toFixed(1) + 'ms';
    return (us / 1000000).toFixed(2) + 's';
  },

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

  getYAxisFormatter(graphType) {
    switch (graphType) {
      case "body_size":
        return (val) => this.formatBytes(val);
      case "response_time":
      case "ssl_handshake":
        return (val) => this.formatMicroseconds(val);
      case "requests_per_sec":
        return (val) => this.rateAxisLabel(val);
      default:
        return (val) => this.integerAxisLabel(val);
    }
  },

  // WebSocket throughput charts two different units at once, so it gets a
  // second (opposite) axis instead of squashing bytes/sec and messages/sec
  // onto one scale.
  getYAxisConfig(graphType) {
    const labelStyle = { colors: "#9CA3AF", fontSize: "10px" };

    if (graphType === "websocket_throughput") {
      return [
        {
          seriesName: "Messages/sec",
          min: 0,
          labels: {
            show: true,
            style: labelStyle,
            formatter: (val) => this.rateAxisLabel(val)
          }
        },
        {
          seriesName: "Bytes/sec",
          opposite: true,
          min: 0,
          labels: { show: true, style: labelStyle, formatter: (val) => this.formatBytes(val) }
        }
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
    const isStackedBar = graphType === "status_codes";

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
          selection: function(chartContext, { xaxis }) {
            if (xaxis && xaxis.min && xaxis.max) {
              // ApexCharts bug: bar charts report wrong selection coordinates
              // We need to correct using barPadForNumericAxis
              // See: https://github.com/apexcharts/apexcharts.js/issues/2718
              const barPad = chartContext.w.globals.barPadForNumericAxis || 0;
              const correctedMin = xaxis.min + barPad;
              const correctedMax = xaxis.max + barPad;

              const selectedFrom = new Date(correctedMin).toISOString();
              const selectedTo = new Date(correctedMax).toISOString();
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
      stroke: chartType === "line" ? {
        curve: 'smooth',
        width: 2
      } : {},
      xaxis: this.buildXAxisConfig(),
      yaxis: this.getYAxisConfig(graphType),
      colors: this.colors[graphType] || this.colors.requests,
      dataLabels: { enabled: false },
      // An empty window says so, rather than autoscaling an all-zero series
      // to a meaningless 0–2 axis (the "0–2μs latency" defect).
      noData: {
        text: "No data in this window",
        align: "center",
        verticalAlign: "middle",
        style: { color: "#9CA3AF", fontSize: "12px" }
      },
      legend: {
        show: false  // Legend shown in footer instead
      },
      tooltip: {
        x: { format: "MMM dd, HH:mm:ss" },
        theme: "dark",
        y: {
          formatter: this.getTooltipFormatter(graphType)
        }
      },
      grid: {
        borderColor: "#374151",
        strokeDashArray: 3,
        xaxis: { lines: { show: false } },
        yaxis: { lines: { show: true } }
      },
      series: this.getSeriesConfig(graphType)
    };

    // Create chart instance
    this.chart = new ApexCharts(this.el, options);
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

  getTimeFormat() {
    if (!this.config) return "HH:mm";

    const resolution = this.config.resolution;
    if (resolution === "one_second") return "HH:mm:ss";
    if (resolution === "seconds") return "HH:mm:ss";
    if (resolution === "minutes") return "HH:mm";
    if (resolution === "quarter_hours") return "HH:mm";
    if (resolution === "hours") return "HH:mm";
    if (resolution === "four_hours") return "MMM dd HH:mm";
    if (resolution === "days") return "MMM dd";
    return "HH:mm";
  },

  getTimeFormatter() {
    const resolution = this.config?.resolution;

    return (value) => {
      const date = new Date(value);
      const hours = date.getHours().toString().padStart(2, '0');
      const mins = date.getMinutes().toString().padStart(2, '0');
      const secs = date.getSeconds().toString().padStart(2, '0');
      const day = date.getDate();
      const month = date.toLocaleString('en-US', { month: 'short' });

      if (resolution === "one_second") return `${hours}:${mins}:${secs}`;
      if (resolution === "seconds") return `${hours}:${mins}:${secs}`;
      if (resolution === "minutes") return `${hours}:${mins}`;
      if (resolution === "quarter_hours") return `${hours}:${mins}`;
      if (resolution === "hours") return `${hours}:${mins}`;
      if (resolution === "four_hours") return `${month} ${day} ${hours}:${mins}`;
      if (resolution === "days") return `${month} ${day}`;
      return `${hours}:${mins}`;
    };
  },

  handleInit(config) {
    this.config = config;
    const graphType = config.graph_type || "requests";

    // Recreate chart if graph type changed to ensure correct formatters
    if (this.chart && this.graphType !== graphType) {
      this.chart.destroy();
      this.chart = null;
      this.rawData = {};
    }

    if (!this.chart) {
      this.initChart(graphType);
    } else {
      // Same graph type - clear stale data and update x-axis range for new search
      this.rawData = {};
      this.chart.updateOptions({ xaxis: this.buildXAxisConfig() });

      // Clear the series so old data doesn't flash while new batches load
      const emptySeries = this.getSeriesConfig(graphType);
      this.chart.updateSeries(emptySeries, false);
    }
  },

  handleData(data) {
    const graphType = data.graph_type || this.graphType || "requests";

    if (!this.chart) {
      this.initChart(graphType);
    }

    this.trackProvisional(data.buckets, data.mode);

    const series = this.transformDataForGraphType(graphType, data.buckets, data.mode);

    // Skip animation for intermediate batches to avoid conflicting animations.
    // Only animate the final batch when has_more is false.
    this.chart.updateSeries(series, !data.has_more);
    this.applyProvisionalMarkers(series);
  },

  // The server may append the still-unflushed current minute so the chart and
  // the tiles agree. Those points are drawn hollow so they read as estimates.
  trackProvisional(buckets, mode) {
    if (mode === "replace" || !this.provisionalTimestamps) {
      this.provisionalTimestamps = new Set();
    }

    (buckets || []).forEach(b => {
      if (!b || !b.provisional) return;
      const t = new Date(b.t).getTime();
      if (!isNaN(t)) this.provisionalTimestamps.add(t);
    });
  },

  applyProvisionalMarkers(series) {
    if (!this.chart) return;

    const stamps = this.provisionalTimestamps;
    const bucketMs = this.bucketMs();
    const half = bucketMs / 2;
    const discrete = [];

    if (stamps && stamps.size > 0 && bucketMs > 0) {
      const colors = this.colors[this.graphType] || this.colors.requests;

      series.forEach((s, seriesIndex) => {
        (s.data || []).forEach((p, dataPointIndex) => {
          const bucketStart = Math.floor((p.x - half) / bucketMs) * bucketMs;
          if (!stamps.has(bucketStart)) return;
          discrete.push({
            seriesIndex,
            dataPointIndex,
            fillColor: "#FFFFFF",
            strokeColor: colors[seriesIndex] || colors[0],
            size: 5
          });
        });
      });
    }

    this.chart.updateOptions({ markers: { discrete } }, false, false);
  },

  bucketMs() {
    const seconds = this.config && this.config.bucket_duration_seconds;
    return seconds ? seconds * 1000 : 0;
  },

  // Used by metrics_tab for real-time streaming updates (not used by search)
  handleAppend(data) {
    // Efficiently append a single data point without reloading everything
    const graphType = data.graph_type || this.graphType || "requests";
    const bucket = data.bucket;

    if (!this.chart || !bucket) {
      return;
    }

    const timestamp = new Date(bucket.t).getTime();
    if (isNaN(timestamp)) return;

    if (!this.provisionalTimestamps) this.provisionalTimestamps = new Set();

    // Stamps are keyed by bucket START. Provisional pushes arrive already
    // minute-floored, but a flushed row's snapshot_at carries fractional
    // seconds (now − elapsed) — without flooring, its delete would miss the
    // stamp and the settled minute would stay drawn as an estimate forever.
    const flooredMs = this.bucketMs();
    const bucketStart = flooredMs
      ? Math.floor(timestamp / flooredMs) * flooredMs
      : timestamp;

    if (bucket.provisional) {
      // A live re-push of the still-growing current minute: drawn hollow so
      // it reads as an estimate. The same bucket is replaced on every push.
      this.provisionalTimestamps.add(bucketStart);
    } else {
      // The minute just landed in the database, so any provisional point for
      // it is superseded.
      this.provisionalTimestamps.delete(bucketStart);
    }

    // The axis range was fixed at load time; without extending it, appended
    // buckets fall past `max` and silently stop rendering once the wall
    // clock rolls on.
    this.extendAxisTo(timestamp);

    const newSeries = this.appendMultiSeries(
      this.bucketValues(graphType, bucket).map(y => ({ x: timestamp, y }))
    );
    if (newSeries) this.applyProvisionalMarkers(newSeries);
  },

  extendAxisTo(bucketStart) {
    if (!this.chart || !this.config || !this.config.to) return;

    const bucketEnd = bucketStart + this.bucketMs();
    const axisMax = new Date(this.config.to).getTime();
    if (isNaN(axisMax) || bucketEnd <= axisMax) return;

    this.config.to = new Date(bucketEnd).toISOString();
    this.chart.updateOptions({ xaxis: { max: bucketEnd } }, false, false);
  },

  bucketValues(graphType, b) {
    switch (graphType) {
      case "requests_per_sec":
        return [b.avg || 0, b.peak || 0];
      case "response_time":
        return [b.avg || 0, b.p95 || 0, b.max || 0];
      case "ssl_handshake":
        return [b.avg || 0, b.p95 || 0, b.upstream_avg || 0, b.upstream_p95 || 0];
      case "errors_refusals":
        return [b.errors_5xx || 0, b.refusals || 0];
      case "websocket_throughput":
        return [b.messages_per_sec || 0, b.bytes_per_sec || 0];
      case "recording_depth":
        return [
          b.exchange || 0,
          b.ws_message || 0,
          b.ws_session || 0,
          b.test_execution || 0
        ];
      default:
        return [b.count || 0];
    }
  },

  appendMultiSeries(points) {
    // Append points to a chart, replacing any existing point in the same
    // bucket (a fresher provisional estimate, or the flushed minute that
    // supersedes it). Returns the new series so markers can be re-applied.
    if (!this.chart || this.chart.w.config.series.length < points.length) return null;

    const bucketMs = this.bucketMs();
    const half = bucketMs / 2;

    const newSeries = this.chart.w.config.series.map((series, idx) => {
      const point = points[idx];
      if (!point) return series;

      const target = bucketMs
        ? Math.floor(point.x / bucketMs) * bucketMs + half
        : point.x;

      const kept = (series.data || []).filter(p => p.x !== target);
      const newData = [...kept, { x: target, y: point.y }].sort((a, b) => a.x - b.x);
      return { ...series, data: newData };
    });

    this.chart.updateSeries(newSeries);
    return newSeries;
  },

  transformDataForGraphType(graphType, buckets, mode) {
    switch (graphType) {
      case "requests":
        return this.transformRequestsData(buckets, mode, "Requests");
      case "requests_per_sec":
        return this.transformRequestsPerSecData(buckets, mode);
      case "status_codes":
        return this.transformStatusCodesData(buckets, mode);
      case "response_time":
        return this.transformResponseTimeData(buckets, mode);
      case "ssl_handshake":
        return this.transformSeriesData(
          buckets,
          mode,
          ["avg", "p95", "upstream_avg", "upstream_p95"],
          ["Client avg", "Client P95", "Upstream avg", "Upstream P95"],
          graphType
        );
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
      case "body_size":
        return this.transformBodySizeData(buckets, mode);
      default:
        return this.transformRequestsData(buckets, mode, "Requests");
    }
  },

  // Merge new raw points into an existing raw series and sort ascending by timestamp.
  // Batches arrive newest→oldest, so the sort is the critical step here.
  // The Map de-duplication by x is a safety net — each bucket has a unique bucket_start
  // by construction, so in practice no point is ever overwritten.
  mergePoints(existing, newPoints) {
    // x is validated to skip malformed timestamps; y is intentionally allowed to be null
    // (ApexCharts renders null y as a gap, which is correct for sparse response-time buckets)
    const map = new Map((existing || []).map(p => [p.x, p.y]));
    newPoints.forEach(p => { if (p.x != null && !isNaN(p.x)) map.set(p.x, p.y); });
    return Array.from(map.entries(), ([x, y]) => ({ x, y })).sort((a, b) => a.x - b.x);
  },

  transformRequestsData(buckets, mode, name = "Requests") {
    const newPoints = buckets.map(b => ({ x: new Date(b.t).getTime(), y: b.count }));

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
      const t = new Date(b.t).getTime();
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
      const t = new Date(b.t).getTime();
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
    // Server sends response times in microseconds (search_live multiplies ms → μs for formatMicroseconds)
    buckets.forEach(b => {
      const t = new Date(b.t).getTime();
      s0.push({ x: t, y: b.avg || 0 });
      s1.push({ x: t, y: b.p95 || 0 });
      s2.push({ x: t, y: b.max || 0 });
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

    const gap = this.gapValueFor("response_time");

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

    buckets.forEach(b => {
      const t = new Date(b.t).getTime();
      fields.forEach((field, i) => points[i].push({ x: t, y: b[field] || 0 }));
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

    const gap = this.gapValueFor(graphType);

    return names.map((name, i) => ({
      name,
      data: this.fillEmptyBuckets(this.rawData[slots[i]], gap)
    }));
  },

  // Used by metrics_tab; not wired to search graph types.
  // One series per recording buffer — a single backed-up queue has to stay
  // visible rather than being averaged away by the three quiet ones.
  transformRecordingDepthData(buckets, mode) {
    const fields = ["exchange", "ws_message", "ws_session", "test_execution"];
    const names = [
      "HTTP exchanges",
      "WebSocket messages",
      "WebSocket sessions",
      "Test executions"
    ];
    return this.transformSeriesData(buckets, mode, fields, names, "recording_depth");
  },

  transformBodySizeData(buckets, mode) {
    const s0 = [], s1 = [], s2 = [], s3 = [];
    buckets.forEach(b => {
      const t = new Date(b.t).getTime();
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

  /**
   * Fill the empty buckets BETWEEN real data points.
   *
   * It deliberately does NOT pad the whole configured window: an empty series
   * stays empty so the chart renders its "No data in this window" state.
   * Zero-padding a whole window used to make ApexCharts autoscale an all-zero
   * series to a 0–2 axis labelled in μs, which read as a unit bug when it was
   * really a no-data bug.
   *
   * Runs of missing buckets longer than MAX_FILL_BUCKETS — a proxy restart, a
   * node that stopped — are rendered as a gap (a single null point breaks the
   * line) instead of a floor of zeros. Pass `defaultValue: null` for series
   * whose missing minutes are "not measured" rather than "measured zero".
   *
   * We offset positions by half the bucket duration so that bars visually span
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

    const times = Array.from(dataMap.keys()).sort((a, b) => a - b);
    const filled = [];

    times.forEach((bucketTime, index) => {
      filled.push({ x: bucketTime + halfBucketMs, y: dataMap.get(bucketTime) });

      const next = times[index + 1];
      if (next === undefined) return;

      const missing = Math.round((next - bucketTime) / bucketMs) - 1;
      if (missing <= 0) return;

      if (missing > this.MAX_FILL_BUCKETS) {
        // A hole in the data, not a quiet stretch — break the line.
        filled.push({ x: bucketTime + bucketMs + halfBucketMs, y: null });
        return;
      }

      for (let step = 1; step <= missing; step++) {
        filled.push({ x: bucketTime + step * bucketMs + halfBucketMs, y: defaultValue });
      }
    });

    return filled;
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
