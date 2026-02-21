defmodule ReactiveProxyWeb.ObservatoryLive.Trends do
  @moduledoc """
  LiveView for viewing performance trends over time.
  Shows system test pass rate chart and load test metric charts.
  """

  use ReactiveProxyWeb, :live_view
  require Ash.Query

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.Observatory.{PerformanceMetric, TestRun}

  @time_ranges %{
    "24h" => 1,
    "7d" => 7,
    "30d" => 30,
    "90d" => 90,
    "all" => nil
  }

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]

    {:ok,
     assign(socket,
       page_title: "Observatory Trends",
       current_scope: current_user,
       tab: "system",
       time_range: "30d",
       protocol: "http",
       scenario: "1"
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, load_data(socket)}
  end

  @impl true
  def handle_event("change_tab", %{"tab" => tab}, socket) do
    {:noreply, socket |> assign(tab: tab) |> load_data()}
  end

  def handle_event("change_time_range", %{"range" => range}, socket) do
    {:noreply, socket |> assign(time_range: range) |> load_data()}
  end

  def handle_event("change_protocol", %{"protocol" => protocol}, socket) do
    {:noreply, socket |> assign(protocol: protocol) |> load_data()}
  end

  def handle_event("change_scenario", %{"scenario" => scenario}, socket) do
    {:noreply, socket |> assign(scenario: scenario) |> load_data()}
  end

  defp load_data(socket) do
    case socket.assigns.tab do
      "system" -> load_system_data(socket)
      "load" -> load_load_data(socket)
    end
  end

  defp load_system_data(socket) do
    actor = ReactiveProxy.SystemActor.new()
    cutoff = time_cutoff(socket.assigns.time_range)

    runs =
      TestRun
      |> Ash.Query.filter(type == :system and status in [:passed, :failed])
      |> maybe_filter_cutoff(cutoff)
      |> Ash.Query.sort(started_at: :asc)
      |> Ash.read!(actor: actor)

    series_data =
      Enum.map(runs, fn run ->
        rate =
          if run.total_tests && run.total_tests > 0 do
            (run.passed_count || 0) / run.total_tests * 100.0
          else
            0.0
          end

        ts = run.started_at || run.inserted_at
        %{x: DateTime.to_unix(ts, :millisecond), y: Float.round(rate, 2)}
      end)

    socket
    |> push_event("observatory:init", %{
      chart_id: "system-chart",
      series_names: ["Pass Rate"],
      y_label: "Pass Rate (%)",
      y_format: "percent",
      colors: ["#10B981"]
    })
    |> push_event("observatory:data", %{
      chart_id: "system-chart",
      series: [%{name: "Pass Rate", data: series_data}]
    })
    |> assign(system_runs: runs)
  end

  defp load_load_data(socket) do
    actor = ReactiveProxy.SystemActor.new()
    cutoff = time_cutoff(socket.assigns.time_range)
    protocol = socket.assigns.protocol
    scenario_number = String.to_integer(socket.assigns.scenario)

    # Query metrics for latency percentiles
    latency_metrics = ["p50_latency", "p95_latency", "p99_latency"]

    latency_series =
      Enum.map(latency_metrics, fn metric_name ->
        data = load_metric_trend(metric_name, scenario_number, protocol, cutoff, actor)
        label = metric_name |> String.replace("_latency", "") |> String.upcase()
        %{name: label, data: data}
      end)

    throughput_data = load_metric_trend("throughput", scenario_number, protocol, cutoff, actor)
    error_data = load_metric_trend("error_rate", scenario_number, protocol, cutoff, actor)

    socket
    # Latency chart
    |> push_event("observatory:init", %{
      chart_id: "latency-chart",
      series_names: ["P50", "P95", "P99"],
      y_label: "Latency",
      y_format: "ms",
      colors: ["#3B82F6", "#F59E0B", "#EF4444"]
    })
    |> push_event("observatory:data", %{
      chart_id: "latency-chart",
      series: latency_series
    })
    # Throughput chart
    |> push_event("observatory:init", %{
      chart_id: "throughput-chart",
      series_names: ["Throughput"],
      y_label: "Requests/s",
      y_format: "rps",
      colors: ["#10B981"]
    })
    |> push_event("observatory:data", %{
      chart_id: "throughput-chart",
      series: [%{name: "Throughput", data: throughput_data}]
    })
    # Error rate chart
    |> push_event("observatory:init", %{
      chart_id: "error-chart",
      series_names: ["Error Rate"],
      y_label: "Error Rate (%)",
      y_format: "percent",
      colors: ["#EF4444"]
    })
    |> push_event("observatory:data", %{
      chart_id: "error-chart",
      series: [%{name: "Error Rate", data: error_data}]
    })
  end

  defp load_metric_trend(metric_name, scenario_number, protocol, cutoff, actor) do
    query =
      PerformanceMetric
      |> Ash.Query.filter(
        metric_name == ^metric_name and
          scenario_number == ^scenario_number and
          test_run.protocol == ^protocol
      )
      |> Ash.Query.load(:test_run)
      |> Ash.Query.sort(inserted_at: :asc)

    query =
      if cutoff do
        Ash.Query.filter(query, inserted_at >= ^cutoff)
      else
        query
      end

    query
    |> Ash.read!(actor: actor)
    |> Enum.map(fn m ->
      ts = (m.test_run && m.test_run.started_at) || m.inserted_at
      %{x: DateTime.to_unix(ts, :millisecond), y: m.value}
    end)
  end

  defp time_cutoff(range) do
    case Map.get(@time_ranges, range) do
      nil -> nil
      days -> DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    end
  end

  defp maybe_filter_cutoff(query, nil), do: query

  defp maybe_filter_cutoff(query, cutoff) do
    Ash.Query.filter(query, started_at >= ^cutoff)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-7xl mx-auto px-4 py-6">
        <.link navigate="/observatory" class="text-sm text-blue-500 hover:underline mb-4 inline-block">
          &larr; Back to Observatory
        </.link>

        <h1 class="text-2xl font-bold mb-6">Performance Trends</h1>

        <%!-- Tab Navigation --%>
        <div class="flex items-center gap-4 mb-6 border-b border-gray-200 dark:border-gray-700">
          <button
            phx-click="change_tab"
            phx-value-tab="system"
            class={[
              "px-4 py-2 text-sm font-medium border-b-2 -mb-px",
              if(@tab == "system",
                do: "border-blue-500 text-blue-600 dark:text-blue-400",
                else: "border-transparent text-gray-500 hover:text-gray-700"
              )
            ]}
          >
            System Tests
          </button>
          <button
            phx-click="change_tab"
            phx-value-tab="load"
            class={[
              "px-4 py-2 text-sm font-medium border-b-2 -mb-px",
              if(@tab == "load",
                do: "border-blue-500 text-blue-600 dark:text-blue-400",
                else: "border-transparent text-gray-500 hover:text-gray-700"
              )
            ]}
          >
            Load Tests
          </button>
        </div>

        <%!-- Time Range Filter --%>
        <div class="flex items-center gap-2 mb-6">
          <span class="text-sm text-gray-500">Time range:</span>
          <%= for range <- ["24h", "7d", "30d", "90d", "all"] do %>
            <button
              phx-click="change_time_range"
              phx-value-range={range}
              class={[
                "px-3 py-1 text-xs rounded-full",
                if(@time_range == range,
                  do: "bg-blue-500 text-white",
                  else:
                    "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300"
                )
              ]}
            >
              {range}
            </button>
          <% end %>
        </div>

        <%!-- System Test Chart --%>
        <%= if @tab == "system" do %>
          <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
            <h2 class="text-lg font-medium mb-4">System Test Pass Rate</h2>
            <div
              id="system-chart"
              phx-hook="ObservatoryChart"
              phx-update="ignore"
              style="min-height: 250px;"
            >
            </div>
          </div>
        <% end %>

        <%!-- Load Test Charts --%>
        <%= if @tab == "load" do %>
          <%!-- Protocol / Scenario Filters --%>
          <div class="flex items-center gap-4 mb-6">
            <div class="flex items-center gap-2">
              <span class="text-sm text-gray-500">Protocol:</span>
              <%= for proto <- ["http", "https", "http2", "http1_http2", "http2_http1", "https1_https2", "https2_https1", "websocket", "http_passthrough", "https_passthrough"] do %>
                <button
                  phx-click="change_protocol"
                  phx-value-protocol={proto}
                  class={[
                    "px-3 py-1 text-xs rounded-full",
                    if(@protocol == proto,
                      do: "bg-blue-500 text-white",
                      else:
                        "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300"
                    )
                  ]}
                >
                  {proto}
                </button>
              <% end %>
            </div>
            <div class="flex items-center gap-2">
              <span class="text-sm text-gray-500">Scenario:</span>
              <%= for {num, label} <- [{"1", "Light"}, {"2", "Medium"}, {"3", "Heavy"}, {"4", "Peak"}, {"5", "Overload"}] do %>
                <button
                  phx-click="change_scenario"
                  phx-value-scenario={num}
                  class={[
                    "px-3 py-1 text-xs rounded-full",
                    if(@scenario == num,
                      do: "bg-blue-500 text-white",
                      else:
                        "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300"
                    )
                  ]}
                >
                  {label}
                </button>
              <% end %>
            </div>
          </div>

          <%!-- Latency Chart --%>
          <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6 mb-4">
            <h2 class="text-lg font-medium mb-4">Latency Percentiles</h2>
            <div
              id="latency-chart"
              phx-hook="ObservatoryChart"
              phx-update="ignore"
              style="min-height: 250px;"
            >
            </div>
          </div>

          <%!-- Throughput Chart --%>
          <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6 mb-4">
            <h2 class="text-lg font-medium mb-4">Throughput</h2>
            <div
              id="throughput-chart"
              phx-hook="ObservatoryChart"
              phx-update="ignore"
              style="min-height: 250px;"
            >
            </div>
          </div>

          <%!-- Error Rate Chart --%>
          <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
            <h2 class="text-lg font-medium mb-4">Error Rate</h2>
            <div
              id="error-chart"
              phx-hook="ObservatoryChart"
              phx-update="ignore"
              style="min-height: 250px;"
            >
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
