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

  // Color schemes for different graph types
  colors: {
    requests: ["#3B82F6"],  // Blue
    requests_per_sec: ["#3B82F6", "#EF4444"],  // Blue (avg), Red (peak)
    status_codes: ["#10B981", "#3B82F6", "#F59E0B", "#EF4444"],  // Green, Blue, Yellow, Red (2xx, 3xx, 4xx, 5xx)
    response_time: ["#10B981", "#F59E0B", "#EF4444"],  // Green (avg), Amber (p95), Red (max)
    total_overhead: ["#10B981", "#F59E0B", "#EF4444"],  // Green (avg), Amber (p95), Red (max)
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
      case "total_overhead":
        return "line";
      case "body_size":
        return "line";
      default:
        return "bar";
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
      case "total_overhead":
        return [
          { name: "Average", data: [] },
          { name: "P95", data: [] },
          { name: "Max", data: [] }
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
        return (val) => this.formatMicroseconds(val);
      case "total_overhead":
        return (val) => this.formatMicroseconds(val);
      case "body_size":
        return (val) => this.formatBytes(val);
      default:
        return (val) => val;
    }
  },

  formatBytes(bytes) {
    if (bytes === 0) return '0 B';
    const k = 1024;
    const sizes = ['B', 'KB', 'MB', 'GB'];
    const i = Math.floor(Math.log(bytes) / Math.log(k));
    return parseFloat((bytes / Math.pow(k, i)).toFixed(1)) + ' ' + sizes[i];
  },

  formatMicroseconds(us) {
    if (us === 0) return '0μs';
    if (us < 1000) return Math.round(us) + 'μs';
    if (us < 1000000) return (us / 1000).toFixed(1) + 'ms';
    return (us / 1000000).toFixed(2) + 's';
  },

  getYAxisFormatter(graphType) {
    switch (graphType) {
      case "body_size":
        return (val) => this.formatBytes(val);
      case "response_time":
      case "total_overhead":
        return (val) => this.formatMicroseconds(val);
      default:
        return (val) => Math.round(val);
    }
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
      xaxis: {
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
      },
      yaxis: {
        labels: {
          show: true,
          style: {
            colors: "#9CA3AF",
            fontSize: "10px"
          },
          formatter: this.getYAxisFormatter(graphType)
        },
        min: 0
      },
      colors: this.colors[graphType] || this.colors.requests,
      dataLabels: { enabled: false },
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
      const minTime = new Date(config.from).getTime();
      const maxTime = new Date(config.to).getTime();

      this.chart.updateOptions({
        xaxis: {
          min: minTime,
          max: maxTime,
          labels: {
            formatter: this.getTimeFormatter()
          }
        }
      });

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

    const series = this.transformDataForGraphType(graphType, data.buckets, data.mode);

    // Skip animation for intermediate batches to avoid conflicting animations.
    // Only animate the final batch when has_more is false.
    this.chart.updateSeries(series, !data.has_more);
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

    // Append based on graph type
    switch (graphType) {
      case "requests_per_sec":
        this.appendMultiSeries([
          { x: timestamp, y: bucket.avg || 0 },
          { x: timestamp, y: bucket.peak || 0 }
        ]);
        break;
      case "response_time":
        this.appendMultiSeries([
          { x: timestamp, y: bucket.avg || 0 },
          { x: timestamp, y: bucket.p95 || 0 },
          { x: timestamp, y: bucket.max || 0 }
        ]);
        break;
      case "total_overhead":
        this.appendMultiSeries([
          { x: timestamp, y: bucket.avg },
          { x: timestamp, y: bucket.p95 },
          { x: timestamp, y: bucket.max }
        ]);
        break;
      default:
        this.appendToSeries([{ x: timestamp, y: bucket.count || 0 }]);
    }
  },

  appendToSeries(points) {
    // Append points to single-series chart
    if (this.chart && this.chart.w.config.series[0]) {
      const currentData = this.chart.w.config.series[0].data || [];
      const newData = [...currentData, ...points].sort((a, b) => a.x - b.x);
      this.chart.updateSeries([{ data: newData }]);
    }
  },

  appendMultiSeries(points) {
    // Append points to multi-series chart (e.g., avg, p95, max)
    if (this.chart && this.chart.w.config.series.length >= points.length) {
      const newSeries = this.chart.w.config.series.map((series, idx) => {
        const currentData = series.data || [];
        const newPoint = points[idx];
        const newData = [...currentData, newPoint].sort((a, b) => a.x - b.x);
        return { ...series, data: newData };
      });
      this.chart.updateSeries(newSeries);
    }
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
      case "total_overhead":
        return this.transformTotalOverheadData(buckets, mode);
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

    return [
      { name: "Average", data: this.fillEmptyBuckets(this.rawData.s0, 0) },
      { name: "P95", data: this.fillEmptyBuckets(this.rawData.s1, 0) },
      { name: "Max", data: this.fillEmptyBuckets(this.rawData.s2, 0) }
    ];
  },

  // Used by metrics_tab; not wired to search graph types
  transformTotalOverheadData(buckets, mode) {
    const s0 = [], s1 = [], s2 = [];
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

    return [
      { name: "Average", data: this.fillEmptyBuckets(this.rawData.s0, 0) },
      { name: "P95", data: this.fillEmptyBuckets(this.rawData.s1, 0) },
      { name: "Max", data: this.fillEmptyBuckets(this.rawData.s2, 0) }
    ];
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
   * Fill in empty buckets with a default value for the full time range.
   * This ensures the chart shows all time slots, not just those with data.
   *
   * We offset bar positions by half the bucket duration so that bars
   * visually span from bucket_start to bucket_end (e.g., 11:00:20-11:00:30)
   * instead of being centered on bucket_start.
   *
   * @param {Array} dataWithCounts - Array of {x: timestamp, y: value} objects
   * @param {number} defaultValue - Default value for empty buckets (default: 0)
   */
  fillEmptyBuckets(dataWithCounts, defaultValue = 0) {
    if (!this.config) return dataWithCounts;

    const { from, to, bucket_duration_seconds } = this.config;
    if (!from || !to || !bucket_duration_seconds) return dataWithCounts;

    const fromTime = new Date(from).getTime();
    const toTime = new Date(to).getTime();
    const bucketMs = bucket_duration_seconds * 1000;
    const halfBucketMs = bucketMs / 2;

    // Create a map of existing data points
    const dataMap = new Map();
    dataWithCounts.forEach(point => {
      // Round to bucket boundary
      const bucketTime = Math.floor(point.x / bucketMs) * bucketMs;
      dataMap.set(bucketTime, point.y);
    });

    // Generate all buckets in the range
    const allBuckets = [];
    let currentTime = Math.floor(fromTime / bucketMs) * bucketMs;

    while (currentTime <= toTime) {
      allBuckets.push({
        // Offset by half bucket so bar spans bucket_start to bucket_end visually
        x: currentTime + halfBucketMs,
        y: dataMap.has(currentTime) ? dataMap.get(currentTime) : defaultValue
      });
      currentTime += bucketMs;
    }

    return allBuckets;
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
