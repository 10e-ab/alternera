/**
 * ObservatoryChart Hook
 *
 * Renders line charts for observatory performance trends using ApexCharts.
 * Supports multiple series (e.g., p50, p95, p99 on same chart).
 * Drag-to-zoom updates the time range filter in the filter panel.
 */
import ApexCharts from "apexcharts";

const ObservatoryChart = {
  mounted() {
    this.handleEvent("observatory:init", (config) => {
      if (!config.chart_id || config.chart_id === this.el.id) {
        this.handleInit(config);
      }
    });
    this.handleEvent("observatory:data", (data) => {
      if (!data.chart_id || data.chart_id === this.el.id) {
        this.handleData(data);
      }
    });
  },

  destroyed() {
    if (this._chart) {
      this._chart.destroy();
      this._chart = null;
    }
  },

  handleInit(config) {
    if (this._chart) {
      this._chart.destroy();
      this._chart = null;
    }

    const self = this;
    const seriesNames = config.series_names || ["Value"];
    const yLabel = config.y_label || "";
    const colors = config.colors || ["#3B82F6", "#F59E0B", "#EF4444", "#10B981", "#8B5CF6"];

    const series = seriesNames.map((name) => ({
      name: name,
      data: [],
    }));

    const options = {
      chart: {
        type: "line",
        height: config.height || 250,
        background: "transparent",
        toolbar: { show: false },
        zoom: { enabled: true, type: "x", autoScaleYaxis: true, allowMouseWheelZoom: false },
        selection: {
          enabled: true,
          type: "x",
          fill: { color: "#3B82F6", opacity: 0.1 },
          stroke: { width: 1, color: "#3B82F6" },
        },
        animations: { enabled: true, speed: 300 },
        events: {
          zoomed: function (_chartContext, { xaxis }) {
            if (xaxis && xaxis.min && xaxis.max) {
              const from = new Date(xaxis.min).toISOString();
              const to = new Date(xaxis.max).toISOString();
              self.pushEvent("chart_zoomed", { from: from, to: to });
            }
          },
        },
      },
      stroke: {
        curve: "smooth",
        width: 2,
      },
      xaxis: {
        type: "datetime",
        labels: {
          datetimeUTC: false,
          style: { colors: "#9CA3AF", fontSize: "10px" },
        },
        axisBorder: { show: false },
        axisTicks: { show: false },
      },
      yaxis: {
        title: { text: yLabel, style: { color: "#9CA3AF", fontSize: "11px" } },
        labels: {
          style: { colors: "#9CA3AF", fontSize: "10px" },
          formatter: (val) => {
            if (config.y_format === "us") return this.formatMicroseconds(val);
            if (config.y_format === "ms") return this.formatMilliseconds(val);
            if (config.y_format === "us_plain") return Math.round(val) + "\u03BCs";
            if (config.y_format === "mbps") return val.toFixed(2) + " MB/s";
            if (config.y_format === "mb") return val.toFixed(1) + " MB";
            if (config.y_format === "percent") return val.toFixed(1) + "%";
            if (config.y_format === "count") return Math.round(val).toLocaleString("en-US");
            return Math.round(val).toString();
          },
        },
        // Every chart starts at 0, with two per-chart exceptions:
        //  * y_allow_negative still includes 0 but lets the axis follow the
        //    data below it, stepped down to a multiple of 50 so that 0 and
        //    the other ticks land on round numbers.
        //  * y_fit_data drops the 0 baseline altogether. CPU and reductions
        //    per request are read for changes of a percent or two (around
        //    ~1,300 µs and ~25,000); on an axis from 0 such a change is a
        //    fraction of a pixel.
        min: config.y_fit_data
          ? undefined
          : config.y_allow_negative
            ? (dataMin) => Math.min(0, Math.floor(dataMin / 50) * 50)
            : 0,
        forceNiceScale: Boolean(config.y_fit_data || config.y_allow_negative),
      },
      colors: colors.slice(0, seriesNames.length),
      dataLabels: { enabled: false },
      legend: {
        show: true,
        position: "top",
        // Color set at init time; dynamic theme changes require page reload
        labels: {
          colors: document.documentElement.classList.contains("dark") ? "#9CA3AF" : "#4B5563",
        },
      },
      tooltip: {
        x: { format: "MMM dd, HH:mm" },
        theme: "dark",
        y: {
          formatter: (val) => {
            if (config.y_format === "us") return this.formatMicroseconds(val);
            if (config.y_format === "ms") return this.formatMilliseconds(val);
            if (config.y_format === "us_plain") return Math.round(val) + "\u03BCs";
            if (config.y_format === "mbps") return val.toFixed(2) + " MB/s";
            if (config.y_format === "mb") return val.toFixed(2) + " MB";
            if (config.y_format === "percent") return val.toFixed(2) + "%";
            if (config.y_format === "rps") return val.toFixed(1) + " req/s";
            if (config.y_format === "count") return Math.round(val).toLocaleString("en-US");
            return val.toFixed(2);
          },
        },
      },
      grid: {
        borderColor: "#374151",
        strokeDashArray: 3,
        xaxis: { lines: { show: false } },
        yaxis: { lines: { show: true } },
      },
      series: series,
    };

    this._chart = new ApexCharts(this.el, options);
    this._chart.render();
  },

  handleData(data) {
    if (!this._chart) return;

    // data.series is an array of { name: string, data: [{x: timestamp_ms, y: value}] }
    if (data.series) {
      this._chart.updateSeries(data.series);
    }
  },

  formatMicroseconds(us) {
    if (us === 0) return "0\u03BCs";
    if (us < 1000) return Math.round(us) + "\u03BCs";
    if (us < 1000000) return (us / 1000).toFixed(1) + "ms";
    return (us / 1000000).toFixed(2) + "s";
  },

  formatMilliseconds(ms) {
    if (ms === 0) return "0ms";
    if (ms < 1) return (ms * 1000).toFixed(0) + "\u03BCs";
    if (ms < 1000) return ms.toFixed(1) + "ms";
    return (ms / 1000).toFixed(2) + "s";
  },
};

export default ObservatoryChart;
