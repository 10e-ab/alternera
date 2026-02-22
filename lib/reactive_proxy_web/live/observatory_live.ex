defmodule ReactiveProxyWeb.ObservatoryLive do
  @moduledoc """
  Dashboard LiveView for the Test Observatory.
  Shows stats, performance trends, and expandable run history table.
  """

  use ReactiveProxyWeb, :live_view
  require Ash.Query
  require Logger

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.Observatory.{PerformanceMetric, PullWorker, TestResult, TestRun}

  @pubsub_topic "observatory:runs"
  @page_size 25

  @time_ranges %{
    "24h" => 1,
    "7d" => 7,
    "30d" => 30,
    "90d" => 90,
    "all" => nil
  }

  @load_test_protocols ~w(http https http2 http1_http2 http2_http1 https1_https2 https2_https1 websocket http_passthrough https_passthrough)

  # Default values for URL params - params matching these are omitted from the URL
  @defaults %{
    "trends_tab" => "system",
    "time_range" => "30d",
    "protocol" => "http",
    "scenario" => "1",
    "trends_collapsed" => "false",
    "filters_collapsed" => "true",
    "filter_type" => "",
    "filter_status" => ""
  }

  @valid_trends_tabs ~w(system load)
  @valid_time_ranges ~w(24h 7d 30d 90d all)
  @valid_scenarios ~w(1 2 3 4 5)
  @valid_filter_types ~w(system load)
  @valid_filter_statuses ~w(passed failed error running pending)

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]

    if ReactiveProxy.Features.observatory_enabled?() do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, @pubsub_topic)
      end

      actor = ReactiveProxy.SystemActor.new()

      filters = %{"type" => "", "status" => ""}
      {runs, total_count} = get_runs_with_count(filters, 1, actor)

      {:ok,
       socket
       |> stream_configure(:runs, dom_id: &"run-#{&1.id}")
       |> stream(:runs, runs)
       |> assign(
         page_title: "Observatory",
         current_scope: current_user,
         timezone: current_user.timezone || "UTC",
         total_count: total_count,
         displayed_count: length(runs),
         # Filters
         filters: filters,
         filter_form: to_form(filters, as: :filters),
         filters_collapsed: true,
         active_filter_count: 0,
         # Pagination
         current_page: 1,
         total_pages: max(ceil(total_count / @page_size), 1),
         per_page: @page_size,
         # Compare selection
         selected_runs: MapSet.new(),
         # Row expansion
         expanded_ids: MapSet.new(),
         expanded_data: %{},
         # Trigger buttons
         system_running?: has_active_run?(:system, actor),
         load_running?: has_active_run?(:load, actor),
         # Trends
         trends_tab: "system",
         time_range: "30d",
         protocol: "http",
         scenario: "1",
         trends_collapsed: false,
         system_trend_empty?: true,
         load_trend_empty?: true,
         load_test_protocols: @load_test_protocols,
         # URL state
         url_params: %{},
         current_uri: "/observatory"
       )}
    else
      {:ok, push_navigate(socket, to: "/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Read state from URL params (with defaults, validated)
    trends_tab =
      validated_param(params["trends_tab"], @valid_trends_tabs, @defaults["trends_tab"])

    time_range =
      validated_param(params["time_range"], @valid_time_ranges, @defaults["time_range"])

    protocol = validated_param(params["protocol"], @load_test_protocols, @defaults["protocol"])
    scenario = validated_param(params["scenario"], @valid_scenarios, @defaults["scenario"])
    trends_collapsed = (params["trends_collapsed"] || @defaults["trends_collapsed"]) == "true"
    filters_collapsed = (params["filters_collapsed"] || @defaults["filters_collapsed"]) == "true"
    filter_type = validated_param(params["filter_type"], @valid_filter_types, "")
    filter_status = validated_param(params["filter_status"], @valid_filter_statuses, "")

    new_filters = %{"type" => filter_type, "status" => filter_status}
    old_filters = socket.assigns.filters

    # Build url_params and current_uri
    url_params =
      build_url_params(params, %{
        trends_tab: trends_tab,
        time_range: time_range,
        protocol: protocol,
        scenario: scenario,
        trends_collapsed: trends_collapsed,
        filters_collapsed: filters_collapsed,
        filter_type: filter_type,
        filter_status: filter_status
      })

    current_uri = build_observatory_uri(url_params)

    # Check if tab changed (need two-phase render for charts)
    tab_changed = trends_tab != socket.assigns.trends_tab

    socket =
      socket
      |> assign(
        trends_tab: trends_tab,
        time_range: time_range,
        protocol: protocol,
        scenario: scenario,
        trends_collapsed: trends_collapsed,
        filters_collapsed: filters_collapsed,
        url_params: url_params,
        current_uri: current_uri
      )

    # If filters changed, re-fetch runs and reset stream
    socket =
      if new_filters != old_filters do
        actor = ReactiveProxy.SystemActor.new()
        {runs, total_count} = get_runs_with_count(new_filters, 1, actor)
        active_count = count_active_filters(new_filters)
        total_pages = max(ceil(total_count / @page_size), 1)

        socket
        |> stream(:runs, runs, reset: true)
        |> assign(
          filters: new_filters,
          filter_form: to_form(new_filters, as: :filters),
          active_filter_count: active_count,
          total_count: total_count,
          displayed_count: length(runs),
          current_page: 1,
          total_pages: total_pages,
          expanded_ids: MapSet.new(),
          expanded_data: %{}
        )
      else
        socket
      end

    # Load trend data - use two-phase render if tab changed
    socket =
      if tab_changed do
        send(self(), :refresh_trend_charts)
        socket
      else
        load_trend_data(socket)
      end

    {:noreply, socket}
  end

  # Filter events

  @impl true
  def handle_event("update_filters", %{"filters" => new_filters}, socket) do
    url_params =
      socket.assigns.url_params
      |> Map.put("filter_type", new_filters["type"] || "")
      |> Map.put("filter_status", new_filters["status"] || "")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("clear_filters", _, socket) do
    url_params =
      socket.assigns.url_params
      |> Map.delete("filter_type")
      |> Map.delete("filter_status")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("toggle_filters", _, socket) do
    new_val = !socket.assigns.filters_collapsed
    url_params = Map.put(socket.assigns.url_params, "filters_collapsed", to_string(new_val))
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Trigger events

  def handle_event("trigger_system", _, socket) do
    case enqueue_pull_worker("system") do
      {:ok, _job} ->
        {:noreply, assign(socket, system_running?: true)}

      {:error, reason} ->
        Logger.error("Observatory: failed to enqueue system test: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Failed to start system tests")}
    end
  end

  def handle_event("trigger_load", _, socket) do
    case enqueue_pull_worker("load") do
      {:ok, _job} ->
        {:noreply, assign(socket, load_running?: true)}

      {:error, reason} ->
        Logger.error("Observatory: failed to enqueue load test: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Failed to start load tests")}
    end
  end

  # Compare selection

  def handle_event("toggle_select", %{"id" => id}, socket) do
    selected =
      if MapSet.member?(socket.assigns.selected_runs, id) do
        MapSet.delete(socket.assigns.selected_runs, id)
      else
        MapSet.put(socket.assigns.selected_runs, id)
      end

    {:noreply, assign(socket, selected_runs: selected)}
  end

  # Row expansion

  def handle_event("toggle_expand", %{"id" => id}, socket) do
    expanded_ids = socket.assigns.expanded_ids
    is_expanding = not MapSet.member?(expanded_ids, id)

    expanded_ids =
      if is_expanding do
        MapSet.put(expanded_ids, id)
      else
        MapSet.delete(expanded_ids, id)
      end

    socket = assign(socket, expanded_ids: expanded_ids)

    socket =
      if is_expanding do
        load_expanded_data(socket, id)
      else
        assign(socket, expanded_data: Map.delete(socket.assigns.expanded_data, id))
      end

    # Re-insert run into stream to force re-render of the row
    socket = force_restream_run(socket, id)

    {:noreply, socket}
  end

  # Pagination

  def handle_event("prev_page", _, socket) do
    goto_page(socket, max(1, socket.assigns.current_page - 1))
  end

  def handle_event("next_page", _, socket) do
    goto_page(socket, min(socket.assigns.total_pages, socket.assigns.current_page + 1))
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, _} ->
        goto_page(socket, page |> max(1) |> min(socket.assigns.total_pages))

      _ ->
        {:noreply, socket}
    end
  end

  # Trend events

  def handle_event("change_trends_tab", %{"tab" => tab}, socket) do
    url_params = Map.put(socket.assigns.url_params, "trends_tab", tab)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_time_range", %{"range" => range}, socket) do
    url_params = Map.put(socket.assigns.url_params, "time_range", range)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_protocol", %{"protocol" => protocol}, socket) do
    url_params = Map.put(socket.assigns.url_params, "protocol", protocol)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_scenario", %{"scenario" => scenario}, socket) do
    url_params = Map.put(socket.assigns.url_params, "scenario", scenario)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Collapsible sections

  def handle_event("toggle_trends", _, socket) do
    new_val = !socket.assigns.trends_collapsed
    url_params = Map.put(socket.assigns.url_params, "trends_collapsed", to_string(new_val))
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Private helpers for trigger events

  # Enqueue via PullWorker to avoid blocking git commands in the LiveView process
  defp enqueue_pull_worker(test_type) do
    if ReactiveProxy.Features.observatory_enabled?() do
      %{"test_type" => test_type, "trigger" => "manual"}
      |> PullWorker.new()
      |> Oban.insert()
    else
      {:error, :observatory_disabled}
    end
  end

  @impl true
  def handle_info(:refresh_trend_charts, socket) do
    {:noreply, load_trend_data(socket)}
  end

  # PubSub

  def handle_info({:run_created, run_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()

    socket =
      socket
      |> assign(
        system_running?: has_active_run?(:system, actor),
        load_running?: has_active_run?(:load, actor)
      )

    # Live insert new run at top if on page 1 and it passes filters
    socket =
      if socket.assigns.current_page == 1 do
        case run_id && get_run_by_id(run_id, actor) do
          nil ->
            reload_stream(socket, actor)

          run ->
            if run_passes_filters?(run, socket.assigns.filters) do
              total_count = socket.assigns.total_count + 1
              total_pages = max(ceil(total_count / @page_size), 1)

              socket
              |> stream_insert(:runs, run, at: 0, limit: @page_size)
              |> assign(
                total_count: total_count,
                displayed_count: min(socket.assigns.displayed_count + 1, @page_size),
                total_pages: total_pages
              )
            else
              reload_stream(socket, actor)
            end
        end
      else
        # Not on page 1 - just update counts
        total_count = count_filtered_runs(socket.assigns.filters, actor)

        assign(socket,
          total_count: total_count,
          total_pages: max(ceil(total_count / @page_size), 1)
        )
      end

    {:noreply, socket}
  end

  def handle_info({:run_completed, run_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()

    socket =
      socket
      |> assign(
        system_running?: has_active_run?(:system, actor),
        load_running?: has_active_run?(:load, actor)
      )
      |> load_trend_data()

    # Update the completed run in-place if it's visible
    socket =
      case run_id && get_run_by_id(run_id, actor) do
        nil ->
          socket

        run ->
          if run_passes_filters?(run, socket.assigns.filters) do
            stream_insert(socket, :runs, run)
          else
            socket
          end
      end

    {:noreply, socket}
  end

  # Render

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      current_uri={@current_uri}
    >
      <div class="max-w-7xl mx-auto px-4 py-6">
        <h1 class="text-2xl font-bold mb-6">Test Observatory</h1>

        <%!-- Performance Trends (collapsible) --%>
        <.collapsible_section
          title="Performance Trends"
          collapsed={@trends_collapsed}
          toggle_event="toggle_trends"
        >
          <%!-- Tab Navigation --%>
          <div class="flex items-center gap-4 mb-4 border-b border-gray-200 dark:border-gray-700">
            <button
              phx-click="change_trends_tab"
              phx-value-tab="system"
              class={[
                "px-4 py-2 text-sm font-medium border-b-2 -mb-px",
                if(@trends_tab == "system",
                  do: "border-blue-500 text-blue-600 dark:text-blue-400",
                  else: "border-transparent text-gray-500 hover:text-gray-700"
                )
              ]}
            >
              System Tests
            </button>
            <button
              phx-click="change_trends_tab"
              phx-value-tab="load"
              class={[
                "px-4 py-2 text-sm font-medium border-b-2 -mb-px",
                if(@trends_tab == "load",
                  do: "border-blue-500 text-blue-600 dark:text-blue-400",
                  else: "border-transparent text-gray-500 hover:text-gray-700"
                )
              ]}
            >
              Load Tests
            </button>
          </div>

          <%!-- Time Range Pills --%>
          <div class="flex items-center gap-2 mb-4">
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
          <%= if @trends_tab == "system" do %>
            <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
              <h2 class="text-lg font-medium mb-4">System Test Pass Rate</h2>
              <%= if @system_trend_empty? do %>
                <div
                  class="flex items-center justify-center text-gray-400 text-sm"
                  style="min-height: 250px;"
                >
                  No system test data available for the selected time range.
                </div>
              <% else %>
                <div
                  id="system-chart"
                  phx-hook="ObservatoryChart"
                  phx-update="ignore"
                  style="min-height: 250px;"
                >
                </div>
              <% end %>
            </div>
          <% end %>

          <%!-- Load Test Charts --%>
          <%= if @trends_tab == "load" do %>
            <%!-- Protocol / Scenario Filters --%>
            <div class="flex flex-wrap items-center gap-4 mb-4">
              <div class="flex items-center gap-2">
                <span class="text-sm text-gray-500">Protocol:</span>
                <%= for proto <- @load_test_protocols do %>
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

            <%= if @load_trend_empty? do %>
              <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                <div
                  class="flex items-center justify-center text-gray-400 text-sm"
                  style="min-height: 250px;"
                >
                  No load test metrics available for the selected filters. Run a load test to generate metrics.
                </div>
              </div>
            <% else %>
              <div class="space-y-4">
                <%!-- Latency Chart --%>
                <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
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
                <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                  <h2 class="text-lg font-medium mb-4">Throughput</h2>
                  <div
                    id="throughput-chart"
                    phx-hook="ObservatoryChart"
                    phx-update="ignore"
                    style="min-height: 250px;"
                  >
                  </div>
                </div>

                <%!-- Response Time Chart --%>
                <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                  <h2 class="text-lg font-medium mb-4">Avg Response Time (Proxy vs Direct)</h2>
                  <div
                    id="response-time-chart"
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
              </div>
            <% end %>
          <% end %>
        </.collapsible_section>

        <%!-- Filter Panel --%>
        <.reactive_filter_panel
          id="observatory-filters"
          collapsed={@filters_collapsed}
          active_filter_count={@active_filter_count}
          displayed_count={@displayed_count}
          total_count={@total_count}
          item_type="runs"
          filter_description="Filter runs by type and status"
          toggle_event="toggle_filters"
          clear_event="clear_filters"
          filter_event="update_filters"
          filter_form={@filter_form}
        >
          <.reactive_filter_select
            label="Type"
            name="filters[type]"
            value={@filters["type"]}
            options={[{"All Types", ""}, {"System", "system"}, {"Load", "load"}]}
          />
          <.reactive_filter_select
            label="Status"
            name="filters[status]"
            value={@filters["status"]}
            options={[
              {"All Status", ""},
              {"Passed", "passed"},
              {"Failed", "failed"},
              {"Error", "error"},
              {"Running", "running"},
              {"Pending", "pending"}
            ]}
          />

          <:action>
            <%= if MapSet.size(@selected_runs) == 2 do %>
              <.link
                navigate={build_compare_path(@selected_runs, @url_params)}
                class="h-[38px] px-4 text-sm rounded-md bg-indigo-600 text-white hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-indigo-500 flex items-center"
              >
                <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1" /> Compare
              </.link>
            <% end %>
            <button
              type="button"
              phx-click="trigger_system"
              disabled={@system_running?}
              class={[
                "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center",
                if(@system_running?,
                  do:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed",
                  else: "bg-blue-600 text-white hover:bg-blue-700"
                )
              ]}
            >
              <.icon name="hero-play" class="w-4 h-4 mr-1" />
              {if @system_running?, do: "System Running...", else: "Run System"}
            </button>
            <button
              type="button"
              phx-click="trigger_load"
              disabled={@load_running?}
              class={[
                "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-green-500 flex items-center",
                if(@load_running?,
                  do:
                    "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-400 cursor-not-allowed",
                  else: "bg-green-600 text-white hover:bg-green-700"
                )
              ]}
            >
              <.icon name="hero-play" class="w-4 h-4 mr-1" />
              {if @load_running?, do: "Load Running...", else: "Run Load"}
            </button>
          </:action>
        </.reactive_filter_panel>

        <%!-- History Table --%>
        <.reactive_expandable_table
          id="observatory-runs"
          rows={@streams.runs}
          row_id={fn run -> run.id end}
          empty_message="No test runs found"
          expanded_ids={@expanded_ids}
          expand_event="toggle_expand"
          expanded_title="Run Details"
          resizable={false}
        >
          <:col :let={run} label="Type">
            <div class="flex items-center gap-2" data-no-expand>
              <input
                type="checkbox"
                checked={MapSet.member?(@selected_runs, run.id)}
                phx-click="toggle_select"
                phx-value-id={run.id}
                class="rounded border-gray-300"
              />
              <span class="font-medium">{run.type}</span>
              <%= if run.protocol do %>
                <span class="text-xs text-gray-400">({run.protocol})</span>
              <% end %>
            </div>
          </:col>
          <:col :let={run} label="Status">
            <.obs_status_badge status={run.status} />
          </:col>
          <:col :let={run} label="SHA">
            <span class="font-mono text-xs">
              <%= if run.git_sha do %>
                {String.slice(run.git_sha, 0, 7)}
              <% end %>
            </span>
          </:col>
          <:col :let={run} label="Branch">
            {run.git_branch}
          </:col>
          <:col :let={run} label="Trigger">
            {run.trigger}
          </:col>
          <:col :let={run} label="Started">
            <span class="text-gray-500">
              <%= if run.status in [:running, :pending] do %>
                <%= if run.started_at do %>
                  <span
                    id={"run-timer-#{run.id}"}
                    phx-hook="PendingTimer"
                    data-requested-at={DateTime.to_iso8601(run.started_at)}
                    class="font-mono text-xs text-yellow-600 dark:text-yellow-400 italic"
                  >
                    ~0s
                  </span>
                <% else %>
                  Pending...
                <% end %>
              <% else %>
                <span title={format_absolute_datetime(run.started_at || run.inserted_at, @timezone)}>
                  {format_table_datetime(run.started_at || run.inserted_at, @timezone)}
                </span>
              <% end %>
            </span>
          </:col>
          <:col :let={run} label="Pass Rate">
            <%= cond do %>
              <% run.type == :load && Map.get(run, :avg_success_rate) -> %>
                {Map.get(run, :avg_success_rate)}%
              <% run.type == :system && run.total_tests && run.total_tests > 0 -> %>
                {Float.round(run.passed_count / run.total_tests * 100, 1)}%
              <% true -> %>
                —
            <% end %>
          </:col>

          <:expanded :let={run}>
            <.expanded_run_details
              run={run}
              data={Map.get(@expanded_data, run.id, %{loading: true})}
            />
          </:expanded>
        </.reactive_expandable_table>

        <%!-- Pagination --%>
        <.reactive_pagination
          :if={@total_count > @per_page}
          current_page={@current_page}
          total_pages={@total_pages}
          total_count={@total_count}
          per_page={@per_page}
          prev_event="prev_page"
          next_event="next_page"
          goto_event="goto_page"
        />
      </div>
    </Layouts.app>
    """
  end

  # Components

  defp collapsible_section(assigns) do
    ~H"""
    <div class="mb-6">
      <button
        type="button"
        phx-click={@toggle_event}
        class="flex items-center gap-1.5 mb-3 text-left hover:bg-gray-50 dark:hover:bg-gray-800 rounded transition-colors p-1 -m-1"
      >
        <.icon
          name={if(@collapsed, do: "hero-chevron-right", else: "hero-chevron-down")}
          class="w-4 h-4 text-gray-500"
        />
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">{@title}</h2>
      </button>
      <div :if={!@collapsed}>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  defp expanded_run_details(%{data: %{loading: true}} = assigns) do
    ~H"""
    <.details_loading message="Loading run details..." />
    """
  end

  defp expanded_run_details(%{run: %{type: :system}} = assigns) do
    ~H"""
    <div class="space-y-4">
      <.details_grid>
        <.details_section title="Run Info">
          <.details_field label="Git SHA" value={@run.git_sha || "—"} monospace />
          <.details_field label="Branch" value={@run.git_branch || "—"} />
          <.details_field label="Trigger" value={to_string(@run.trigger)} />
          <.details_field
            label="Duration"
            value={format_duration(@run.started_at, @run.finished_at)}
          />
          <%= if @run.git_commit_message do %>
            <.details_field label="Commit" value={@run.git_commit_message} />
          <% end %>
        </.details_section>
        <.details_section title="Test Summary">
          <.details_field label="Total Tests" value={to_string(@run.total_tests || 0)} />
          <.details_field label="Passed" value={to_string(@run.passed_count || 0)} />
          <.details_field label="Failed" value={to_string(@run.failed_count || 0)} />
          <.details_field label="Skipped" value={to_string(@run.skipped_count || 0)} />
        </.details_section>
      </.details_grid>

      <%= if @data[:test_results] && @data.test_results != [] do %>
        <div class="mt-4">
          <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
            Test Results ({length(@data.test_results)} files)
          </h4>
          <div class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden">
            <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700 text-sm">
              <thead class="bg-gray-50 dark:bg-gray-900">
                <tr>
                  <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
                    File
                  </th>
                  <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 uppercase">
                    Status
                  </th>
                  <th class="px-3 py-1.5 text-right text-xs font-medium text-gray-500 uppercase">
                    Duration
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
                <%= for result <- @data.test_results do %>
                  <tr>
                    <td class="px-3 py-1.5 font-mono text-xs">{result.test_file}</td>
                    <td class="px-3 py-1.5">
                      <.obs_status_badge status={result.status} />
                    </td>
                    <td class="px-3 py-1.5 text-right text-gray-500">
                      <%= if result.duration_ms do %>
                        {result.duration_ms}ms
                      <% end %>
                    </td>
                  </tr>
                  <%= if result.error_message do %>
                    <tr>
                      <td colspan="3" class="px-3 py-2 bg-red-50 dark:bg-red-900/10">
                        <details>
                          <summary class="text-xs text-red-600 cursor-pointer">
                            Error details
                          </summary>
                          <pre class="mt-1 text-xs overflow-auto max-h-40 whitespace-pre-wrap">{result.error_message}</pre>
                          <%= if result.stacktrace do %>
                            <pre class="mt-1 text-xs overflow-auto max-h-32 text-gray-500 whitespace-pre-wrap">{result.stacktrace}</pre>
                          <% end %>
                        </details>
                      </td>
                    </tr>
                  <% end %>
                <% end %>
              </tbody>
            </table>
          </div>
        </div>
      <% end %>

      <%= if @run.raw_output do %>
        <.details_collapsible title="Raw Output" id={"raw-output-#{@run.id}"}>
          <pre class="text-xs overflow-auto max-h-60 whitespace-pre-wrap">{@run.raw_output}</pre>
        </.details_collapsible>
      <% end %>
    </div>
    """
  end

  defp expanded_run_details(%{run: %{type: :load}} = assigns) do
    assigns = assign(assigns, :summary, load_metric_summary(assigns.data[:metrics] || []))

    ~H"""
    <div class="space-y-4">
      <.details_grid>
        <.details_section title="Run Info">
          <.details_field label="Protocol" value={@run.protocol || "—"} />
          <.details_field label="Git SHA" value={@run.git_sha || "—"} monospace />
          <.details_field label="Branch" value={@run.git_branch || "—"} />
          <.details_field label="Trigger" value={to_string(@run.trigger)} />
          <.details_field
            label="Duration"
            value={format_duration(@run.started_at, @run.finished_at)}
          />
        </.details_section>
        <.details_section title="Test Summary">
          <.details_field label="Scenarios" value={to_string(@run.total_tests || 0)} />
          <.details_field label="Status" value={to_string(@run.status)} />
        </.details_section>
      </.details_grid>

      <%!-- Key Metrics Summary Cards --%>
      <%= if @summary != %{} do %>
        <div class="grid grid-cols-2 sm:grid-cols-4 gap-3">
          <%= if @summary[:throughput] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 mb-1">Avg Throughput</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.throughput, "req/s")}
              </div>
              <div class="text-xs text-gray-400">req/s</div>
            </div>
          <% end %>
          <%= if @summary[:p50_latency] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 mb-1">P50 Latency</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.p50_latency, "ms")}
              </div>
              <div class="text-xs text-gray-400">ms (median)</div>
            </div>
          <% end %>
          <%= if @summary[:p95_latency] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 mb-1">P95 Latency</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.p95_latency, "ms")}
              </div>
              <div class="text-xs text-gray-400">ms</div>
            </div>
          <% end %>
          <%= if @summary[:success_rate] do %>
            <div class={[
              "rounded-lg p-3 border",
              if(@summary.success_rate >= 99.0,
                do: "bg-green-50 dark:bg-green-900/10 border-green-200 dark:border-green-800",
                else: "bg-red-50 dark:bg-red-900/10 border-red-200 dark:border-red-800"
              )
            ]}>
              <div class="text-xs text-gray-500 mb-1">Success Rate</div>
              <div class={[
                "text-lg font-bold font-mono",
                if(@summary.success_rate >= 99.0,
                  do: "text-green-700 dark:text-green-400",
                  else: "text-red-700 dark:text-red-400"
                )
              ]}>
                {Float.round(@summary.success_rate, 1)}%
              </div>
              <div class="text-xs text-gray-400">avg across scenarios</div>
            </div>
          <% end %>
        </div>
        <%= if @summary[:proxy_overhead_pct] do %>
          <div class="text-sm text-gray-500">
            Proxy overhead:
            <span class="font-mono font-medium">{Float.round(@summary.proxy_overhead_pct, 1)}%</span>
            slower than direct
          </div>
        <% end %>
      <% end %>

      <%!-- Per-Scenario Details --%>
      <%= if @data[:metrics] && @data.metrics != [] do %>
        <div class="space-y-3">
          <%= for {scenario_number, scenario_metrics} <- group_metrics(@data.metrics) do %>
            <% table = build_comparison_table(scenario_metrics) %>
            <.details_collapsible
              title={scenario_name(scenario_number)}
              id={"scenario-#{@run.id}-#{scenario_number}"}
              expanded={scenario_number == 1}
            >
              <div class="overflow-x-auto">
                <table class="w-full text-sm">
                  <thead>
                    <tr class="border-b border-gray-200 dark:border-gray-700">
                      <th class="text-left py-1 pr-4 text-xs font-medium text-gray-400 uppercase tracking-wider">
                        Metric
                      </th>
                      <th class="text-right py-1 px-4 text-xs font-medium text-gray-400 uppercase tracking-wider">
                        Direct
                      </th>
                      <th class="text-right py-1 px-4 text-xs font-medium text-gray-400 uppercase tracking-wider">
                        Proxy
                      </th>
                      <th class="text-right py-1 pl-4 text-xs font-medium text-gray-400 uppercase tracking-wider">
                        Overhead
                      </th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-gray-100 dark:divide-gray-800">
                    <%= for {label, proxy_val, direct_val, unit} <- table.rows do %>
                      <tr>
                        <td class="py-1 pr-4 text-gray-500">{label}</td>
                        <td class="py-1 px-4 text-right font-mono">
                          <%= if direct_val do %>
                            {format_metric_value(direct_val, unit)}
                            <span class="text-gray-400 text-xs">{unit}</span>
                          <% else %>
                            <span class="text-gray-300">—</span>
                          <% end %>
                        </td>
                        <td class="py-1 px-4 text-right font-mono">
                          <%= if proxy_val do %>
                            {format_metric_value(proxy_val, unit)}
                            <span class="text-gray-400 text-xs">{unit}</span>
                          <% else %>
                            <span class="text-gray-300">—</span>
                          <% end %>
                        </td>
                        <td class="py-1 pl-4 text-right font-mono text-xs">
                          <.overhead_cell proxy={proxy_val} direct={direct_val} unit={unit} />
                        </td>
                      </tr>
                    <% end %>
                  </tbody>
                </table>
              </div>
              <div class="mt-2 flex flex-wrap gap-4 text-xs text-gray-400">
                <%= if table.overhead do %>
                  <span>
                    Proxy overhead:
                    <span class="font-mono font-medium">{Float.round(table.overhead, 1)}%</span>
                  </span>
                <% end %>
                <%= if table.concurrency do %>
                  <span>Concurrency: <span class="font-mono">{round(table.concurrency)}</span></span>
                <% end %>
                <%= if table.total_requests do %>
                  <span>
                    Total requests: <span class="font-mono">{round(table.total_requests)}</span>
                  </span>
                <% end %>
              </div>
            </.details_collapsible>
          <% end %>
        </div>
      <% end %>

      <%= if @run.raw_output do %>
        <.details_collapsible title="Raw Output" id={"raw-output-#{@run.id}"}>
          <pre class="text-xs overflow-auto max-h-60 whitespace-pre-wrap">{@run.raw_output}</pre>
        </.details_collapsible>
      <% end %>
    </div>
    """
  end

  defp overhead_cell(%{proxy: nil} = assigns) do
    ~H"""
    <span class="text-gray-300">—</span>
    """
  end

  defp overhead_cell(%{direct: nil} = assigns) do
    ~H"""
    <span class="text-gray-300">—</span>
    """
  end

  defp overhead_cell(%{proxy: proxy, direct: direct, unit: unit} = assigns) do
    # For throughput/req/s: higher proxy = better (negative overhead is good)
    # For latency/ms: higher proxy = worse (positive overhead is bad)
    # For rates (%): skip overhead
    assigns =
      cond do
        unit in ["%", "errors"] ->
          assign(assigns, :overhead, nil)

        direct == 0 or direct == 0.0 ->
          assign(assigns, :overhead, nil)

        unit == "req/s" ->
          pct = Float.round((1.0 - proxy / direct) * 100, 1)
          assign(assigns, :overhead, pct)

        true ->
          pct = Float.round((proxy / direct - 1.0) * 100, 1)
          assign(assigns, :overhead, pct)
      end

    ~H"""
    <%= if @overhead do %>
      <span class={[
        if(@overhead > 5,
          do: "text-red-500",
          else: if(@overhead < -5, do: "text-green-500", else: "text-gray-400")
        )
      ]}>
        <%= cond do %>
          <% @overhead > 0 -> %>
            +{@overhead}%
          <% @overhead < 0 -> %>
            {@overhead}%
          <% true -> %>
            0%
        <% end %>
      </span>
    <% else %>
      <span class="text-gray-300">—</span>
    <% end %>
    """
  end

  defp obs_status_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      status_class(@status)
    ]}>
      {@status}
    </span>
    """
  end

  defp status_class(:passed),
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"

  defp status_class(:pass),
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"

  defp status_class(:failed), do: "bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400"
  defp status_class(:fail), do: "bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400"

  defp status_class(:running),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"

  defp status_class(:pending), do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-400"
  defp status_class(:skip), do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-400"

  defp status_class(:error),
    do: "bg-orange-100 text-orange-800 dark:bg-orange-900/30 dark:text-orange-400"

  defp status_class(_), do: "bg-gray-100 text-gray-600"

  defp format_table_datetime(nil, _timezone), do: "—"

  defp format_table_datetime(datetime, timezone) do
    diff_seconds = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff_seconds < 60 -> "#{diff_seconds}s ago"
      diff_seconds < 3600 -> "#{div(diff_seconds, 60)}m ago"
      diff_seconds < 86_400 -> "#{div(diff_seconds, 3600)}h ago"
      true -> format_absolute_datetime(datetime, timezone)
    end
  end

  defp format_absolute_datetime(nil, _timezone), do: ""

  defp format_absolute_datetime(datetime, timezone) do
    case DateTime.shift_zone(datetime, timezone) do
      {:ok, local_time} ->
        Calendar.strftime(local_time, "%Y-%m-%d %H:%M:%S")

      {:error, reason} ->
        Logger.warning(
          "Observatory: timezone conversion failed for #{timezone}: #{inspect(reason)}"
        )

        Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S")
    end
  end

  defp format_duration(nil, _), do: "—"
  defp format_duration(_, nil), do: "Running..."

  defp format_duration(started_at, finished_at) do
    diff = DateTime.diff(finished_at, started_at, :second)

    cond do
      diff < 60 -> "#{diff}s"
      diff < 3600 -> "#{div(diff, 60)}m #{rem(diff, 60)}s"
      true -> "#{div(diff, 3600)}h #{div(rem(diff, 3600), 60)}m"
    end
  end

  defp group_metrics(metrics) do
    metrics
    |> Enum.group_by(& &1.scenario_number)
    |> Enum.sort_by(fn {num, _} -> num end)
  end

  defp scenario_name(1), do: "Scenario 1: Light load"
  defp scenario_name(2), do: "Scenario 2: Medium load"
  defp scenario_name(3), do: "Scenario 3: Heavy load"
  defp scenario_name(4), do: "Scenario 4: Peak load"
  defp scenario_name(5), do: "Scenario 5: Overload"
  defp scenario_name(n), do: "Scenario #{n}"

  defp format_metric_value(value, "us") when value >= 1_000_000 do
    "#{Float.round(value / 1_000_000, 2)}s"
  end

  defp format_metric_value(value, "us") when value >= 1000 do
    "#{Float.round(value / 1000, 1)}ms"
  end

  defp format_metric_value(value, "ms") when value >= 1000 do
    "#{Float.round(value / 1000, 2)}s"
  end

  defp format_metric_value(value, "req/s") do
    if value >= 1000 do
      "#{Float.round(value / 1000, 1)}K"
    else
      "#{Float.round(value, 1)}"
    end
  end

  defp format_metric_value(value, _unit) do
    if value == Float.round(value) do
      "#{round(value)}"
    else
      "#{Float.round(value, 2)}"
    end
  end

  defp load_metric_summary(metrics) when metrics == [], do: %{}

  defp load_metric_summary(metrics) do
    # Average key metrics across all scenarios
    avg_metric = fn name ->
      vals =
        metrics
        |> Enum.filter(&(&1.metric_name == name))
        |> Enum.map(& &1.value)

      if vals != [], do: Enum.sum(vals) / length(vals), else: nil
    end

    %{
      throughput: avg_metric.("throughput"),
      p50_latency: avg_metric.("p50_latency"),
      p95_latency: avg_metric.("p95_latency"),
      success_rate: avg_metric.("success_rate"),
      proxy_overhead_pct: avg_metric.("proxy_overhead_pct")
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # Rows shown side-by-side: {label, proxy_metric_name, direct_metric_name}
  @comparison_rows [
    {"Throughput", "throughput", "direct_throughput", "req/s"},
    {"P50 Latency", "p50_latency", "direct_p50_latency", "ms"},
    {"Avg Latency", "avg_latency", "direct_avg_latency", "ms"},
    {"P95 Latency", "p95_latency", "direct_p95_latency", "ms"},
    {"Max Latency", "max_latency", "direct_max_latency", "ms"},
    {"Min Latency", "min_latency", "direct_min_latency", "ms"},
    {"Success Rate", "success_rate", "direct_success_rate", "%"},
    {"Error Rate", "error_rate", "direct_error_rate", "%"},
    {"Error Count", "error_count", "direct_error_count", "errors"},
    {"Duration", "duration", "direct_duration", "ms"}
  ]

  defp build_comparison_table(scenario_metrics) do
    by_name = Map.new(scenario_metrics, &{&1.metric_name, &1.value})

    rows =
      Enum.map(@comparison_rows, fn {label, proxy_key, direct_key, unit} ->
        proxy_val = Map.get(by_name, proxy_key)
        direct_val = Map.get(by_name, direct_key)
        {label, proxy_val, direct_val, unit}
      end)
      |> Enum.filter(fn {_label, proxy, direct, _unit} ->
        proxy != nil or direct != nil
      end)

    overhead = Map.get(by_name, "proxy_overhead_pct")
    concurrency = Map.get(by_name, "concurrency")
    total_requests = Map.get(by_name, "total_requests")

    %{rows: rows, overhead: overhead, concurrency: concurrency, total_requests: total_requests}
  end

  # Data loading

  defp goto_page(socket, page) do
    actor = ReactiveProxy.SystemActor.new()
    {runs, total_count} = get_runs_with_count(socket.assigns.filters, page, actor)
    total_pages = max(ceil(total_count / @page_size), 1)

    {:noreply,
     socket
     |> stream(:runs, runs, reset: true)
     |> assign(
       current_page: page,
       total_count: total_count,
       displayed_count: length(runs),
       total_pages: total_pages,
       expanded_ids: MapSet.new(),
       expanded_data: %{}
     )}
  end

  defp load_expanded_data(socket, run_id) do
    actor = ReactiveProxy.SystemActor.new()

    case get_run_by_id(run_id, actor) do
      nil ->
        socket

      run ->
        data =
          case run.type do
            :system ->
              case TestResult
                   |> Ash.Query.filter(test_run_id == ^run_id)
                   |> Ash.Query.sort([:status, :test_file])
                   |> Ash.read(actor: actor) do
                {:ok, results} ->
                  %{test_results: results}

                {:error, error} ->
                  Logger.error(
                    "Observatory: failed to load test results for run #{run_id}: #{inspect(error)}"
                  )

                  %{test_results: []}
              end

            :load ->
              case PerformanceMetric
                   |> Ash.Query.filter(test_run_id == ^run_id)
                   |> Ash.Query.sort([:scenario_number, :metric_name])
                   |> Ash.read(actor: actor) do
                {:ok, metrics} ->
                  %{metrics: metrics}

                {:error, error} ->
                  Logger.error(
                    "Observatory: failed to load metrics for run #{run_id}: #{inspect(error)}"
                  )

                  %{metrics: []}
              end
          end

        assign(socket, expanded_data: Map.put(socket.assigns.expanded_data, run_id, data))
    end
  end

  defp force_restream_run(socket, run_id) do
    actor = ReactiveProxy.SystemActor.new()

    case get_run_by_id(run_id, actor) do
      nil -> socket
      run -> stream_insert(socket, :runs, run)
    end
  end

  defp reload_stream(socket, actor) do
    {runs, total_count} =
      get_runs_with_count(socket.assigns.filters, socket.assigns.current_page, actor)

    total_pages = max(ceil(total_count / @page_size), 1)

    socket
    |> stream(:runs, runs, reset: true)
    |> assign(
      total_count: total_count,
      displayed_count: length(runs),
      total_pages: total_pages,
      expanded_ids: MapSet.new(),
      expanded_data: %{}
    )
  end

  # Trend data loading (from trends.ex)

  defp load_trend_data(socket) do
    case socket.assigns.trends_tab do
      "system" -> load_system_trend(socket)
      "load" -> load_load_trend(socket)
      _ -> load_system_trend(socket)
    end
  end

  defp load_system_trend(socket) do
    actor = ReactiveProxy.SystemActor.new()
    cutoff = time_cutoff(socket.assigns.time_range)

    runs =
      case TestRun
           |> Ash.Query.filter(type == :system and status in [:passed, :failed])
           |> maybe_filter_cutoff(cutoff)
           |> Ash.Query.sort(started_at: :asc)
           |> Ash.read(actor: actor) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Observatory: failed to load system trend data: #{inspect(error)}")
          []
      end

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
    |> assign(system_trend_empty?: series_data == [])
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
  end

  defp load_load_trend(socket) do
    actor = ReactiveProxy.SystemActor.new()
    cutoff = time_cutoff(socket.assigns.time_range)
    protocol = socket.assigns.protocol
    scenario_number = String.to_integer(socket.assigns.scenario)

    latency_metrics = [
      {"p50_latency", "P50"},
      {"p95_latency", "P95"},
      {"avg_latency", "Avg"}
    ]

    latency_series =
      Enum.map(latency_metrics, fn {metric_name, label} ->
        data = load_metric_trend(metric_name, scenario_number, protocol, cutoff, actor)
        %{name: label, data: data}
      end)

    proxy_throughput = load_metric_trend("throughput", scenario_number, protocol, cutoff, actor)

    direct_throughput =
      load_metric_trend("direct_throughput", scenario_number, protocol, cutoff, actor)

    proxy_avg_latency = load_metric_trend("avg_latency", scenario_number, protocol, cutoff, actor)

    direct_avg_latency =
      load_metric_trend("direct_avg_latency", scenario_number, protocol, cutoff, actor)

    error_data = load_metric_trend("error_rate", scenario_number, protocol, cutoff, actor)

    has_data =
      Enum.any?(latency_series, fn s -> s.data != [] end) or
        proxy_throughput != [] or
        direct_throughput != [] or
        proxy_avg_latency != [] or
        direct_avg_latency != [] or
        error_data != []

    socket
    |> assign(load_trend_empty?: not has_data)
    |> push_event("observatory:init", %{
      chart_id: "latency-chart",
      series_names: ["P50", "P95", "Avg"],
      y_label: "Latency (ms)",
      y_format: "ms",
      colors: ["#3B82F6", "#F59E0B", "#EF4444"]
    })
    |> push_event("observatory:data", %{
      chart_id: "latency-chart",
      series: latency_series
    })
    |> push_event("observatory:init", %{
      chart_id: "throughput-chart",
      series_names: ["Proxy", "Direct"],
      y_label: "Requests/s",
      y_format: "rps",
      colors: ["#3B82F6", "#10B981"]
    })
    |> push_event("observatory:data", %{
      chart_id: "throughput-chart",
      series: [
        %{name: "Proxy", data: proxy_throughput},
        %{name: "Direct", data: direct_throughput}
      ]
    })
    |> push_event("observatory:init", %{
      chart_id: "response-time-chart",
      series_names: ["Proxy", "Direct"],
      y_label: "Avg Response Time",
      y_format: "ms",
      colors: ["#3B82F6", "#10B981"]
    })
    |> push_event("observatory:data", %{
      chart_id: "response-time-chart",
      series: [
        %{name: "Proxy", data: proxy_avg_latency},
        %{name: "Direct", data: direct_avg_latency}
      ]
    })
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

    case query |> Ash.read(actor: actor) do
      {:ok, metrics} ->
        Enum.map(metrics, fn m ->
          ts = (m.test_run && m.test_run.started_at) || m.inserted_at
          %{x: DateTime.to_unix(ts, :millisecond), y: m.value}
        end)

      {:error, error} ->
        Logger.error("Observatory: failed to load metric trend data: #{inspect(error)}")
        []
    end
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

  # Data queries

  defp get_runs_with_count(filters, page, actor) do
    base_query = apply_filters(TestRun, filters)

    total =
      case Ash.count(base_query, actor: actor) do
        {:ok, count} ->
          count

        {:error, error} ->
          Logger.error("Observatory: failed to count runs: #{inspect(error)}")
          0
      end

    runs =
      case base_query
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.Query.limit(@page_size)
           |> Ash.Query.offset((page - 1) * @page_size)
           |> Ash.read(actor: actor) do
        {:ok, results} ->
          attach_load_success_rates(results)

        {:error, error} ->
          Logger.error("Observatory: failed to load runs: #{inspect(error)}")
          []
      end

    {runs, total}
  end

  defp attach_load_success_rates(runs) do
    load_run_ids =
      runs
      |> Enum.filter(&(&1.type == :load))
      |> Enum.map(& &1.id)

    if load_run_ids == [] do
      runs
    else
      rates = compute_avg_success_rates(load_run_ids)

      Enum.map(runs, fn run ->
        case Map.get(rates, run.id) do
          nil -> run
          rate -> Map.put(run, :avg_success_rate, rate)
        end
      end)
    end
  end

  # Raw SQL for performance: aggregate query across many run_ids.
  # This bypasses Ash policies but is only used for display-level read access
  # and the run_ids are already filtered through Ash above.
  defp compute_avg_success_rates(run_ids) do
    # Convert string UUIDs to raw binary for Postgrex
    binary_ids = Enum.map(run_ids, fn id -> Ecto.UUID.dump!(id) end)
    placeholders = Enum.map_join(1..length(binary_ids), ", ", fn i -> "$#{i}" end)

    query = """
    SELECT test_run_id, AVG(value) as avg_rate
    FROM observatory_performance_metrics
    WHERE metric_name = 'success_rate'
      AND test_run_id IN (#{placeholders})
    GROUP BY test_run_id
    """

    case ReactiveProxy.Repo.query(query, binary_ids) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [id, rate] ->
          {Ecto.UUID.load!(id), Float.round(rate, 1)}
        end)

      {:error, error} ->
        Logger.error("Failed to compute avg success rates: #{inspect(error)}")
        %{}
    end
  end

  defp apply_filters(query, filters) do
    query
    # Always hide parent wrapper rows (load runs with no protocol). These are internal
    # orchestrator records that group per-protocol child runs — they should never be
    # surfaced in the UI. Keep in sync with wrapper_run?/1 for PubSub live updates.
    |> Ash.Query.filter(not (type == :load and (is_nil(protocol) or protocol == "")))
    |> maybe_filter_type(filters["type"])
    |> maybe_filter_status(filters["status"])
  end

  defp maybe_filter_type(query, nil), do: query
  defp maybe_filter_type(query, ""), do: query

  @valid_types ~w(system load)
  defp maybe_filter_type(query, type) when type in @valid_types do
    type = String.to_existing_atom(type)
    Ash.Query.filter(query, type == ^type)
  end

  defp maybe_filter_type(query, _type), do: query

  defp maybe_filter_status(query, nil), do: query
  defp maybe_filter_status(query, ""), do: query

  @valid_statuses ~w(passed failed error running pending)
  defp maybe_filter_status(query, status) when status in @valid_statuses do
    status = String.to_existing_atom(status)
    Ash.Query.filter(query, status == ^status)
  end

  defp maybe_filter_status(query, _status), do: query

  defp count_active_filters(filters) do
    Enum.count(filters, fn {_k, v} -> v != "" and not is_nil(v) end)
  end

  defp get_run_by_id(id, actor) do
    case Ash.get(TestRun, id, actor: actor) do
      {:ok, run} ->
        [run] |> attach_load_success_rates() |> List.first()

      {:error, error} ->
        Logger.error("Observatory: failed to get run #{id}: #{inspect(error)}")
        nil
    end
  end

  defp run_passes_filters?(run, filters) do
    not wrapper_run?(run) and
      filter_matches?(filters["type"], run.type) and
      filter_matches?(filters["status"], run.status)
  end

  defp wrapper_run?(%{type: :load, protocol: nil}), do: true
  defp wrapper_run?(%{type: :load, protocol: ""}), do: true
  defp wrapper_run?(_), do: false

  defp filter_matches?(nil, _value), do: true
  defp filter_matches?("", _value), do: true
  defp filter_matches?(filter, value), do: to_string(value) == filter

  defp count_filtered_runs(filters, actor) do
    case apply_filters(TestRun, filters) |> Ash.count(actor: actor) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("Observatory: failed to count filtered runs: #{inspect(error)}")
        0
    end
  end

  defp has_active_run?(type, actor) do
    case TestRun
         |> Ash.Query.filter(type == ^type and status in [:pending, :running])
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, runs} ->
        Enum.any?(runs)

      {:error, error} ->
        Logger.error("Observatory: failed to check active runs: #{inspect(error)}")
        false
    end
  end

  # URL state helpers

  defp validated_param(nil, _valid_values, default), do: default

  defp validated_param(val, valid_values, default) do
    if val in valid_values, do: val, else: default
  end

  defp build_url_params(params, values) do
    base = %{
      "trends_tab" => values.trends_tab,
      "time_range" => values.time_range,
      "protocol" => values.protocol,
      "scenario" => values.scenario,
      "trends_collapsed" => to_string(values.trends_collapsed),
      "filters_collapsed" => to_string(values.filters_collapsed),
      "filter_type" => values.filter_type,
      "filter_status" => values.filter_status
    }

    # Preserve tenant_id from URL params if present
    case params["tenant_id"] do
      nil -> base
      "" -> base
      tid -> Map.put(base, "tenant_id", tid)
    end
  end

  defp build_compare_path(selected_runs, url_params) when is_struct(selected_runs, MapSet) do
    sorted = selected_runs |> MapSet.to_list() |> Enum.sort()

    if length(sorted) < 2 do
      "/observatory"
    else
      [run1, run2 | _] = sorted
      query = %{"run1" => run1, "run2" => run2}

      query =
        case Map.get(url_params, "tenant_id") do
          nil -> query
          "" -> query
          tid -> Map.put(query, "tenant_id", tid)
        end

      "/observatory/compare?" <> URI.encode_query(query)
    end
  end

  defp build_observatory_uri(params) when is_map(params) do
    # Remove params that match defaults to keep URL clean
    clean_params =
      params
      |> Enum.reject(fn {key, val} ->
        val == "" or is_nil(val) or Map.get(@defaults, key) == val
      end)
      |> Enum.into(%{})

    if map_size(clean_params) > 0 do
      "/observatory?" <> URI.encode_query(clean_params)
    else
      "/observatory"
    end
  end
end
