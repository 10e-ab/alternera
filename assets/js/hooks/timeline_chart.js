/**
 * TimelineChart Hook
 *
 * Renders an interactive timeline chart using ApexCharts.
 * Supports:
 * - Progressive data loading
 * - Click-and-drag zoom selection (ApexCharts built-in)
 * - Dark/light theme switching
 */
import ApexCharts from "apexcharts";

const TimelineChart = {
  chart: null,
  config: null,
  data: [],

  mounted() {
    // Subscribe to server events
    this.handleEvent("timeline:init", (config) => this.handleInit(config));
    this.handleEvent("timeline:data", (data) => this.handleData(data));
    this.handleEvent("timeline:loading", (state) => this.handleLoading(state));
    this.handleEvent("timeline:error", (error) => this.handleError(error));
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

  initChart() {
    const self = this;

    // Chart options with built-in zoom
    const options = {
      chart: {
        type: "bar",
        height: 100,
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
          formatter: (val) => Math.round(val)
        },
        min: 0
      },
      colors: ["#3B82F6"],
      dataLabels: { enabled: false },
      tooltip: {
        x: { format: "MMM dd, HH:mm:ss" },
        theme: "dark",
        y: {
          formatter: (val) => `${val} requests`
        }
      },
      grid: {
        borderColor: "#374151",
        strokeDashArray: 3,
        xaxis: { lines: { show: false } },
        yaxis: { lines: { show: true } }
      },
      series: [{
        name: "Requests",
        data: []
      }]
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

    if (!this.chart) {
      this.initChart();
    } else {
      // Calculate xaxis range from config
      const minTime = new Date(config.from).getTime();
      const maxTime = new Date(config.to).getTime();

      // Update x-axis formatter and range based on new config
      this.chart.updateOptions({
        xaxis: {
          min: minTime,
          max: maxTime,
          labels: {
            formatter: this.getTimeFormatter()
          }
        }
      });
    }
  },

  handleData(data) {
    if (!this.chart) {
      this.initChart();
    }

    // Transform data for ApexCharts
    const chartData = data.buckets.map((bucket) => ({
      x: new Date(bucket.t).getTime(),
      y: bucket.count
    }));

    // Sort by time ascending for proper display
    chartData.sort((a, b) => a.x - b.x);

    if (data.mode === "replace") {
      // Fill in empty buckets for the full time range
      this.data = this.fillEmptyBuckets(chartData);
    } else if (data.mode === "append") {
      this.data = [...this.data, ...chartData];
      this.data.sort((a, b) => a.x - b.x);
    }

    // Update chart
    this.chart.updateSeries([{
      name: "Requests",
      data: this.data
    }]);
  },

  /**
   * Fill in empty buckets with count=0 for the full time range.
   * This ensures the chart shows all time slots, not just those with data.
   *
   * We offset bar positions by half the bucket duration so that bars
   * visually span from bucket_start to bucket_end (e.g., 11:00:20-11:00:30)
   * instead of being centered on bucket_start.
   */
  fillEmptyBuckets(dataWithCounts) {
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
        y: dataMap.get(currentTime) || 0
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
  }
};

export default TimelineChart;
