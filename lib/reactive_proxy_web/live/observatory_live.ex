defmodule ReactiveProxyWeb.ObservatoryLive do
  @moduledoc """
  Dashboard LiveView for the Test Observatory.
  Shows stats, performance trends, and expandable run history table.
  """

  use ReactiveProxyWeb, :live_view

  import ReactiveProxyWeb.Components.ReactiveDetailsView
  use ReactiveProxyWeb.PaletteAction
  import ReactiveProxyWeb.NotificationHelpers, only: [notify_error: 2]
  require Ash.Query
  require Logger

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  alias ReactiveProxy.Observatory

  alias ReactiveProxy.Observatory.{
    LiveOutput,
    PerformanceMetric,
    PullWorker,
    Schedule,
    Target,
    TestResult,
    TestRun,
    TestWorker
  }

  alias ReactiveProxy.Observatory.RunAbort
  alias ReactiveProxy.Search.QueryBuilder

  alias __MODULE__.ConformanceComponents
  alias __MODULE__.DownloadComponents
  alias __MODULE__.ExchangeLink
  alias __MODULE__.PipelineAxes
  alias ReactiveProxyWeb.Periods
  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers

  import ReactiveProxyWeb.ObservatoryLive.ConformanceComponents,
    only: [conformance_diff_block: 1, conformance_case_table: 1]

  import ReactiveProxyWeb.ObservatoryLive.DownloadComponents, only: [download_failure_table: 1]

  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

  @pubsub_topic "observatory:runs"
  @page_size 25

  # Single source of truth for the protocol list lives in the Observatory
  # domain (027) — evaluated at compile time; the lists are identical.
  @load_test_protocols ReactiveProxy.Observatory.protocols()

  @scenario_labels %{1 => "Light", 2 => "Medium", 3 => "Heavy", 4 => "Peak", 5 => "Overload"}

  # Trend charts of the proxy-node metrics: `{metric_name, series label}`,
  # headline metric first. When several combos share the chart only
  # the headline metric is drawn, one line per combo, and the line is named
  # after the combo alone (see `build_node_chart_data/4`) — the card's text
  # says which figure that is, so the legend does not have to repeat it ten
  # times.
  @node_cpu_chart_metrics [
    {"node_cpu_us_per_request_settled", "Including clean-up"},
    {"node_cpu_us_per_request", "Until the last response"}
  ]
  @node_reductions_chart_metrics [
    {"node_reductions_per_request_settled", "Including clean-up"},
    {"node_reductions_per_request", "Until the last response"}
  ]
  @node_memory_chart_metrics [
    {"node_memory_peak_growth", "Highest during the run"},
    {"node_memory_settled_growth", "Left over after the run"},
    {"node_binary_peak_growth", "Highest, binaries only"}
  ]
  @valid_scenarios ~w(1 2 3 4 5)
  @all_scenario_ints Enum.map(@valid_scenarios, &String.to_integer/1)
  # Scenarios below this number are nominal load; at or above is overload.
  # Update if load_test/load_test.exs scenario ordering changes.
  @overload_scenario_threshold 5
  # The run list's Red/Req column reads reductions per request at Heavy load.
  # Light and Medium overstate it (the node's background work is spread over
  # only 100 and 500 requests), Heavy to Overload agree within about 1%, and
  # Heavy is still a normal figure when a run breaks at Peak.
  @run_list_reductions_scenario 3

  @valid_payloads ReactiveProxy.Observatory.payload_sizes()
  @valid_methods ReactiveProxy.Observatory.http_methods()
  @warmup_options ~w(0 1 2 3)

  @chart_colors [
    "#3B82F6",
    "#EF4444",
    "#10B981",
    "#F59E0B",
    "#8B5CF6",
    "#EC4899",
    "#14B8A6",
    "#F97316",
    "#6366F1",
    "#84CC16",
    "#06B6D4",
    "#E11D48"
  ]

  # Default values for URL params - params matching these are omitted from the URL
  @defaults %{
    "tab" => "load",
    "time_range" => "60",
    "protocol" => "http",
    "scenario" => "1",
    "payload" => "small",
    "method" => "get",
    "trend_door" => "",
    "trend_profile" => "",
    "trend_mode" => "",
    "trends_collapsed" => "true",
    "filters_collapsed" => "false",
    "filter_status" => "",
    "filter_payload" => "",
    "filter_protocol" => "",
    "filter_door" => "",
    "filter_profile" => "",
    "filter_mode" => "",
    "filter_suite" => "",
    "filter_target" => "",
    "filter_run_id" => "",
    "show_direct" => "true",
    "page" => "1"
  }

  # Sentinel for the target filter matching runs without a target snapshot
  # (pre-027 rows). Not a plausible target name.
  @no_target_sentinel "__none__"

  @valid_tabs ~w(system load conformance download config)
  # Every status the Status select offers. `cancelled` was missing, so
  # choosing it validated to "" and listed every run instead.
  @valid_filter_statuses ~w(passed failed error running pending cancelled)

  # Target/schedule configuration events are admin-only (027 option B).
  # Hiding the UI is not enough — these are refused server-side too.
  @admin_only_events ~w(new_target edit_target save_target delete_target
                        new_schedule edit_schedule save_schedule toggle_schedule
                        delete_schedule validate_schedule)

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns[:current_user]

    if ReactiveProxy.Features.observatory_enabled?() do
      if connected?(socket) do
        Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, @pubsub_topic)

        # Pairs with the run_created logging below. If a run is created and NO
        # "[Observatory UI] run_created" line appears at all, then no live view
        # was subscribed — a different failure from the handler dropping the
        # run, and the one a tab left open across a server restart would show.
        #
        # At :info deliberately. The dev Logger level IS :info, so debug-level
        # diagnostics are silently discarded — which is exactly how the first
        # attempt at this instrumentation recorded nothing.
        Logger.info(
          "[Observatory UI] mounted and subscribed to #{@pubsub_topic} (pid=#{inspect(self())})"
        )

        # Defer expensive queries until after initial render
        send(self(), :load_deferred_state)
      end

      filters = %{
        "status" => "",
        "payload" => "",
        "protocol" => "",
        "door" => "",
        "profile" => "",
        "mode" => "",
        "suite" => "",
        "target" => ""
      }

      conformance_suites = conformance_suites()

      {:ok,
       socket
       |> stream_configure(:runs, dom_id: &"run-#{&1.id}")
       |> stream(:runs, [])
       |> assign(
         page_title: "Observatory",
         current_scope: current_user,
         # 027 option B: target/schedule configuration and non-local target
         # selection are admin-only.
         admin?: admin_user?(current_user),
         timezone: current_user.timezone || "UTC",
         total_count: 0,
         displayed_count: 0,
         # Top-level tab (system / load)
         active_tab: "load",
         # Filters
         filters: filters,
         filters_collapsed: false,
         active_filter_count: 0,
         filter_errors: %{},
         # Pagination
         current_page: 1,
         total_pages: 1,
         per_page: @page_size,
         # Compare selection
         selected_runs: MapSet.new(),
         # Row expansion
         expanded_ids: MapSet.new(),
         expanded_data: %{},
         # Trigger buttons - start unknown, load async
         system_running?: false,
         load_running?: false,
         system_test_files: [],
         selected_system_test_mode: "all",
         selected_system_test_files: MapSet.new(),
         last_failed_files: [],
         show_system_selector: false,
         # Conformance suites (local target only — no target picker)
         conformance_running?: false,
         conformance_suites: conformance_suites,
         selected_conformance_suites: default_selected_conformance_suites(conformance_suites),
         show_conformance_selector: false,
         conformance_trend_empty?: true,
         conformance_runner_available?: ReactiveProxy.Conformance.runner_available?(),
         # Download verification (037) — local or remote target, one protocol
         # per run.
         download_running?: false,
         # What the Abort buttons can act on, per run type (037-abort).
         abortable: %{},
         selected_download_protocol: "http1",
         show_download_selector: false,
         download_trend_empty?: true,
         download_runner_available?:
           ReactiveProxy.Download.suite_available?(ReactiveProxy.Observatory.runner_root()),
         # Trends
         time_range: "60",
         time_at: "",
         time_anchor: nil,
         protocols: ["http"],
         scenarios: [1],
         payloads: ["small"],
         methods: ["get"],
         # Pipeline axes of the load trend (047); "" is Any. See
         # `PipelineAxes.filter_trend_metrics/4` for why Any on all three
         # draws plain runs only.
         trend_door: "",
         trend_profile: "",
         trend_mode: "",
         pipeline_doors: PipelineAxes.doors(),
         pipeline_profiles: PipelineAxes.profiles(),
         pipeline_modes: PipelineAxes.modes(),
         trends_collapsed: true,
         system_trend_empty?: true,
         trends_loading?: false,
         trends_initialized?: false,
         load_trend_empty?: true,
         load_trend_multi?: false,
         show_direct: true,
         date_from: "",
         date_to: "",
         load_test_protocols: @load_test_protocols,
         selected_load_protocols: MapSet.new(@load_test_protocols),
         selected_payloads: MapSet.new(["small"]),
         selected_methods: MapSet.new(["get"]),
         selected_warmup: "1",
         selected_multiplier: System.get_env("LOAD_TEST_MULTIPLIER") || "1",
         show_load_selector: false,
         # Spec 047: a named pipeline preset (`Observatory.presets/0`); nil
         # means a custom run built from the pickers alone.
         load_presets: Observatory.presets(),
         selected_load_preset: nil,
         # Pipeline axes of a custom run, as on the schedule form: empty
         # profiles = a plain load run.
         selected_load_doors: MapSet.new(),
         selected_load_profiles: MapSet.new(),
         selected_load_modes: MapSet.new(),
         scenario_labels: @scenario_labels,
         all_scenario_ints: @all_scenario_ints,
         valid_payloads: @valid_payloads,
         valid_methods: @valid_methods,
         warmup_options: @warmup_options,
         # Live output streaming
         live_output: %{},
         live_output_subscriptions: MapSet.new(),
         # URL state
         url_params: %{},
         current_uri: "/observatory",
         # Tenant ids used for tenant-aware "Filter HTTP exchanges" links from
         # the run details panels. Resolved lazily in :load_deferred_state so
         # they don't block initial render with a synchronous Ash query.
         load_test_tenant_id: nil,
         system_test_tenant_id: nil,
         # Distinct target-snapshot names for the target filter — loaded in
         # :load_deferred_state
         target_filter_options: [],
         # Config tab (targets & schedules) — data loaded in :load_deferred_state
         targets: [],
         schedules: [],
         active_targets: [],
         runner_available?: Observatory.runner_available?(),
         runner_manifest: Observatory.runner_manifest(),
         show_target_modal: false,
         editing_target: nil,
         target_form: nil,
         show_schedule_modal: false,
         editing_schedule: nil,
         schedule_form: nil,
         # Trigger target selection (defaults to the local target once loaded)
         selected_system_target_id: nil,
         selected_load_target_id: nil
       )}
    else
      {:ok, push_navigate(socket, to: "/")}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    parsed = params |> parse_url_params() |> maybe_demote_config_tab(socket)
    new_filters = parsed.filters
    old_filters = socket.assigns.filters

    # Detect what actually changed (before updating assigns)
    changes = detect_param_changes(parsed, socket.assigns)

    {date_from, date_to} =
      if parsed.time_range == "custom" do
        timezone = socket.assigns.timezone
        now = DateTime.utc_now()

        filled_from =
          if parsed.date_from in ["", nil],
            do: FilterHelpers.format_datetime_local(DateTime.add(now, -10, :hour), timezone),
            else: parsed.date_from

        filled_to =
          if parsed.date_to in ["", nil],
            do: FilterHelpers.format_datetime_local(now, timezone),
            else: parsed.date_to

        {filled_from, filled_to}
      else
        {parsed.date_from, parsed.date_to}
      end

    filter_errors =
      if parsed.time_range == "custom" do
        FilterHelpers.validate_date_range_fields(%{}, date_from, date_to)
      else
        %{}
      end

    socket =
      socket
      |> assign(
        active_tab: parsed.active_tab,
        time_range: parsed.time_range,
        time_at: parsed.time_at,
        time_anchor: Periods.anchor(parsed.time_range, parsed.time_at, socket.assigns.timezone),
        date_from: date_from,
        date_to: date_to,
        protocols: parsed.protocols,
        scenarios: parsed.scenarios,
        payloads: parsed.payloads,
        methods: parsed.methods,
        trend_door: parsed.trend_door,
        trend_profile: parsed.trend_profile,
        trend_mode: parsed.trend_mode,
        trends_collapsed: parsed.trends_collapsed,
        filters_collapsed: parsed.filters_collapsed,
        show_direct: parsed.show_direct,
        url_params: parsed.url_params,
        current_uri: parsed.current_uri,
        filter_errors: filter_errors
      )

    # When tab changes, collapse charts and reset trends
    socket =
      if changes.tab_changed do
        assign(socket, trends_collapsed: true, trends_initialized?: false)
      else
        socket
      end

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> maybe_reload_runs(changes, new_filters, old_filters, parsed.page)
        |> maybe_reload_trends(changes)
      else
        socket
      end

    {:noreply, socket}
  end

  defp parse_url_params(params) do
    active_tab = validated_param(params["tab"], @valid_tabs, @defaults["tab"])

    time_range = params["time_range"] || @defaults["time_range"]
    {date_from, date_to} = parse_date_range(params, time_range)
    # The earlier window the range's ‹ › stepped to, see `Periods`.
    time_at = if time_range == "custom", do: "", else: params["time_at"] || ""
    {protocols, scenarios_str, scenarios, payloads, methods} = parse_multi_select_params(params)

    toggles = parse_toggle_params(params)
    trend_axes = parse_trend_axes_params(params)
    filters = parse_filter_params(params)
    page = parse_page(params["page"])

    url_params =
      build_url_params(params, %{
        tab: active_tab,
        time_range: time_range,
        date_from: date_from,
        date_to: date_to,
        time_at: time_at,
        protocol: serialize_multi_select(protocols, @load_test_protocols),
        scenario: serialize_multi_select(scenarios_str, @valid_scenarios),
        payload: serialize_multi_select(payloads, @valid_payloads),
        method: serialize_multi_select(methods, @valid_methods),
        trend_door: trend_axes.door,
        trend_profile: trend_axes.profile,
        trend_mode: trend_axes.mode,
        trends_collapsed: toggles.trends_collapsed,
        filters_collapsed: toggles.filters_collapsed,
        filter_status: filters["status"],
        filter_payload: filters["payload"],
        filter_protocol: filters["protocol"],
        filter_door: filters["door"],
        filter_profile: filters["profile"],
        filter_mode: filters["mode"],
        filter_suite: filters["suite"],
        filter_target: filters["target"],
        filter_run_id: filters["run_id"],
        show_direct: toggles.show_direct,
        page: page
      })

    %{
      active_tab: active_tab,
      time_range: time_range,
      date_from: date_from,
      date_to: date_to,
      time_at: time_at,
      protocols: protocols,
      scenarios: scenarios,
      payloads: payloads,
      methods: methods,
      trend_door: trend_axes.door,
      trend_profile: trend_axes.profile,
      trend_mode: trend_axes.mode,
      trends_collapsed: toggles.trends_collapsed,
      filters_collapsed: toggles.filters_collapsed,
      show_direct: toggles.show_direct,
      filters: filters,
      page: page,
      url_params: url_params,
      current_uri: build_observatory_uri(url_params)
    }
  end

  # The run list's page, from the URL so a reload lands on it. Anything that
  # is not a whole number above 1 is page 1. A page past the end is clamped
  # by `get_runs_with_count/5`, which is the first to know where the end is.
  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 1 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  # The config tab is admin-only (027 option B). Non-admins requesting
  # ?tab=config silently land on the default tab — no crash, no flash.
  defp maybe_demote_config_tab(%{active_tab: "config"} = parsed, socket) do
    if socket.assigns.admin? do
      parsed
    else
      url_params = Map.delete(parsed.url_params, "tab")

      %{
        parsed
        | active_tab: @defaults["tab"],
          url_params: url_params,
          current_uri: build_observatory_uri(url_params)
      }
    end
  end

  defp maybe_demote_config_tab(parsed, _socket), do: parsed

  defp parse_date_range(params, "custom"),
    do: {params["date_from"] || "", params["date_to"] || ""}

  defp parse_date_range(_params, _time_range), do: {"", ""}

  defp parse_multi_select_params(params) do
    protocols =
      parse_multi_select(params["protocol"] || @defaults["protocol"], @load_test_protocols)

    scenarios_str =
      parse_multi_select(params["scenario"] || @defaults["scenario"], @valid_scenarios)

    payloads =
      parse_multi_select(params["payload"] || @defaults["payload"], @valid_payloads)

    methods = parse_multi_select(params["method"] || @defaults["method"], @valid_methods)

    {protocols, scenarios_str, Enum.map(scenarios_str, &String.to_integer/1), payloads, methods}
  end

  defp parse_trend_axes_params(params) do
    %{
      door: PipelineAxes.door_param(params["trend_door"]),
      profile: PipelineAxes.profile_param(params["trend_profile"]),
      mode: PipelineAxes.mode_param(params["trend_mode"])
    }
  end

  defp parse_toggle_params(params) do
    %{
      trends_collapsed: (params["trends_collapsed"] || @defaults["trends_collapsed"]) == "true",
      filters_collapsed:
        (params["filters_collapsed"] || @defaults["filters_collapsed"]) == "true",
      show_direct: (params["show_direct"] || @defaults["show_direct"]) == "true"
    }
  end

  defp parse_filter_params(params) do
    %{
      "status" => validated_param(params["filter_status"], @valid_filter_statuses, ""),
      "payload" => validated_param(params["filter_payload"], @valid_payloads, ""),
      "protocol" => validated_param(params["filter_protocol"], @load_test_protocols, ""),
      "door" => PipelineAxes.door_param(params["filter_door"]),
      "profile" => PipelineAxes.profile_param(params["filter_profile"]),
      "mode" => PipelineAxes.mode_param(params["filter_mode"]),
      "suite" =>
        validated_param(params["filter_suite"], ReactiveProxy.Conformance.suite_ids(), ""),
      "target" => target_filter_param(params["filter_target"]),
      "run_id" => run_id_filter_param(params["filter_run_id"])
    }
  end

  # The run id an operator pastes in comes off a request header
  # (`x-load-test-run-id`) or a runner log line, so it arrives with stray
  # whitespace as often as not. Anything that is not a uuid is kept as typed
  # and matched as a prefix — the id is only ever a pinned parameter, never
  # interpolated into the query.
  defp run_id_filter_param(value) when is_binary(value), do: String.trim(value)
  defp run_id_filter_param(_value), do: ""

  # Target names are dynamic (they filter on the run's stored snapshot name,
  # so runs from deleted/renamed targets stay filterable) — no fixed valid
  # list to validate against. The value is only ever used as a pinned
  # parameter in the query, never interpolated.
  defp target_filter_param(value) when is_binary(value), do: value
  defp target_filter_param(_value), do: ""

  @time_range_params [:time_range, :time_at, :date_from, :date_to]
  @trend_params [
    :protocols,
    :scenarios,
    :payloads,
    :methods,
    :trend_door,
    :trend_profile,
    :trend_mode,
    :show_direct
  ]

  defp any_changed?(parsed, assigns, keys),
    do: Enum.any?(keys, &(Map.fetch!(parsed, &1) != Map.fetch!(assigns, &1)))

  defp detect_param_changes(parsed, assigns) do
    initial_load = not assigns.trends_initialized?

    time_range_changed = any_changed?(parsed, assigns, @time_range_params)
    trend_params_changed = any_changed?(parsed, assigns, @trend_params)

    tab_changed = parsed.active_tab != assigns.active_tab

    %{
      initial_load: initial_load,
      tab_changed: tab_changed,
      time_range_changed: time_range_changed,
      trends_need_reload:
        (initial_load or time_range_changed or trend_params_changed) and not tab_changed
    }
  end

  # The page comes from the URL like everything else: the pager patches it in,
  # and every change that re-queries from the top — a filter, the tab, the
  # time range, Clear — patches it out, so it arrives here as 1.
  defp maybe_reload_runs(socket, changes, new_filters, old_filters, page) do
    if socket.assigns.active_tab != "config" and
         (changes.initial_load or changes.tab_changed or new_filters != old_filters or
            changes.time_range_changed or page != socket.assigns.current_page) do
      actor = ReactiveProxy.SystemActor.new()
      bounds = time_range_bounds(socket)
      tab_type = socket.assigns.active_tab

      {runs, total_count, shown_page} =
        get_runs_with_count(new_filters, page, actor, bounds, tab_type)

      active_count = count_active_filters(new_filters)
      total_pages = max(ceil(total_count / @page_size), 1)

      socket
      |> put_clamped_page(page, shown_page)
      |> stream(:runs, runs, reset: true)
      |> assign(
        filters: new_filters,
        active_filter_count: active_count,
        total_count: total_count,
        displayed_count: length(runs),
        current_page: shown_page,
        total_pages: total_pages,
        expanded_ids: MapSet.new(),
        expanded_data: %{}
      )
      |> unsubscribe_all_live_output()
    else
      socket
    end
  end

  # A page past the end (a shared link, runs deleted since) shows the last
  # page. The URL is left as it is, but `url_params` takes the page shown:
  # every later patch is built from it, and carrying the 9 on would re-run
  # this clamp on each one.
  defp put_clamped_page(socket, page, page), do: socket

  defp put_clamped_page(socket, _requested, shown_page) do
    url_params = Map.put(socket.assigns.url_params, "page", to_string(shown_page))
    assign(socket, url_params: url_params, current_uri: build_observatory_uri(url_params))
  end

  defp maybe_reload_trends(socket, changes) do
    if socket.assigns.active_tab != "config" and changes.trends_need_reload and
         not socket.assigns.trends_collapsed do
      send(self(), :refresh_trend_charts)
      assign(socket, trends_loading?: true, trends_initialized?: true)
    else
      socket
    end
  end

  # Tab switching

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) when tab in @valid_tabs do
    url_params =
      socket.assigns.url_params
      |> Map.put("tab", tab)
      |> Map.put("trends_collapsed", "true")
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Filter events

  def handle_event("update_filters", %{"filters" => new_filters}, socket) do
    url_params =
      socket.assigns.url_params
      |> Map.put("filter_status", new_filters["status"] || "")
      |> Map.put("filter_payload", new_filters["payload"] || "")
      |> Map.put("filter_protocol", new_filters["protocol"] || "")
      |> Map.put("filter_door", new_filters["door"] || "")
      |> Map.put("filter_profile", new_filters["profile"] || "")
      |> Map.put("filter_mode", new_filters["mode"] || "")
      |> Map.put("filter_suite", new_filters["suite"] || "")
      |> Map.put("filter_target", new_filters["target"] || "")
      # Normalised here as well as in `parse_filter_params/1`: this handler
      # writes the URL the patch navigates to, so leaving the form's raw text
      # in would put the untrimmed value in the address bar for the round
      # trip, and anything built from `url_params` before the patch lands.
      |> Map.put("filter_run_id", run_id_filter_param(new_filters["run_id"]))
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("clear_filters", _, socket) do
    url_params =
      socket.assigns.url_params
      |> Map.delete("filter_status")
      |> Map.delete("filter_payload")
      |> Map.delete("filter_protocol")
      |> Map.delete("filter_door")
      |> Map.delete("filter_profile")
      |> Map.delete("filter_mode")
      |> Map.delete("filter_suite")
      |> Map.delete("filter_target")
      |> Map.delete("filter_run_id")
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("toggle_filters", _, socket) do
    new_val = !socket.assigns.filters_collapsed
    url_params = Map.put(socket.assigns.url_params, "filters_collapsed", to_string(new_val))
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Trigger events

  def handle_event("trigger_system", _, socket) do
    cond do
      not socket.assigns.runner_available? ->
        {:noreply, put_flash(socket, :error, "Test runner is not available on this deployment")}

      TestRun.has_active_run?(:system) ->
        {:noreply, put_flash(socket, :error, "A system test is already running")}

      true ->
        files = resolve_system_test_files(socket.assigns)

        config =
          case files do
            :all -> %{}
            list -> %{"test_files" => list}
          end

        case enqueue_pull_worker(socket, "system", config) do
          {:ok, _job} ->
            {:noreply, assign(socket, system_running?: true, show_system_selector: false)}

          {:error, reason} ->
            Logger.error("Observatory: failed to enqueue system test: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Failed to start system tests")}
        end
    end
  end

  def handle_event("select_system_test_mode", %{"mode" => mode}, socket) do
    socket = assign(socket, selected_system_test_mode: mode)

    socket =
      if mode == "failed" do
        assign(socket, last_failed_files: last_failed_system_test_files())
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("toggle_system_test_file", %{"file" => file}, socket) do
    if file in socket.assigns.system_test_files do
      selected = socket.assigns.selected_system_test_files

      selected =
        if MapSet.member?(selected, file),
          do: MapSet.delete(selected, file),
          else: MapSet.put(selected, file)

      {:noreply,
       assign(socket, selected_system_test_files: selected, selected_system_test_mode: "pick")}
    else
      {:noreply, socket}
    end
  end

  def handle_event("trigger_load", _, socket) do
    protocols = MapSet.to_list(socket.assigns.selected_load_protocols)
    payloads = MapSet.to_list(socket.assigns.selected_payloads)
    # In display order, whatever order the pills were toggled in.
    methods = Enum.filter(@valid_methods, &MapSet.member?(socket.assigns.selected_methods, &1))

    preset = socket.assigns.selected_load_preset

    cond do
      not socket.assigns.runner_available? ->
        {:noreply, put_flash(socket, :error, "Test runner is not available on this deployment")}

      protocols == [] and is_nil(preset) ->
        {:noreply, put_flash(socket, :error, "Select at least one protocol, or a preset")}

      payloads == [] ->
        {:noreply, put_flash(socket, :error, "Select at least one payload size")}

      methods == [] ->
        {:noreply, put_flash(socket, :error, "Select at least one HTTP method")}

      TestRun.has_active_run?(:load) ->
        {:noreply, put_flash(socket, :error, "A load test is already running")}

      true ->
        start_load_run(socket, preset, protocols, payloads, methods)
    end
  end

  # Choosing a preset clears the protocol picker so the preset's own
  # protocols stand; ticking one afterwards overrides them. A preset names
  # its own pipeline axes, so the door/profile/mode boxes are cleared and
  # hidden. Back to "None (custom)" restores the all-protocols default.
  def handle_event("change_load_preset", params, socket) do
    preset = Map.get(params, "preset", "")

    cond do
      Map.has_key?(socket.assigns.load_presets, preset) ->
        {:noreply,
         assign(socket,
           selected_load_preset: preset,
           selected_load_protocols: MapSet.new(),
           selected_load_doors: MapSet.new(),
           selected_load_profiles: MapSet.new(),
           selected_load_modes: MapSet.new()
         )}

      is_nil(socket.assigns.selected_load_preset) ->
        {:noreply, socket}

      true ->
        {:noreply,
         assign(socket,
           selected_load_preset: nil,
           selected_load_protocols: MapSet.new(@load_test_protocols)
         )}
    end
  end

  def handle_event("toggle_load_protocol", %{"protocol" => protocol}, socket) do
    if protocol in @load_test_protocols do
      selected = socket.assigns.selected_load_protocols

      selected =
        if MapSet.member?(selected, protocol) do
          MapSet.delete(selected, protocol)
        else
          MapSet.put(selected, protocol)
        end

      {:noreply, assign(socket, selected_load_protocols: selected)}
    else
      {:noreply, socket}
    end
  end

  # The pipeline axes boxes of the trigger panel: `axis` is the run-config
  # key ("doors", "pipeline_profiles", "modes"), `value` one of its names.
  # The value travels as `option`, not `value`: on a phx-click LiveView
  # sends the element's own `value` under that key, and a checkbox's is
  # "on", which would replace the axis value from the template.
  def handle_event("toggle_load_axis", %{"axis" => axis, "option" => value}, socket) do
    with {:ok, {assign_key, vocabulary}} <- load_axis(axis),
         true <- value in vocabulary do
      selected = Map.fetch!(socket.assigns, assign_key)

      selected =
        if MapSet.member?(selected, value),
          do: MapSet.delete(selected, value),
          else: MapSet.put(selected, value)

      {:noreply, assign(socket, assign_key, selected)}
    else
      _unknown ->
        Logger.warning("Observatory: ignoring unknown load axis #{inspect({axis, value})}")
        {:noreply, socket}
    end
  end

  def handle_event("select_all_load_protocols", _, socket) do
    {:noreply, assign(socket, selected_load_protocols: MapSet.new(@load_test_protocols))}
  end

  def handle_event("deselect_all_load_protocols", _, socket) do
    {:noreply, assign(socket, selected_load_protocols: MapSet.new())}
  end

  def handle_event("toggle_system_selector", _, socket) do
    {:noreply, assign(socket, show_system_selector: !socket.assigns.show_system_selector)}
  end

  def handle_event("close_system_selector", _, socket) do
    {:noreply, assign(socket, show_system_selector: false)}
  end

  # Conformance suites

  def handle_event("toggle_conformance_selector", _, socket) do
    {:noreply,
     assign(socket, show_conformance_selector: !socket.assigns.show_conformance_selector)}
  end

  def handle_event("close_conformance_selector", _, socket) do
    {:noreply, assign(socket, show_conformance_selector: false)}
  end

  def handle_event("toggle_conformance_suite", %{"suite" => suite}, socket) do
    if ReactiveProxy.Conformance.valid_suite?(suite) do
      selected = socket.assigns.selected_conformance_suites

      selected =
        if MapSet.member?(selected, suite),
          do: MapSet.delete(selected, suite),
          else: MapSet.put(selected, suite)

      {:noreply, assign(socket, selected_conformance_suites: selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_all_conformance_suites", _, socket) do
    {:noreply,
     assign(socket,
       selected_conformance_suites:
         default_selected_conformance_suites(socket.assigns.conformance_suites)
     )}
  end

  def handle_event("deselect_all_conformance_suites", _, socket) do
    {:noreply, assign(socket, selected_conformance_suites: MapSet.new())}
  end

  def handle_event("trigger_conformance", _, socket) do
    # Registry order, not MapSet order: the suites run one after another
    # and the history should read the way the picker does.
    suites =
      socket.assigns.conformance_suites
      |> Enum.map(& &1.id)
      |> Enum.filter(&MapSet.member?(socket.assigns.selected_conformance_suites, &1))

    # Per-suite prerequisites (Autobahn is docker-only) — refuse here
    # rather than letting the worker fail the run minutes later.
    unavailable = Enum.reject(suites, &ReactiveProxy.Conformance.suite_available?/1)

    cond do
      not socket.assigns.runner_available? or not socket.assigns.conformance_runner_available? ->
        {:noreply,
         put_flash(socket, :error, "Conformance runner is not available on this deployment")}

      suites == [] ->
        {:noreply, put_flash(socket, :error, "Select at least one suite")}

      unavailable != [] ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ReactiveProxy.Conformance.unavailable_reason(hd(unavailable))
         )}

      TestRun.has_active_run?(:conformance) ->
        {:noreply, put_flash(socket, :error, "A conformance suite is already running")}

      true ->
        config = %{"suites" => suites}

        case enqueue_pull_worker(socket, "conformance", config) do
          {:ok, _job} ->
            {:noreply,
             assign(socket, conformance_running?: true, show_conformance_selector: false)}

          {:error, reason} ->
            Logger.error("Observatory: failed to enqueue conformance suites: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Failed to start conformance suites")}
        end
    end
  end

  def handle_event("toggle_download_selector", _, socket) do
    {:noreply, assign(socket, show_download_selector: !socket.assigns.show_download_selector)}
  end

  def handle_event("close_download_selector", _, socket) do
    {:noreply, assign(socket, show_download_selector: false)}
  end

  def handle_event("select_download_protocol", %{"protocol" => protocol}, socket)
      when protocol in ["http1", "http2", "both"] do
    {:noreply, assign(socket, selected_download_protocol: protocol)}
  end

  def handle_event("trigger_download", _, socket) do
    protocol = socket.assigns.selected_download_protocol

    cond do
      not socket.assigns.runner_available? or not socket.assigns.download_runner_available? ->
        {:noreply,
         put_flash(socket, :error, "Download suite is not available on this deployment")}

      reason = ReactiveProxy.Download.unavailable_reason(ReactiveProxy.Observatory.runner_root()) ->
        {:noreply, put_flash(socket, :error, reason)}

      # A download run and a load run drive the same tenant, and this run's
      # credential mint rotates that tenant's identities out from under a
      # live load run.
      refusal = ReactiveProxy.Download.start_refusal() ->
        {:noreply, put_flash(socket, :error, refusal)}

      true ->
        case enqueue_pull_worker(socket, "download", %{"protocol" => protocol}) do
          {:ok, _job} ->
            {:noreply, assign(socket, download_running?: true, show_download_selector: false)}

          {:error, reason} ->
            Logger.error("Observatory: failed to enqueue download run: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Failed to start download run")}
        end
    end
  end

  # Stop the run executing NOW for the tab being viewed. Killing the runner
  # and clearing a queue are separate decisions, so they are separate buttons.
  def handle_event("abort_current", _params, socket) do
    type = tab_run_type(socket.assigns.active_tab)
    actor = ReactiveProxy.SystemActor.new()

    case RunAbort.abort_current(type, actor, reason: abort_reason(socket.assigns[:current_user])) do
      {:ok, _run} ->
        {:noreply, socket |> refresh_abortable() |> put_flash(:info, "Run aborted")}

      {:error, :none_running} ->
        # It finished between render and click.
        {:noreply, socket |> refresh_abortable() |> put_flash(:error, "Nothing is running")}

      {:error, reason} ->
        Logger.error("Observatory: abort_current failed for #{type}: #{inspect(reason)}")
        {:noreply, put_flash(socket, :error, "Could not abort the run")}
    end
  end

  def handle_event("abort_queued", _params, socket) do
    type = tab_run_type(socket.assigns.active_tab)
    actor = ReactiveProxy.SystemActor.new()

    {:ok, count} =
      RunAbort.abort_queued(type, actor, reason: abort_reason(socket.assigns[:current_user]))

    message =
      case count do
        0 -> "Nothing was queued"
        1 -> "1 queued run cancelled"
        n -> "#{n} queued runs cancelled"
      end

    {:noreply, socket |> refresh_abortable() |> put_flash(:info, message)}
  end

  def handle_event("toggle_load_selector", _, socket) do
    {:noreply, assign(socket, show_load_selector: !socket.assigns.show_load_selector)}
  end

  def handle_event("close_load_selector", _, socket) do
    {:noreply, assign(socket, show_load_selector: false)}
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
        socket
        |> load_expanded_data(id)
        |> maybe_subscribe_live_output(id)
      else
        socket
        |> assign(expanded_data: Map.delete(socket.assigns.expanded_data, id))
        |> maybe_unsubscribe_live_output(id)
      end

    # Re-insert run into stream to force re-render of the row
    socket = force_restream_run(socket, id)

    {:noreply, socket}
  end

  # Pagination

  # The pager only patches the URL; `handle_params/3` loads the page.

  def handle_event("prev_page", _, socket) do
    {:noreply, patch_page(socket, max(1, socket.assigns.current_page - 1))}
  end

  def handle_event("next_page", _, socket) do
    {:noreply,
     patch_page(socket, min(socket.assigns.total_pages, socket.assigns.current_page + 1))}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, ""} ->
        {:noreply, patch_page(socket, page |> max(1) |> min(socket.assigns.total_pages))}

      _ ->
        Logger.warning("Observatory: ignoring goto_page with page #{inspect(page_str)}")
        {:noreply, socket}
    end
  end

  # Trend events

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone
    now = DateTime.utc_now()

    date_from =
      if socket.assigns.date_from in ["", nil],
        do: FilterHelpers.format_datetime_local(DateTime.add(now, -10, :hour), timezone),
        else: socket.assigns.date_from

    date_to =
      if socket.assigns.date_to in ["", nil],
        do: FilterHelpers.format_datetime_local(now, timezone),
        else: socket.assigns.date_to

    url_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)
      |> Map.delete("time_at")
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # The option naming an earlier window ‹ › stepped to: the range is kept.
  def handle_event("change_time_range", %{"time_range" => ""}, socket), do: {:noreply, socket}

  def handle_event("change_time_range", %{"time_range" => time_range}, socket) do
    url_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range)
      |> Map.delete("time_at")
      |> Map.delete("date_from")
      |> Map.delete("date_to")
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # The time range's ‹ ›: the window before or after — see `Periods`. A
  # period or rolling range keeps its range and moves its anchor; a custom one
  # moves its dates.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{time_range: time_range, time_anchor: anchor, date_from: from, date_to: to, timezone: tz} =
      socket.assigns

    params =
      case Periods.step_target(Periods.range_value(time_range), anchor, from, to, tz, dir) do
        {:anchor, anchor} -> %{"time_at" => Periods.to_param(anchor) || ""}
        {:dates, date_from, date_to} -> %{"date_from" => date_from, "date_to" => date_to}
        nil -> nil
      end

    if params do
      url_params = socket.assigns.url_params |> Map.merge(params) |> Map.delete("page")
      {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
    else
      {:noreply, socket}
    end
  end

  @palette_events ~w[switch_tab toggle_trends toggle_filters toggle_load_selector
                     toggle_system_selector toggle_conformance_selector clear_filters
                     change_time_range]

  def handle_event("chart_zoomed", %{"from" => from_str, "to" => to_str}, socket) do
    with {:ok, from, _} <- DateTime.from_iso8601(from_str),
         {:ok, to, _} <- DateTime.from_iso8601(to_str) do
      timezone = socket.assigns.timezone
      from_formatted = FilterHelpers.format_datetime_local(from, timezone)
      to_formatted = FilterHelpers.format_datetime_local(to, timezone)

      url_params =
        socket.assigns.url_params
        |> Map.put("time_range", "custom")
        |> Map.put("date_from", from_formatted)
        |> Map.put("date_to", to_formatted)
        |> Map.delete("page")

      {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
    else
      _ ->
        Logger.error(
          "Observatory: invalid zoom timestamps: from=#{String.slice(from_str, 0, 64)}, to=#{String.slice(to_str, 0, 64)}"
        )

        {:noreply, socket}
    end
  end

  def handle_event("change_date_range", params, socket) do
    date_from =
      if Map.has_key?(params, "date_from"),
        do: params["date_from"],
        else: socket.assigns.date_from

    date_to =
      if Map.has_key?(params, "date_to"), do: params["date_to"], else: socket.assigns.date_to

    filter_errors = FilterHelpers.validate_date_range_fields(%{}, date_from, date_to)

    if map_size(filter_errors) == 0 do
      url_params =
        socket.assigns.url_params
        |> Map.put("time_range", "custom")
        |> Map.put("date_from", date_from)
        |> Map.put("date_to", date_to)
        |> Map.delete("page")

      {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
    else
      {:noreply,
       socket
       |> assign(:filter_errors, filter_errors)
       |> assign(:date_from, date_from)
       |> assign(:date_to, date_to)}
    end
  end

  def handle_event("change_protocol", %{"protocol" => "all"}, socket) do
    all_selected? = length(socket.assigns.protocols) == length(@load_test_protocols)
    new_str = if all_selected?, do: "none", else: "all"
    url_params = Map.put(socket.assigns.url_params, "protocol", new_str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_protocol", %{"protocol" => proto}, socket) do
    new_protocols = toggle_in_list(socket.assigns.protocols, proto)
    str = serialize_multi_select(new_protocols, @load_test_protocols)
    url_params = Map.put(socket.assigns.url_params, "protocol", str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_scenario", %{"scenario" => "all"}, socket) do
    all_selected? = length(socket.assigns.scenarios) == length(@all_scenario_ints)
    new_str = if all_selected?, do: "none", else: "all"
    url_params = Map.put(socket.assigns.url_params, "scenario", new_str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_scenario", %{"scenario" => scenario_str}, socket) do
    case Integer.parse(scenario_str) do
      {scenario, ""} ->
        new_scenarios = toggle_in_list(socket.assigns.scenarios, scenario)
        str_list = Enum.map(new_scenarios, &to_string/1)
        str = serialize_multi_select(str_list, @valid_scenarios)
        url_params = Map.put(socket.assigns.url_params, "scenario", str)
        {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_direct", _, socket) do
    new_val = !socket.assigns.show_direct
    url_params = Map.put(socket.assigns.url_params, "show_direct", to_string(new_val))
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Payload trend filter pills

  def handle_event("change_payload", %{"payload" => "all"}, socket) do
    all_selected? = length(socket.assigns.payloads) == length(@valid_payloads)
    new_str = if all_selected?, do: "none", else: "all"
    url_params = Map.put(socket.assigns.url_params, "payload", new_str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_payload", %{"payload" => payload}, socket) do
    new_payloads = toggle_in_list(socket.assigns.payloads, payload)
    str = serialize_multi_select(new_payloads, @valid_payloads)
    url_params = Map.put(socket.assigns.url_params, "payload", str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Pipeline-axis trend filter pills (047): single-select, "" is Any. The
  # value is validated again by `parse_trend_axes_params/1` on the patch.
  def handle_event("change_trend_axis", %{"axis" => axis} = params, socket)
      when axis in ~w(door profile mode) do
    # `option`, not `value`: LiveView sends the button's own (empty) value
    # under that key, which would turn every pill into Any.
    url_params = Map.put(socket.assigns.url_params, "trend_" <> axis, params["option"] || "")
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Method trend filter pills

  def handle_event("change_method", %{"method" => "all"}, socket) do
    all_selected? = length(socket.assigns.methods) == length(@valid_methods)
    new_str = if all_selected?, do: "none", else: "all"
    url_params = Map.put(socket.assigns.url_params, "method", new_str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  def handle_event("change_method", %{"method" => method}, socket) do
    new_methods = toggle_in_list(socket.assigns.methods, method)
    str = serialize_multi_select(new_methods, @valid_methods)
    url_params = Map.put(socket.assigns.url_params, "method", str)
    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Load test trigger: payload, method & warmup selectors

  def handle_event("toggle_load_payload", %{"payload" => payload}, socket) do
    if payload in @valid_payloads do
      selected = socket.assigns.selected_payloads

      selected =
        if MapSet.member?(selected, payload) do
          MapSet.delete(selected, payload)
        else
          MapSet.put(selected, payload)
        end

      {:noreply, assign(socket, selected_payloads: selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_load_method", %{"method" => method}, socket) do
    if method in @valid_methods do
      selected = socket.assigns.selected_methods

      selected =
        if MapSet.member?(selected, method) do
          MapSet.delete(selected, method)
        else
          MapSet.put(selected, method)
        end

      {:noreply, assign(socket, selected_methods: selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("change_load_warmup", %{"warmup" => warmup}, socket) do
    warmup = if warmup in @warmup_options, do: warmup, else: "1"
    {:noreply, assign(socket, selected_warmup: warmup)}
  end

  def handle_event("change_load_multiplier", %{"multiplier" => multiplier}, socket) do
    case Integer.parse(multiplier) do
      {n, ""} when n >= 1 and n <= 100 ->
        {:noreply, assign(socket, selected_multiplier: to_string(n))}

      _ ->
        {:noreply, assign(socket, selected_multiplier: "1")}
    end
  end

  # Collapsible sections

  def handle_event("toggle_trends", _, socket) do
    new_collapsed = !socket.assigns.trends_collapsed
    url_params = Map.put(socket.assigns.url_params, "trends_collapsed", to_string(new_collapsed))

    # When expanding and trends haven't been loaded yet, trigger the load
    socket =
      if not new_collapsed and not socket.assigns.trends_initialized? do
        send(self(), :refresh_trend_charts)
        assign(socket, trends_loading?: true, trends_initialized?: true)
      else
        socket
      end

    {:noreply, push_patch(socket, to: build_observatory_uri(url_params))}
  end

  # Trigger target selection

  def handle_event("select_system_target", %{"target_id" => id}, socket) do
    {:noreply,
     assign(socket,
       selected_system_target_id:
         validated_target_id(socket, id, socket.assigns.selected_system_target_id)
     )}
  end

  def handle_event("select_load_target", %{"target_id" => id}, socket) do
    {:noreply,
     assign(socket,
       selected_load_target_id:
         validated_target_id(socket, id, socket.assigns.selected_load_target_id)
     )}
  end

  # Targets & schedules (config tab) — admin-only. This clause must stay
  # above the specific handlers below so it intercepts for non-admins.
  def handle_event(event, _params, %{assigns: %{admin?: false}} = socket)
      when event in @admin_only_events do
    # Audit trail: the UI hides these controls, so a non-admin firing the
    # event means a hand-crafted LiveView message — security-relevant.
    user = socket.assigns[:current_user]

    Logger.warning(
      "Observatory: non-admin user #{inspect(user && user.id)} " <>
        "(#{inspect(user && to_string(user.email))}) attempted admin-only event #{inspect(event)}"
    )

    # notify_error = put_flash(:error, ...) + toast push_event, so the
    # refusal is actually visible (flash_group renders no flash HTML).
    {:noreply, notify_error(socket, "Administrator access required")}
  end

  # Targets (config tab)

  def handle_event("new_target", _, socket) do
    {:noreply,
     assign(socket,
       show_target_modal: true,
       editing_target: nil,
       target_form: to_form(new_target_params(), as: :target)
     )}
  end

  def handle_event("edit_target", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.targets, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      %Target{} = target ->
        {:noreply,
         assign(socket,
           show_target_modal: true,
           editing_target: target,
           target_form: to_form(target_form_params(target), as: :target)
         )}
    end
  end

  def handle_event("close_target_modal", _, socket) do
    {:noreply, assign(socket, show_target_modal: false, editing_target: nil, target_form: nil)}
  end

  def handle_event("save_target", %{"target" => params}, socket) do
    attrs = target_attrs_from_params(params)
    actor = ReactiveProxy.SystemActor.new()
    editing = socket.assigns.editing_target

    result =
      case editing do
        nil ->
          Target
          |> Ash.Changeset.for_create(:create, attrs, actor: actor)
          |> Ash.create()

        %Target{} = target ->
          target
          |> Ash.Changeset.for_update(:update, attrs, actor: actor)
          |> Ash.update()
      end

    case result do
      {:ok, _target} ->
        {:noreply,
         socket
         |> assign(show_target_modal: false, editing_target: nil, target_form: nil)
         |> assign_config_data()
         |> put_flash(:info, if(editing, do: "Target updated", else: "Target created"))}

      {:error, error} ->
        Logger.error("Observatory: failed to save target: #{inspect(error)}")
        errors = ash_form_errors(error)

        # Never round-trip the write-only API keys back into the rendered
        # password inputs — a failed save must not leak the typed plaintext
        # into the HTML/socket diff (operator retypes the key instead).
        safe_params = Map.drop(params, ["system_api_key", "system_api_key_2", "load_api_key"])
        socket = assign(socket, target_form: to_form(safe_params, as: :target, errors: errors))

        socket =
          if errors == [] do
            put_flash(socket, :error, "Failed to save target: #{ash_error_message(error)}")
          else
            socket
          end

        {:noreply, socket}
    end
  end

  def handle_event("delete_target", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.targets, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      %Target{} = target ->
        case Ash.destroy(target, actor: ReactiveProxy.SystemActor.new()) do
          :ok ->
            {:noreply,
             socket
             |> assign_config_data()
             |> put_flash(:info, "Target \"#{target.name}\" deleted")}

          {:error, error} ->
            Logger.error("Observatory: failed to delete target #{id}: #{inspect(error)}")

            {:noreply,
             put_flash(socket, :error, "Cannot delete target: #{ash_error_message(error)}")}
        end
    end
  end

  # Schedules (config tab)

  def handle_event("new_schedule", _, socket) do
    params = new_schedule_params(socket)

    {:noreply,
     assign(socket,
       show_schedule_modal: true,
       editing_schedule: nil,
       schedule_seed_params: params,
       schedule_form: to_form(params, as: :schedule)
     )}
  end

  def handle_event("edit_schedule", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.schedules, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      %Schedule{} = schedule ->
        params = schedule_form_params(schedule)

        {:noreply,
         assign(socket,
           show_schedule_modal: true,
           editing_schedule: schedule,
           schedule_seed_params: params,
           schedule_form: to_form(params, as: :schedule)
         )}
    end
  end

  def handle_event("close_schedule_modal", _, socket) do
    {:noreply,
     assign(socket, show_schedule_modal: false, editing_schedule: nil, schedule_form: nil)}
  end

  def handle_event("validate_schedule", %{"schedule" => params}, socket) do
    params =
      carry_type_options_on_type_switch(
        params,
        socket.assigns.schedule_form,
        socket.assigns[:schedule_seed_params]
      )
      |> reseed_protocols_on_preset_change(socket.assigns.schedule_form)

    {:noreply, assign(socket, schedule_form: to_form(params, as: :schedule))}
  end

  def handle_event("save_schedule", %{"schedule" => params}, socket) do
    case schedule_attrs_from_params(params) do
      {:error, message} ->
        {:noreply,
         socket
         |> assign(schedule_form: to_form(params, as: :schedule))
         |> put_flash(:error, message)}

      {:ok, attrs} ->
        save_schedule(socket, params, attrs)
    end
  end

  def handle_event("toggle_schedule", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.schedules, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      %Schedule{} = schedule ->
        case schedule
             |> Ash.Changeset.for_update(:update, %{enabled: not schedule.enabled},
               actor: ReactiveProxy.SystemActor.new()
             )
             |> Ash.update() do
          {:ok, _} ->
            {:noreply, assign_config_data(socket)}

          {:error, error} ->
            Logger.error("Observatory: failed to toggle schedule #{id}: #{inspect(error)}")
            {:noreply, put_flash(socket, :error, "Failed to update schedule")}
        end
    end
  end

  def handle_event("delete_schedule", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.schedules, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      %Schedule{} = schedule ->
        case Ash.destroy(schedule, actor: ReactiveProxy.SystemActor.new()) do
          :ok ->
            {:noreply,
             socket
             |> assign_config_data()
             |> put_flash(:info, "Schedule \"#{schedule.name}\" deleted")}

          {:error, error} ->
            Logger.error("Observatory: failed to delete schedule #{id}: #{inspect(error)}")

            {:noreply,
             put_flash(socket, :error, "Cannot delete schedule: #{ash_error_message(error)}")}
        end
    end
  end

  # Private helpers for trigger events

  defp resolve_system_test_files(assigns) do
    case assigns.selected_system_test_mode do
      "all" ->
        :all

      "failed" ->
        case assigns.last_failed_files do
          [] -> :all
          files -> files
        end

      "pick" ->
        case MapSet.to_list(assigns.selected_system_test_files) do
          [] -> :all
          files -> files
        end
    end
  end

  defp last_failed_system_test_files do
    actor = ReactiveProxy.SystemActor.new()

    with {:ok, [run | _]} <-
           TestRun
           |> Ash.Query.filter(type == :system and status in [:failed, :passed])
           |> Ash.Query.sort(finished_at: :desc)
           |> Ash.Query.limit(1)
           |> Ash.read(actor: actor),
         {:ok, results} <-
           TestResult
           |> Ash.Query.filter(test_run_id == ^run.id and status in [:fail, :error])
           |> Ash.read(actor: actor) do
      results
      |> Enum.map(& &1.test_file)
      |> Enum.uniq()
      |> Enum.sort()
    else
      {:error, error} ->
        Logger.warning(
          "Observatory: failed to load last failed system test files: #{inspect(error)}"
        )

        []

      _ ->
        []
    end
  end

  defp list_system_test_files do
    TestWorker.list_system_test_files()
    |> Enum.sort()
  end

  # The run type a tab shows. "config" has no runs of its own, so it never
  # reaches an abort.
  defp tab_run_type("system"), do: :system
  defp tab_run_type("load"), do: :load
  defp tab_run_type("conformance"), do: :conformance
  defp tab_run_type("download"), do: :download
  defp tab_run_type(_tab), do: nil

  defp refresh_abortable(socket) do
    assign(socket, abortable: RunAbort.abortable_by_type(ReactiveProxy.SystemActor.new()))
  end

  # What the two abort buttons act on for the tab in view.
  defp abortable_for(assigns) do
    case tab_run_type(assigns.active_tab) do
      nil -> %{running: nil, queued: 0}
      type -> Map.get(assigns.abortable || %{}, type, %{running: nil, queued: 0})
    end
  end

  # Names the operator in the run's history: "Aborted by" with nobody named
  # is a fact the next reader cannot act on. `to_string/1` because the email
  # is an `Ash.CiString`, not a binary — an `is_binary/1` guard here silently
  # falls through to the anonymous clause.
  defp abort_reason(%{email: email}) when not is_nil(email), do: "Aborted by #{to_string(email)}"
  defp abort_reason(_user), do: "Aborted by operator"

  # Without a preset: every knob, exactly as before presets existed. With
  # one: the preset name plus only the knobs moved off their defaults, so
  # the preset's protocols, payloads and methods stand otherwise
  # (`TestWorker` expands it; a key given here wins). Mirrors the MCP
  # `run_load_test` tool.
  defp load_run_config(nil, protocols, payloads, methods, assigns) do
    %{
      "protocols" => protocols,
      "payloads" => payloads,
      "methods" => methods,
      "warmup" => assigns.selected_warmup,
      "multiplier" => assigns.selected_multiplier
    }
  end

  defp load_run_config(preset, protocols, payloads, methods, assigns) do
    %{
      "preset" => preset,
      "warmup" => assigns.selected_warmup,
      "multiplier" => assigns.selected_multiplier
    }
    |> put_unless_default("protocols", protocols, [])
    |> put_unless_default("payloads", payloads, ["small"])
    |> put_unless_default("methods", methods, ["get"])
  end

  defp load_axis("doors"), do: {:ok, {:selected_load_doors, PipelineAxes.doors()}}

  defp load_axis("pipeline_profiles"),
    do: {:ok, {:selected_load_profiles, PipelineAxes.profiles()}}

  defp load_axis("modes"), do: {:ok, {:selected_load_modes, PipelineAxes.modes()}}
  defp load_axis(_axis), do: :error

  # The trigger panel's axes boxes in the shape the schedule form submits,
  # for `load_pipeline_axes/2`.
  defp load_axes_params(assigns) do
    load_axes_params(
      assigns.selected_load_doors,
      assigns.selected_load_profiles,
      assigns.selected_load_modes
    )
  end

  defp load_axes_params(doors, profiles, modes) do
    %{
      "doors" => MapSet.to_list(doors),
      "pipeline_profiles" => MapSet.to_list(profiles),
      "modes" => MapSet.to_list(modes)
    }
  end

  # The child runs a custom trigger starts: protocol × payload × each
  # pipeline axis the protocol fits, exactly as `TestWorker` expands them.
  # Axes the trigger would refuse count as none.
  defp run_tests_label(1), do: "Run 1 Test"
  defp run_tests_label(count), do: "Run #{count} Tests"

  defp load_run_count(protocols, payloads, axes_params) do
    axes_config =
      case load_pipeline_axes(nil, axes_params) do
        {:ok, axes} -> axes
        {:error, _message} -> %{}
      end

    axes = TestWorker.pipeline_axes(axes_config)

    per_payload =
      for protocol <- protocols,
          axis <- axes,
          TestWorker.axis_fits?(axis, protocol),
          reduce: 0,
          do: (n -> n + 1)

    per_payload * MapSet.size(payloads)
  end

  defp put_unless_default(config, _key, default, default), do: config
  defp put_unless_default(config, key, value, _default), do: Map.put(config, key, value)

  defp enqueue_pull_worker(socket, test_type, load_config) do
    if ReactiveProxy.Features.observatory_enabled?() do
      load_config
      |> Map.merge(%{
        "test_type" => test_type,
        "trigger" => "manual",
        "triggered_by" => triggered_by(socket.assigns[:current_user])
      })
      |> maybe_put_target_id(trigger_target_id(socket, test_type))
      # Pin the whole run chain to THIS instance: the tab watching it lives
      # here, and both run broadcasts and live output are node-local.
      |> PullWorker.new(queue: ReactiveProxy.Observatory.instance_queue())
      |> Oban.insert()
    else
      {:error, :observatory_disabled}
    end
  end

  # Non-local target selection is admin-only (027 option B): for non-admins
  # any selected/submitted target id is ignored so PullWorker falls back to
  # the local target (pre-027 behavior).
  defp trigger_target_id(%{assigns: %{admin?: true}} = socket, "system"),
    do: socket.assigns.selected_system_target_id

  defp trigger_target_id(%{assigns: %{admin?: true}} = socket, "load"),
    do: socket.assigns.selected_load_target_id

  # Conformance suites always run against the local target.
  defp trigger_target_id(_socket, "conformance"), do: nil

  # A download run drives the LOAD tenant, so it follows the load target
  # picker: picking a different target there and a different one here would
  # mean two credentials against two tenants for the same traffic.
  defp trigger_target_id(%{assigns: %{admin?: true}} = socket, "download"),
    do: socket.assigns.selected_load_target_id

  defp trigger_target_id(_socket, _test_type), do: nil
  # The registry plus what this deployment can actually run: Autobahn needs
  # docker on the box running the suite, which a compiled release may not
  # have, and a suite that cannot run should say so in the picker rather
  # than failing a run minutes in.
  defp conformance_suites do
    Enum.map(ReactiveProxy.Conformance.suites(), fn suite ->
      Map.merge(suite, %{
        available?: ReactiveProxy.Conformance.suite_available?(suite),
        unavailable_reason: ReactiveProxy.Conformance.unavailable_reason(suite)
      })
    end)
  end

  # "All" for the conformance picker means every suite this box can run —
  # an unavailable one is rendered disabled, so it must never be selected.
  defp default_selected_conformance_suites(suites) do
    suites
    |> Enum.filter(& &1.available?)
    |> MapSet.new(& &1.id)
  end

  defp run_conformance_label(1), do: "Run 1 Suite"
  defp run_conformance_label(n), do: "Run #{n} Suites"

  # Run attribution — persisted into the run's config by PullWorker.
  defp triggered_by(user) do
    %{
      "via" => "dashboard",
      "user_id" => user && user.id,
      "user_email" => user && user.email && to_string(user.email)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # nil = let PullWorker fall back to the local target
  defp maybe_put_target_id(args, nil), do: args
  defp maybe_put_target_id(args, target_id), do: Map.put(args, "target_id", target_id)

  # Config tab data (targets & schedules)

  defp assign_config_data(socket) do
    targets = list_targets()
    schedules = list_schedules()
    active_targets = Enum.filter(targets, & &1.enabled)

    default_target_id =
      case Enum.find(active_targets, & &1.is_local) do
        %Target{id: id} -> id
        nil -> active_targets |> List.first() |> then(&(&1 && &1.id))
      end

    socket
    |> assign(targets: targets, schedules: schedules, active_targets: active_targets)
    |> keep_or_default_selection(:selected_system_target_id, active_targets, default_target_id)
    |> keep_or_default_selection(:selected_load_target_id, active_targets, default_target_id)
  end

  defp keep_or_default_selection(socket, key, active_targets, default_id) do
    current = socket.assigns[key]

    if current && Enum.any?(active_targets, &(&1.id == current)) do
      socket
    else
      assign(socket, key, default_id)
    end
  end

  defp list_targets do
    case Ash.read(Target, actor: ReactiveProxy.SystemActor.new()) do
      {:ok, targets} ->
        Enum.sort_by(targets, &{not &1.is_local, String.downcase(&1.name)})

      {:error, error} ->
        Logger.error("Observatory: failed to load targets: #{inspect(error)}")
        []
    end
  end

  defp list_schedules do
    case Schedule
         |> Ash.Query.load(:target)
         |> Ash.Query.sort(:name)
         |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, schedules} ->
        schedules

      {:error, error} ->
        Logger.error("Observatory: failed to load schedules: #{inspect(error)}")
        []
    end
  end

  defp validated_target_id(socket, id, fallback) do
    if Enum.any?(socket.assigns.active_targets, &(&1.id == id)), do: id, else: fallback
  end

  # nil user (or missing flag) is treated as non-admin.
  defp admin_user?(%{is_super_admin: true}), do: true
  defp admin_user?(_user), do: false

  # Target form helpers

  defp new_target_params do
    %{
      "name" => "",
      "proxy_host" => "",
      "proxy_port" => "8888",
      "phoenix_scheme" => "http",
      "phoenix_host" => "",
      "phoenix_port" => "4000",
      "system_tenant_id" => "",
      "system_tenant_2_id" => "",
      "load_tenant_id" => "",
      "telemetry_node" => "",
      "test_auth_mode" => "auto",
      "enabled" => "true"
    }
  end

  defp target_form_params(%Target{} = target) do
    %{
      "name" => target.name,
      "proxy_host" => target.proxy_host,
      "proxy_port" => to_string(target.proxy_port),
      "phoenix_scheme" => to_string(target.phoenix_scheme),
      "phoenix_host" => target.phoenix_host,
      "phoenix_port" => to_string(target.phoenix_port),
      "system_tenant_id" => target.system_tenant_id || "",
      "system_tenant_2_id" => target.system_tenant_2_id || "",
      "load_tenant_id" => target.load_tenant_id || "",
      "telemetry_node" => target.telemetry_node || "",
      "test_auth_mode" => to_string(target.test_auth_mode),
      "enabled" => to_string(target.enabled)
    }
  end

  defp target_attrs_from_params(params) do
    %{
      name: String.trim(params["name"] || ""),
      proxy_host: String.trim(params["proxy_host"] || ""),
      proxy_port: params["proxy_port"],
      phoenix_scheme: params["phoenix_scheme"],
      phoenix_host: String.trim(params["phoenix_host"] || ""),
      phoenix_port: params["phoenix_port"],
      system_tenant_id: blank_to_nil(params["system_tenant_id"]),
      system_tenant_2_id: blank_to_nil(params["system_tenant_2_id"]),
      load_tenant_id: blank_to_nil(params["load_tenant_id"]),
      telemetry_node: blank_to_nil(params["telemetry_node"]),
      test_auth_mode: params["test_auth_mode"] || "auto",
      enabled: params["enabled"] == "true"
    }
    |> maybe_put_secret(:system_api_key, params["system_api_key"])
    |> maybe_put_secret(:system_api_key_2, params["system_api_key_2"])
    |> maybe_put_secret(:load_api_key, params["load_api_key"])
  end

  # Blank API-key inputs are stripped before submit so they never overwrite
  # the stored ciphertext (blank = keep existing key).
  defp maybe_put_secret(attrs, _key, value) when value in [nil, ""], do: attrs

  defp maybe_put_secret(attrs, key, value) do
    case String.trim(value) do
      "" -> attrs
      trimmed -> Map.put(attrs, key, trimmed)
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # Schedule form helpers

  # The type-specific inputs (load protocols/payloads/…, conformance suites)
  # only exist in the DOM for the type being shown, so the change event that
  # switches the type carries none of the NEW type's values and every
  # checkbox would render unticked. Re-seed them from the params the modal
  # opened with (defaults, or the schedule being edited) — but only on a
  # type switch: with the type unchanged, a missing key means the user
  # unticked everything, and must stay missing.
  @schedule_type_option_keys ~w(protocols payloads methods warmup multiplier suites
                                preset doors pipeline_profiles modes)

  defp carry_type_options_on_type_switch(
         params,
         %Phoenix.HTML.Form{params: previous},
         %{} = seed
       ) do
    if params["test_type"] == previous["test_type"] do
      params
    else
      Map.merge(Map.take(seed, @schedule_type_option_keys), params)
    end
  end

  defp carry_type_options_on_type_switch(params, _form, _seed), do: params

  # The schedule form's twin of `change_load_preset`: choosing a preset
  # clears the protocol boxes so the preset's own protocols stand; ticking
  # one afterwards overrides them. Back to "None (custom)" ticks every
  # protocol again. Only on a preset change within a load form — a type
  # switch is `carry_type_options_on_type_switch/3`'s business.
  defp reseed_protocols_on_preset_change(
         %{"test_type" => "load"} = params,
         %Phoenix.HTML.Form{params: %{"test_type" => "load"} = previous}
       ) do
    preset = params["preset"] || ""

    cond do
      preset == (previous["preset"] || "") -> params
      Map.has_key?(Observatory.presets(), preset) -> Map.put(params, "protocols", [])
      true -> Map.put(params, "protocols", @load_test_protocols)
    end
  end

  defp reseed_protocols_on_preset_change(params, _form), do: params

  defp new_schedule_params(socket) do
    %{
      "name" => "",
      "cron_schedule" => "",
      "test_type" => "load",
      "target_id" => socket.assigns.selected_load_target_id || "",
      "preset" => "",
      "protocols" => @load_test_protocols,
      "payloads" => ["small"],
      "methods" => ["get"],
      "warmup" => "1",
      "multiplier" => "1",
      "doors" => [],
      "pipeline_profiles" => [],
      "modes" => [],
      "suites" => ReactiveProxy.Conformance.suite_ids(),
      "protocol" => "http1",
      "enabled" => "true"
    }
  end

  defp schedule_form_params(%Schedule{} = schedule) do
    options = schedule.options || %{}

    %{
      "name" => schedule.name,
      "cron_schedule" => schedule.cron_schedule,
      "test_type" => to_string(schedule.test_type),
      "target_id" => schedule.target_id || "",
      "preset" => option_or(options, "preset", ""),
      "protocols" => option_or(options, "protocols", []),
      "payloads" => option_or(options, "payloads", ["small"]),
      "methods" => option_or(options, "methods", ["get"]),
      "warmup" => to_string(option_or(options, "warmup", "1")),
      "multiplier" => to_string(option_or(options, "multiplier", "1")),
      "doors" => option_or(options, "doors", []),
      "pipeline_profiles" => option_or(options, "pipeline_profiles", []),
      "modes" => option_or(options, "modes", []),
      "suites" => schedule_suites(schedule),
      "protocol" => option_or(options, "protocol", "http1"),
      "enabled" => to_string(schedule.enabled)
    }
  end

  defp start_load_run(socket, preset, protocols, payloads, methods) do
    # The same axes rules as a load schedule (`load_pipeline_axes/2`).
    case load_pipeline_axes(preset, load_axes_params(socket.assigns)) do
      {:ok, axes} ->
        load_config =
          preset
          |> load_run_config(protocols, payloads, methods, socket.assigns)
          |> Map.merge(axes)

        case enqueue_pull_worker(socket, "load", load_config) do
          {:ok, _job} ->
            {:noreply, assign(socket, load_running?: true, show_load_selector: false)}

          {:error, reason} ->
            Logger.error("Observatory: failed to enqueue load test: #{inspect(reason)}")
            {:noreply, put_flash(socket, :error, "Failed to start load tests")}
        end

      {:error, message} ->
        Logger.warning("Observatory: load trigger refused: #{message}")
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp option_or(options, key, default), do: Map.get(options, key) || default

  defp schedule_attrs_from_params(params) do
    test_type =
      validated_param(params["test_type"], ~w(system load conformance download), "system")

    with {:ok, options} <- schedule_options_from_params(test_type, params) do
      {:ok,
       %{
         name: String.trim(params["name"] || ""),
         cron_schedule: String.trim(params["cron_schedule"] || ""),
         test_type: test_type,
         target_id: blank_to_nil(params["target_id"]),
         options: options,
         enabled: params["enabled"] == "true"
       }}
    end
  end

  # System schedules run the full suite in v1 — no per-run options yet.
  defp schedule_options_from_params("system", _params), do: {:ok, %{}}

  # Stored in registry order (the order the suites will run in), whatever
  # order the checkboxes were ticked in.
  defp schedule_options_from_params("conformance", params) do
    requested = params["suites"] |> List.wrap() |> MapSet.new()

    suites =
      ReactiveProxy.Conformance.suite_ids()
      |> Enum.filter(&MapSet.member?(requested, &1))

    if suites == [] do
      {:error, "Select at least one suite"}
    else
      {:ok, %{"suites" => suites}}
    end
  end

  defp schedule_options_from_params("download", params) do
    protocol = params["protocol"] || "http1"

    if protocol == "both" or ReactiveProxy.Download.protocol?(protocol) do
      {:ok, %{"protocol" => protocol}}
    else
      {:error, "Select a download protocol"}
    end
  end

  defp schedule_options_from_params("load", params) do
    protocols = params["protocols"] |> List.wrap() |> Enum.filter(&(&1 in @load_test_protocols))
    payloads = params["payloads"] |> List.wrap() |> Enum.filter(&(&1 in @valid_payloads))
    requested_methods = List.wrap(params["methods"])
    methods = Enum.filter(@valid_methods, &(&1 in requested_methods))
    preset = schedule_preset_param(params["preset"])

    cond do
      preset != nil and not Map.has_key?(Observatory.presets(), preset) ->
        {:error, "Unknown preset #{inspect(preset)}"}

      protocols == [] and is_nil(preset) ->
        {:error, "Select at least one protocol, or a preset"}

      payloads == [] ->
        {:error, "Select at least one payload size"}

      methods == [] ->
        {:error, "Select at least one HTTP method"}

      true ->
        # The same options a manual trigger enqueues (`load_run_config/5`).
        knobs = %{
          selected_warmup: validated_param(params["warmup"], @warmup_options, "1"),
          selected_multiplier: normalize_multiplier(params["multiplier"])
        }

        with {:ok, axes} <- load_pipeline_axes(preset, params) do
          {:ok,
           preset
           |> load_run_config(protocols, payloads, methods, knobs)
           |> Map.merge(axes)}
        end
    end
  end

  defp schedule_preset_param(value) when is_binary(value), do: blank_to_nil(value)
  defp schedule_preset_param(_value), do: nil

  # A preset names its own axes. Without one, no profile ticked is a plain
  # load run (no axes keys at all, so `TestWorker` runs no pipeline); with
  # one, the doors and modes left unticked take the defaults. Each axis is
  # stored in vocabulary order, whatever order the boxes were ticked in.
  # Shared by the schedule form and the manual load trigger.
  defp load_pipeline_axes(preset, _params) when is_binary(preset), do: {:ok, %{}}

  defp load_pipeline_axes(nil, params) do
    with {:ok, doors} <- pipeline_axis_param(params, "doors", "door", PipelineAxes.doors()),
         {:ok, profiles} <-
           pipeline_axis_param(
             params,
             "pipeline_profiles",
             "pipeline profile",
             PipelineAxes.profiles()
           ),
         {:ok, modes} <- pipeline_axis_param(params, "modes", "mode", PipelineAxes.modes()) do
      cond do
        profiles != [] ->
          {:ok,
           %{
             "pipeline_profiles" => profiles,
             "doors" => if(doors == [], do: ["forward"], else: doors),
             "modes" => if(modes == [], do: ["interpreted"], else: modes)
           }}

        doors != [] or modes != [] ->
          {:error, "Select at least one pipeline profile to run doors or modes"}

        true ->
          {:ok, %{}}
      end
    end
  end

  defp pipeline_axis_param(params, key, noun, vocabulary) do
    requested = params[key] |> List.wrap() |> Enum.reject(&(&1 in [nil, ""]))

    case Enum.reject(requested, &(&1 in vocabulary)) do
      [] -> {:ok, Enum.filter(vocabulary, &(&1 in requested))}
      [unknown | _] -> {:error, "Unknown #{noun} #{inspect(unknown)}"}
    end
  end

  # Conformance schedules saved before the multi-select stored a single
  # `suite`; the form edits either shape as a list.
  defp schedule_suites(%Schedule{test_type: :conformance, options: options}) do
    ReactiveProxy.Conformance.requested_suites(options || %{})
  end

  defp schedule_suites(%Schedule{}), do: ReactiveProxy.Conformance.suite_ids()

  defp normalize_multiplier(value) do
    case Integer.parse(to_string(value || "1")) do
      {n, ""} when n >= 1 and n <= 100 -> to_string(n)
      _ -> "1"
    end
  end

  defp save_schedule(socket, params, attrs) do
    actor = ReactiveProxy.SystemActor.new()
    editing = socket.assigns.editing_schedule

    result =
      case editing do
        nil ->
          Schedule
          |> Ash.Changeset.for_create(:create, attrs, actor: actor)
          |> Ash.create()

        %Schedule{} = schedule ->
          schedule
          |> Ash.Changeset.for_update(:update, attrs, actor: actor)
          |> Ash.update()
      end

    case result do
      {:ok, _schedule} ->
        {:noreply,
         socket
         |> assign(show_schedule_modal: false, editing_schedule: nil, schedule_form: nil)
         |> assign_config_data()
         |> put_flash(:info, if(editing, do: "Schedule updated", else: "Schedule created"))}

      {:error, error} ->
        Logger.error("Observatory: failed to save schedule: #{inspect(error)}")
        errors = ash_form_errors(error)
        socket = assign(socket, schedule_form: to_form(params, as: :schedule, errors: errors))

        socket =
          if errors == [] do
            put_flash(socket, :error, "Failed to save schedule: #{ash_error_message(error)}")
          else
            socket
          end

        {:noreply, socket}
    end
  end

  # Ash error translation for map-backed forms

  # Translates a form field's first error into a plain string for the
  # reactive_input/select components (core <.input> did this internally).
  defp field_error(%Phoenix.HTML.FormField{errors: [{msg, vars} | _]}) when is_binary(msg) do
    Enum.reduce(vars, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", error_var_to_string(value))
    end)
  end

  defp field_error(%Phoenix.HTML.FormField{}), do: nil

  defp error_var_to_string(value) when is_binary(value), do: value
  defp error_var_to_string(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp error_var_to_string(value), do: inspect(value)

  defp ash_form_errors(%{errors: errors}) when is_list(errors) do
    Enum.flat_map(errors, fn
      %{field: field, message: message} = err
      when is_atom(field) and not is_nil(field) and is_binary(message) ->
        vars = Map.get(err, :vars) || []
        vars = if Keyword.keyword?(vars), do: vars, else: []
        [{field, {message, vars}}]

      %{fields: [field | _], message: message} when is_atom(field) and is_binary(message) ->
        [{field, {message, []}}]

      _ ->
        []
    end)
  end

  defp ash_form_errors(_error), do: []

  defp ash_error_message(%{errors: errors}) when is_list(errors) do
    Enum.map_join(errors, "; ", fn
      %{message: message} when is_binary(message) -> message
      other -> inspect(other)
    end)
  end

  defp ash_error_message(error), do: inspect(error)

  @impl true
  def handle_info(:load_deferred_state, socket) do
    actor = ReactiveProxy.SystemActor.new()
    tenant_ids = lookup_tenant_ids_by_name(["Load Test", "System Test"])

    {:noreply,
     socket
     |> assign(
       system_running?: TestRun.has_active_run?(:system, actor),
       load_running?: TestRun.has_active_run?(:load, actor),
       conformance_running?: TestRun.has_active_run?(:conformance, actor),
       download_running?: TestRun.has_active_run?(:download, actor),
       abortable: RunAbort.abortable_by_type(actor),
       system_test_files: list_system_test_files(),
       load_test_tenant_id: Map.get(tenant_ids, "Load Test"),
       system_test_tenant_id: Map.get(tenant_ids, "System Test"),
       target_filter_options: list_target_filter_options()
     )
     |> assign_config_data()}
  end

  def handle_info(:refresh_trend_charts, socket) do
    {:noreply, socket |> load_trend_data() |> assign(trends_loading?: false)}
  end

  # PubSub

  def handle_info({:run_created, run_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()
    active_tab = socket.assigns.active_tab

    socket =
      socket
      |> assign(
        system_running?: TestRun.has_active_run?(:system, actor),
        load_running?: TestRun.has_active_run?(:load, actor),
        conformance_running?: TestRun.has_active_run?(:conformance, actor),
        download_running?: TestRun.has_active_run?(:download, actor),
        abortable: RunAbort.abortable_by_type(actor)
      )

    # Live insert new run at top if on page 1 and it passes filters.
    #
    # Instrumented because a created run sometimes never appears in an open
    # tab and only shows after a manual reload. Every branch below says which
    # one it took and what it saw, so the next occurrence identifies itself:
    # a `nil` lookup means the broadcast beat the row's visibility (and the
    # reload that follows may miss it too, leaving the list stale until the
    # page is reloaded), while `filtered` means the run was found but judged
    # not to belong in the current view.
    socket =
      if socket.assigns.current_page == 1 do
        case get_run_by_id(run_id, actor) do
          nil ->
            Logger.warning(
              "[Observatory UI] run_created #{run_id}: lookup returned nil — " <>
                "falling back to reload_stream (tab=#{active_tab})"
            )

            reloaded = reload_stream(socket, actor)

            # Whether the fallback actually recovered the run is the whole
            # question: if it is STILL missing, the list stays stale until the
            # page is reloaded by hand, which is the reported symptom.
            Logger.warning(
              "[Observatory UI] run_created #{run_id}: after reload_stream the run is " <>
                if(get_run_by_id(run_id, actor), do: "visible", else: "STILL MISSING")
            )

            reloaded

          run ->
            if run_in_view?(run, socket) do
              Logger.info(
                "[Observatory UI] run_created #{run_id}: inserted " <>
                  "(type=#{inspect(run.type)} protocol=#{inspect(run.protocol)} " <>
                  "status=#{inspect(run.status)} tab=#{active_tab})"
              )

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
              Logger.info(
                "[Observatory UI] run_created #{run_id}: filtered out " <>
                  "(type=#{inspect(run.type)} protocol=#{inspect(run.protocol)} " <>
                  "status=#{inspect(run.status)} tab=#{active_tab} " <>
                  "filters=#{inspect(socket.assigns.filters)}) — reload_stream"
              )

              reload_stream(socket, actor)
            end
        end
      else
        Logger.info(
          "[Observatory UI] run_created #{run_id}: page " <>
            "#{socket.assigns.current_page} (not 1) — counts only"
        )

        # Not on page 1 - just update counts
        total_count =
          count_filtered_runs(
            socket.assigns.filters,
            actor,
            active_tab,
            time_range_bounds(socket)
          )

        assign(socket,
          total_count: total_count,
          total_pages: max(ceil(total_count / @page_size), 1)
        )
      end

    {:noreply, socket}
  end

  def handle_info({:run_started, run_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()

    # A run moving pending -> running changes BOTH abort buttons: the queue
    # shrinks by one and there is now something to abort in flight. Refreshing
    # only on created/completed left the row frozen showing "Abort queued (1)"
    # against a run that was already executing.
    socket = assign(socket, abortable: RunAbort.abortable_by_type(actor))

    socket =
      case get_run_by_id(run_id, actor) do
        nil ->
          socket

        run ->
          if run_in_view?(run, socket) do
            update_listed_run(socket, run)
          else
            # ⚠️ Delete, do not ignore. A run can stop passing the filters
            # while it is on screen — a load batch parent is shown only while
            # PENDING, so the moment it starts it must leave the list.
            # Ignoring it left a stale "pending" row sitting under the very
            # children it had already spawned.
            stream_delete(socket, :runs, run)
          end
      end

    # Auto-subscribe to live output if this run is expanded
    socket =
      if MapSet.member?(socket.assigns.expanded_ids, run_id) do
        maybe_subscribe_live_output(socket, run_id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:run_completed, run_id}, socket) do
    actor = ReactiveProxy.SystemActor.new()

    # Only refresh trends if the panel is visible; mark stale so expanding later triggers reload
    socket =
      if socket.assigns.trends_collapsed do
        assign(socket, trends_initialized?: false)
      else
        send(self(), :refresh_trend_charts)
        assign(socket, trends_loading?: true)
      end

    socket =
      socket
      |> assign(
        system_running?: TestRun.has_active_run?(:system, actor),
        load_running?: TestRun.has_active_run?(:load, actor),
        conformance_running?: TestRun.has_active_run?(:conformance, actor),
        download_running?: TestRun.has_active_run?(:download, actor),
        abortable: RunAbort.abortable_by_type(actor)
      )
      |> maybe_unsubscribe_live_output(run_id)

    # Update the completed run in-place if it's visible
    socket =
      case get_run_by_id(run_id, actor) do
        nil ->
          socket

        run ->
          if run_in_view?(run, socket) do
            # Reload expanded data so the static raw_output is available
            socket = update_listed_run(socket, run)

            if MapSet.member?(socket.assigns.expanded_ids, run_id) do
              load_expanded_data(socket, run_id)
            else
              socket
            end
          else
            # Same reason as run_started: a finished batch parent is hidden,
            # and a hidden row must be removed rather than left stale.
            stream_delete(socket, :runs, run)
          end
      end

    {:noreply, socket}
  end

  def handle_info({:output_chunk, run_id, chunk}, socket) do
    if Map.has_key?(socket.assigns.live_output, run_id) do
      # The <pre> element has phx-update="ignore" so LiveView won't patch it.
      # The JS LiveOutput hook owns all DOM updates via push_event.
      {:noreply, push_event(socket, "append_output", %{run_id: run_id, text: chunk})}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:output_complete, run_id}, socket) do
    {:noreply, maybe_unsubscribe_live_output(socket, run_id)}
  end

  # A run that starts or finishes is updated where it is listed. Past page 1
  # it may not be listed here at all — it is most likely one of page 1's —
  # and a plain insert appended it to the bottom of this page, so there it
  # only updates a row already shown, the way `run_created` only updates the
  # counts on those pages.
  defp update_listed_run(socket, run) do
    if socket.assigns.current_page == 1 do
      stream_insert(socket, :runs, run)
    else
      stream_insert(socket, :runs, run, update_only: true)
    end
  end

  # Render

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_user={@current_user}
      user_tenants={@user_tenants}
      default_tenant_id={@default_tenant_id}
      static_changed?={@static_changed?}
      current_uri={@current_uri}
      active_section={:observatory}
    >
      <div>
        <h1 class="text-2xl font-bold text-gray-900 dark:text-white mb-6">
          Test Observatory
        </h1>

        <div
          data-palette-section="Navigation"
          class="bg-white dark:bg-gray-800 shadow-sm rounded-lg mb-6 px-6"
        >
          <.reactive_tabs
            id="observatory-tabs"
            active={@active_tab}
            on_change="switch_tab"
            class="border-none mb-0"
          >
            <:tab id="load" label="Load Tests" />
            <:tab id="system" label="System Tests" />
            <:tab id="conformance" label="Conformance" />
            <:tab id="download" label="Downloads" />
            <:tab :if={@admin?} id="config" label="Configuration" />
          </.reactive_tabs>
        </div>

        <%!-- Configuration tab (targets, schedules, runner status) --%>
        <.config_tab
          :if={@active_tab == "config"}
          runner_available?={@runner_available?}
          runner_manifest={@runner_manifest}
          targets={@targets}
          schedules={@schedules}
        />
        <.target_modal :if={@show_target_modal} form={@target_form} editing={@editing_target != nil} />
        <.schedule_modal
          :if={@show_schedule_modal}
          form={@schedule_form}
          editing={@editing_schedule != nil}
          active_targets={@active_targets}
          load_test_protocols={@load_test_protocols}
          valid_payloads={@valid_payloads}
          valid_methods={@valid_methods}
          warmup_options={@warmup_options}
          conformance_suites={@conformance_suites}
          presets={@load_presets}
          pipeline_doors={@pipeline_doors}
          pipeline_profiles={@pipeline_profiles}
          pipeline_modes={@pipeline_modes}
        />

        <%!-- Trends (collapsible) --%>
        <.collapsible_section
          :if={@active_tab != "config"}
          title="Trends"
          collapsed={@trends_collapsed}
          toggle_event="toggle_trends"
        >
          <%= if @trends_loading? do %>
            <.details_loading message="Loading trend charts..." />
          <% else %>
            <%!-- System Test Chart --%>
            <%= if @active_tab == "system" do %>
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

            <%!-- Conformance Chart --%>
            <%= if @active_tab == "conformance" do %>
              <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                <h2 class="text-lg font-medium mb-4">Conformance Cases</h2>
                <%= if @conformance_trend_empty? do %>
                  <div
                    class="flex items-center justify-center text-gray-400 text-sm"
                    style="min-height: 250px;"
                  >
                    No conformance data available for the selected time range.
                  </div>
                <% else %>
                  <div
                    id="conformance-chart"
                    phx-hook="ObservatoryChart"
                    phx-update="ignore"
                    style="min-height: 250px;"
                  >
                  </div>
                <% end %>
              </div>
            <% end %>

            <%!-- Load Test Charts --%>
            <%= if @active_tab == "load" do %>
              <%!-- Load Test Filters --%>
              <div class="flex flex-wrap items-center gap-4 mb-4">
                <div class="flex flex-wrap items-center gap-2">
                  <span class="text-sm text-gray-500">Protocol:</span>
                  <.loading_pill
                    click="change_protocol"
                    param="protocol"
                    value="all"
                    label="All"
                    selected={length(@protocols) == length(@load_test_protocols)}
                  />
                  <%= for proto <- @load_test_protocols do %>
                    <.loading_pill
                      click="change_protocol"
                      param="protocol"
                      value={proto}
                      label={proto}
                      selected={proto in @protocols}
                    />
                  <% end %>
                </div>
                <div class="flex flex-wrap items-center gap-2">
                  <span class="text-sm text-gray-500">Scenario:</span>
                  <.loading_pill
                    click="change_scenario"
                    param="scenario"
                    value="all"
                    label="All"
                    selected={length(@scenarios) == length(@all_scenario_ints)}
                  />
                  <%= for {num, label} <- Enum.sort(@scenario_labels) do %>
                    <.loading_pill
                      click="change_scenario"
                      param="scenario"
                      value={to_string(num)}
                      label={label}
                      selected={num in @scenarios}
                    />
                  <% end %>
                </div>
                <div class="flex flex-wrap items-center gap-2">
                  <span class="text-sm text-gray-500">Payload:</span>
                  <.loading_pill
                    click="change_payload"
                    param="payload"
                    value="all"
                    label="All"
                    selected={length(@payloads) == length(@valid_payloads)}
                  />
                  <%= for mode <- @valid_payloads do %>
                    <.loading_pill
                      click="change_payload"
                      param="payload"
                      value={mode}
                      label={String.capitalize(mode)}
                      selected={mode in @payloads}
                    />
                  <% end %>
                </div>
                <div class="flex flex-wrap items-center gap-2">
                  <span class="text-sm text-gray-500">Method:</span>
                  <.loading_pill
                    click="change_method"
                    param="method"
                    value="all"
                    label="All"
                    selected={length(@methods) == length(@valid_methods)}
                  />
                  <%= for method <- @valid_methods do %>
                    <.loading_pill
                      click="change_method"
                      param="method"
                      value={method}
                      label={String.upcase(method)}
                      selected={method in @methods}
                    />
                  <% end %>
                </div>
                <%!-- Pipeline axes (047), single-select. Any on all three
                     draws plain runs only; choosing one draws pipeline runs.
                     See `PipelineAxes.filter_trend_metrics/4`. --%>
                <div
                  :for={
                    {axis, heading, current, values} <- [
                      {"door", "Door", @trend_door, @pipeline_doors},
                      {"profile", "Pipeline", @trend_profile, @pipeline_profiles},
                      {"mode", "Mode", @trend_mode, @pipeline_modes}
                    ]
                  }
                  id={"trend-axis-#{axis}"}
                  class="flex flex-wrap items-center gap-2"
                >
                  <span class="text-sm text-gray-500">{heading}:</span>
                  <.axis_pill axis={axis} value="" label="Any" selected={current == ""} />
                  <.axis_pill
                    :for={value <- values}
                    axis={axis}
                    value={value}
                    label={value}
                    selected={current == value}
                  />
                </div>
                <div class="flex items-center gap-2 ml-auto">
                  <label class="flex items-center gap-1.5 cursor-pointer select-none">
                    <span class="text-sm text-gray-500">Show Direct</span>
                    <button
                      type="button"
                      phx-click="toggle_direct"
                      class={[
                        "relative inline-flex h-5 w-9 items-center rounded-full transition-colors",
                        if(@show_direct,
                          do: "bg-blue-500",
                          else: "bg-gray-300 dark:bg-gray-600"
                        )
                      ]}
                    >
                      <span class={[
                        "inline-block h-3.5 w-3.5 transform rounded-full bg-white transition-transform",
                        if(@show_direct, do: "translate-x-4.5", else: "translate-x-0.5")
                      ]} />
                    </button>
                  </label>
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
                  <%!-- Proxy Overhead Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-1">Proxy Overhead</h2>
                    <p class="text-sm text-gray-500 dark:text-gray-300 mb-4">
                      Additional response time added by the proxy (avg - direct avg)
                    </p>
                    <div
                      id="overhead-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Server-Side Protocol Overhead Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-1">Server-Side Protocol Overhead</h2>
                    <p class="text-sm text-gray-500 dark:text-gray-300 mb-4">
                      Server-measured overhead per protocol (total request − outbound)
                    </p>
                    <div
                      id="server-protocol-overhead-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- CPU per Request Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-1">CPU per Request</h2>
                    <%!-- The two views have different legends, so each gets a text
                         that names only what is on screen. --%>
                    <p
                      :if={@load_trend_multi?}
                      id="node-cpu-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      One line per protocol and scenario: the CPU time the proxy used for each request, all
                      cores added together. It includes the work the proxy finishes after the last response
                      has gone out (writing recordings to the database, closing connections). Lower is
                      better. Select a single protocol, scenario and payload to see it with and without
                      that clean-up work.
                    </p>
                    <p
                      :if={not @load_trend_multi?}
                      id="node-cpu-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      CPU time the proxy used for each request, all cores added together. Lower is better.
                      "Until the last response" stops counting when the last response has gone out.
                      "Including clean-up" also counts what the proxy finishes after that (writing
                      recordings to the database, closing connections), so it is the full cost of a request.
                    </p>
                    <div
                      id="node-cpu-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Reductions per Request Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-1">Reductions per Request</h2>
                    <p
                      :if={@load_trend_multi?}
                      id="node-reductions-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      One line per protocol and scenario: the reductions the proxy spent on each request,
                      including the work it finishes after the last response has gone out. A reduction is
                      the Erlang VM's own count of work done. It has no clock in it, so a busy machine does
                      not move it, which makes it the steadiest figure for comparing two builds. Lower is
                      better. It undercounts work done in native code, such as TLS encryption. Select a
                      single protocol, scenario and payload to see it with and without that clean-up work.
                    </p>
                    <p
                      :if={not @load_trend_multi?}
                      id="node-reductions-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      Reductions the proxy spent on each request. A reduction is the Erlang VM's own count
                      of work done. It has no clock in it, so a busy machine does not move it, which makes
                      it the steadiest figure for comparing two builds. Lower is better. It undercounts
                      work done in native code, such as TLS encryption. "Until the last response" stops
                      counting when the last response has gone out. "Including clean-up" also counts what
                      the proxy finishes after that (writing recordings to the database, closing
                      connections).
                    </p>
                    <div
                      id="node-reductions-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Proxy Memory Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-1">Proxy Memory</h2>
                    <p
                      :if={@load_trend_multi?}
                      id="node-memory-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      One line per protocol and scenario: the most the proxy's memory grew during the run,
                      compared with just before it. Lower is better. Select a single protocol, scenario and
                      payload to also see what was left over after the run.
                    </p>
                    <p
                      :if={not @load_trend_multi?}
                      id="node-memory-chart-help"
                      class="text-sm text-gray-500 dark:text-gray-300 mb-4"
                    >
                      How much the proxy's memory grew, compared with just before the run. "Highest during
                      the run" is the peak; "Left over after the run" is what it still held once the run had
                      finished, and below zero means it ended smaller than it started. "Highest, binaries
                      only" is the share of the peak held in large binaries (request and response bodies).
                    </p>
                    <div
                      id="node-memory-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Response Time Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-4">Response Time</h2>
                    <div
                      id="response-time-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Throughput Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-4">Throughput (Proxy vs Direct)</h2>
                    <div
                      id="throughput-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Data Throughput Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-4">Data Throughput (MB/s)</h2>
                    <div
                      id="data-throughput-chart"
                      phx-hook="ObservatoryChart"
                      phx-update="ignore"
                      style="min-height: 250px;"
                    >
                    </div>
                  </div>

                  <%!-- Error Rate Chart --%>
                  <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-6">
                    <h2 class="text-lg font-medium mb-4">Error Rate (Proxy vs Direct)</h2>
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
          <% end %>
        </.collapsible_section>

        <%!-- Filter Panel --%>
        <.reactive_filter_panel
          :if={@active_tab != "config"}
          id="observatory-filters"
          collapsed={@filters_collapsed}
          active_filter_count={@active_filter_count}
          displayed_count={@displayed_count}
          total_count={@total_count}
          item_type="runs"
          filter_description="Filter runs by status"
          toggle_event="toggle_filters"
          clear_event="clear_filters"
          filter_event="update_filters"
          filter_errors={@filter_errors}
          grid_class="grid-cols-1 sm:grid-cols-2 md:grid-cols-3 lg:grid-cols-6"
        >
          <:collapsed_extra>
            <form id="observatory-time-range-form" phx-change="change_time_range">
              <.range_select
                compact
                id="observatory-time-range-compact"
                name="time_range"
                range={@time_range}
                anchor={@time_anchor}
                date_from={@date_from}
                date_to={@date_to}
                timezone={@timezone}
              />
            </form>
            <form
              :if={@time_range == "custom"}
              id="observatory-date-range-form"
              phx-change="change_date_range"
              class="flex items-center gap-2"
            >
              <label class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap">From</label>
              <input
                aria-label="From"
                type="datetime-local"
                name="date_from"
                value={@date_from}
                class={[
                  "text-xs border rounded px-2 py-1 bg-white dark:bg-gray-700 dark:text-gray-300 focus:outline-none focus:ring-1",
                  if(Map.get(@filter_errors, :date_from),
                    do: "border-red-500 dark:border-red-500 focus:ring-red-500",
                    else: "border-gray-300 dark:border-gray-600 focus:ring-blue-500"
                  )
                ]}
              />
              <label class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap">To</label>
              <input
                aria-label="To"
                type="datetime-local"
                name="date_to"
                value={@date_to}
                class={[
                  "text-xs border rounded px-2 py-1 bg-white dark:bg-gray-700 dark:text-gray-300 focus:outline-none focus:ring-1",
                  if(Map.get(@filter_errors, :date_to),
                    do: "border-red-500 dark:border-red-500 focus:ring-red-500",
                    else: "border-gray-300 dark:border-gray-600 focus:ring-blue-500"
                  )
                ]}
              />
            </form>
          </:collapsed_extra>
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
              {"Pending", "pending"},
              {"Cancelled", "cancelled"}
            ]}
          />
          <.reactive_filter_select
            label="Target"
            name="filters[target]"
            value={@filters["target"]}
            options={target_filter_select_options(@target_filter_options)}
          />
          <%!-- Paste an `x-load-test-run-id` header value (or the first block
               of one) to land on the run that produced the request. Debounced
               so typing a uuid is one patch, not thirty-six. --%>
          <.reactive_filter_text_input
            label="Run ID"
            name="filters[run_id]"
            value={@filters["run_id"]}
            placeholder="Paste a run id"
            phx-debounce="300"
          />
          <.reactive_filter_select
            :if={@active_tab == "load"}
            label="Size"
            name="filters[payload]"
            value={@filters["payload"]}
            options={
              [{"All Sizes", ""}] ++
                Enum.map(@valid_payloads, &{String.capitalize(&1), &1})
            }
          />
          <.reactive_filter_select
            :if={@active_tab == "load"}
            label="Protocol"
            name="filters[protocol]"
            value={@filters["protocol"]}
            options={
              [{"All Protocols", ""}] ++
                Enum.map(@load_test_protocols, fn p -> {p, p} end)
            }
          />
          <.reactive_filter_select
            :if={@active_tab == "load"}
            label="Door"
            name="filters[door]"
            value={@filters["door"]}
            options={[{"Any Door", ""}] ++ Enum.map(@pipeline_doors, &{&1, &1})}
          />
          <.reactive_filter_select
            :if={@active_tab == "load"}
            label="Pipeline"
            name="filters[profile]"
            value={@filters["profile"]}
            options={[{"Any Pipeline", ""}] ++ Enum.map(@pipeline_profiles, &{&1, &1})}
          />
          <.reactive_filter_select
            :if={@active_tab == "load"}
            label="Mode"
            name="filters[mode]"
            value={@filters["mode"]}
            options={[{"Any Mode", ""}] ++ Enum.map(@pipeline_modes, &{&1, &1})}
          />
          <.reactive_filter_select
            :if={@active_tab == "conformance"}
            label="Suite"
            name="filters[suite]"
            value={@filters["suite"]}
            options={[{"All Suites", ""}] ++ Enum.map(@conformance_suites, &{&1.name, &1.id})}
          />
          <.range_select
            id="observatory-time-range"
            name="time_range"
            range={@time_range}
            anchor={@time_anchor}
            date_from={@date_from}
            date_to={@date_to}
            timezone={@timezone}
            phx-change="change_time_range"
          />
          <.reactive_filter_text_input
            :if={@time_range == "custom"}
            label="From Date"
            name="date_from"
            value={@date_from}
            type="datetime-local"
            phx-change="change_date_range"
            error={Map.get(@filter_errors, :date_from)}
          />
          <.reactive_filter_text_input
            :if={@time_range == "custom"}
            label="To Date"
            name="date_to"
            value={@date_to}
            type="datetime-local"
            phx-change="change_date_range"
            error={Map.get(@filter_errors, :date_to)}
          />

          <:action>
            <% abortable = abortable_for(assigns) %>
            <button
              :if={abortable.running}
              type="button"
              phx-click="abort_current"
              data-confirm="Abort the running test? The runner process is killed and the run is recorded as cancelled."
              title="Stop the run that is executing now"
              class="h-[38px] px-4 text-sm rounded-md bg-red-600 text-white hover:bg-red-700 focus:outline-none focus:ring-2 focus:ring-red-500 flex items-center"
            >
              <.icon name="hero-stop-circle" class="w-4 h-4 mr-1" /> Abort current
            </button>
            <button
              :if={abortable.queued > 0}
              type="button"
              phx-click="abort_queued"
              data-confirm="Cancel the queued runs? Runs that have not started are recorded as cancelled."
              title="Cancel runs that have not started yet"
              class="h-[38px] px-4 text-sm rounded-md bg-red-100 text-red-800 hover:bg-red-200 dark:bg-red-900/30 dark:text-red-300 dark:hover:bg-red-900/50 focus:outline-none focus:ring-2 focus:ring-red-500 flex items-center"
            >
              <.icon name="hero-x-circle" class="w-4 h-4 mr-1" /> Abort queued ({abortable.queued})
            </button>
          </:action>
          <:action>
            <%= if MapSet.size(@selected_runs) == 2 do %>
              <.link
                navigate={build_compare_path(@selected_runs, @url_params)}
                class="h-[38px] px-4 text-sm rounded-md bg-indigo-600 text-white hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-indigo-500 flex items-center"
              >
                <.icon name="hero-arrows-right-left" class="w-4 h-4 mr-1" /> Compare
              </.link>
            <% end %>
            <div :if={@active_tab == "system"} class="relative" data-palette-section="Actions">
              <button
                type="button"
                phx-click="toggle_system_selector"
                class={[
                  "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center",
                  if(@system_running?,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                    else: "bg-blue-600 text-white hover:bg-blue-700"
                  )
                ]}
                disabled={@system_running?}
              >
                <.icon name="hero-play" class="w-4 h-4 mr-1" />
                {if @system_running?, do: "System Running...", else: "Run System"}
                <.icon name="hero-chevron-down" class="w-3 h-3 ml-1" />
              </button>
              <%= if @show_system_selector do %>
                <div
                  class="absolute right-0 top-full mt-1 z-50 bg-white dark:bg-[#18181B] border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg"
                  phx-click-away="close_system_selector"
                >
                  <div class="min-w-[260px] p-3">
                    <.runner_unavailable_banner :if={not @runner_available?} />
                    <.target_picker
                      :if={@admin?}
                      id="system-target-picker"
                      label="System test target"
                      event="select_system_target"
                      active_targets={@active_targets}
                      selected_id={@selected_system_target_id}
                    />
                    <div class="flex items-center gap-1 mb-2">
                      <button
                        :for={
                          {mode, label} <- [
                            {"all", "All"},
                            {"failed", "Failed"},
                            {"pick", "Pick"}
                          ]
                        }
                        type="button"
                        phx-click="select_system_test_mode"
                        phx-value-mode={mode}
                        class={[
                          "px-3 py-1 text-xs rounded-full font-medium",
                          if(@selected_system_test_mode == mode,
                            do: "bg-blue-600 text-white",
                            else:
                              "bg-gray-100 dark:bg-gray-700 text-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-600"
                          )
                        ]}
                      >
                        {label}
                      </button>
                    </div>
                    <%= if @selected_system_test_mode == "failed" do %>
                      <%= if @last_failed_files == [] do %>
                        <p class="text-xs text-gray-500 dark:text-gray-300 px-2 py-2">
                          No failed files in the last run
                        </p>
                      <% else %>
                        <div class="space-y-1 max-h-[240px] overflow-y-auto">
                          <div
                            :for={file <- @last_failed_files}
                            class="flex items-center gap-2 px-2 py-1 text-sm"
                          >
                            <.icon
                              name="hero-x-circle"
                              class="w-4 h-4 text-red-500 dark:text-red-400 shrink-0"
                            />
                            <span class="text-gray-800 dark:text-gray-200">
                              {file |> Path.basename() |> String.replace_suffix("_test.exs", "")}
                            </span>
                          </div>
                        </div>
                      <% end %>
                    <% end %>
                    <%= if @selected_system_test_mode == "pick" do %>
                      <div class="space-y-1 max-h-[240px] overflow-y-auto">
                        <label
                          :for={file <- @system_test_files}
                          class="flex items-center gap-2 px-2 py-1 rounded hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer text-sm"
                        >
                          <input
                            type="checkbox"
                            checked={MapSet.member?(@selected_system_test_files, file)}
                            phx-click="toggle_system_test_file"
                            phx-value-file={file}
                            class="rounded border-gray-300 dark:border-gray-600"
                          />
                          <span class="text-gray-800 dark:text-gray-200">
                            {file |> Path.basename() |> String.replace_suffix("_test.exs", "")}
                          </span>
                        </label>
                      </div>
                    <% end %>
                    <div class="mt-3 pt-2 border-t border-gray-200 dark:border-gray-700">
                      <button
                        type="button"
                        phx-click="trigger_system"
                        disabled={not @runner_available?}
                        class={[
                          "w-full h-[32px] px-3 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center justify-center",
                          if(@runner_available?,
                            do: "bg-blue-600 text-white hover:bg-blue-700",
                            else:
                              "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed"
                          )
                        ]}
                      >
                        <.icon name="hero-play" class="w-4 h-4 mr-1" /> Run
                      </button>
                    </div>
                  </div>
                </div>
              <% end %>
            </div>
            <div
              :if={@active_tab == "conformance"}
              class="relative"
              data-palette-section="Actions"
            >
              <button
                type="button"
                id="run-conformance-button"
                phx-click="toggle_conformance_selector"
                class={[
                  "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-purple-500 flex items-center",
                  if(@conformance_running?,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                    else: "bg-purple-600 text-white hover:bg-purple-700"
                  )
                ]}
                disabled={@conformance_running?}
              >
                <.icon name="hero-play" class="w-4 h-4 mr-1" />
                {if @conformance_running?, do: "Conformance Running...", else: "Run Conformance"}
                <.icon name="hero-chevron-down" class="w-3 h-3 ml-1" />
              </button>
              <%= if @show_conformance_selector do %>
                <div
                  id="conformance-selector"
                  class="absolute right-0 top-full mt-1 z-50 bg-white dark:bg-[#18181B] border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg"
                  phx-click-away="close_conformance_selector"
                >
                  <div class="min-w-[260px] p-3">
                    <.runner_unavailable_banner :if={not @runner_available?} />
                    <.callout
                      :if={@runner_available? and not @conformance_runner_available?}
                      kind={:warning}
                      size={:sm}
                      class="mb-2"
                    >
                      The conformance runner is not bundled with this deployment.
                    </.callout>
                    <div class="mb-2">
                      <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                        Target
                      </span>
                      <div
                        id="conformance-target"
                        class="mt-1 px-2 py-1 text-sm rounded flex items-center justify-between gap-2 bg-blue-50 dark:bg-blue-900/30 text-blue-700 dark:text-blue-300"
                        title="Conformance suites dial back to this instance's own listeners"
                      >
                        <span class="truncate">local</span>
                        <.icon name="hero-check" class="w-4 h-4 shrink-0" />
                      </div>
                    </div>
                    <div class="flex items-center justify-between mb-2 text-xs">
                      <span class="font-medium text-gray-700 dark:text-gray-300">Suites</span>
                      <div class="flex gap-2">
                        <button
                          type="button"
                          phx-click="select_all_conformance_suites"
                          class="text-blue-600 dark:text-blue-400 hover:underline"
                        >
                          All
                        </button>
                        <button
                          type="button"
                          phx-click="deselect_all_conformance_suites"
                          class="text-blue-600 dark:text-blue-400 hover:underline"
                        >
                          None
                        </button>
                      </div>
                    </div>
                    <div class="space-y-1 max-h-[280px] overflow-y-auto">
                      <label
                        :for={suite <- @conformance_suites}
                        id={"conformance-suite-#{suite.id}"}
                        title={
                          if(suite.available?,
                            do: suite.description,
                            else: suite.unavailable_reason
                          )
                        }
                        class={[
                          "flex items-start gap-2 px-2 py-1 rounded text-sm",
                          if(suite.available?,
                            do: "hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer",
                            else: "cursor-not-allowed"
                          )
                        ]}
                      >
                        <input
                          type="checkbox"
                          checked={MapSet.member?(@selected_conformance_suites, suite.id)}
                          disabled={not suite.available?}
                          phx-click="toggle_conformance_suite"
                          phx-value-suite={suite.id}
                          class="mt-0.5 rounded border-gray-300 dark:border-gray-600"
                        />
                        <span class="min-w-0">
                          <span class={[
                            "block",
                            if(suite.available?,
                              do: "text-gray-800 dark:text-gray-200",
                              else: "text-gray-600 dark:text-gray-300"
                            )
                          ]}>
                            {suite.name}
                          </span>
                          <span class="block text-xs text-gray-500 dark:text-gray-300">
                            {suite.target}
                          </span>
                          <span
                            :if={not suite.available?}
                            class="block text-xs text-amber-600 dark:text-amber-400"
                          >
                            {suite.unavailable_reason}
                          </span>
                        </span>
                      </label>
                    </div>
                    <button
                      type="button"
                      id="trigger-conformance-button"
                      phx-click="trigger_conformance"
                      disabled={
                        not @runner_available? or not @conformance_runner_available? or
                          @conformance_running? or
                          MapSet.size(@selected_conformance_suites) == 0
                      }
                      class={[
                        "mt-2 w-full h-[32px] text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-purple-500 flex items-center justify-center",
                        if(
                          not @runner_available? or not @conformance_runner_available? or
                            @conformance_running? or
                            MapSet.size(@selected_conformance_suites) == 0,
                          do:
                            "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                          else: "bg-purple-600 text-white hover:bg-purple-700"
                        )
                      ]}
                    >
                      <.icon name="hero-play" class="w-4 h-4 mr-1" />
                      {run_conformance_label(MapSet.size(@selected_conformance_suites))}
                    </button>
                  </div>
                </div>
              <% end %>
            </div>
            <div :if={@active_tab == "download"} class="relative" data-palette-section="Actions">
              <button
                type="button"
                id="run-download-button"
                phx-click="toggle_download_selector"
                class={[
                  "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center",
                  if(@download_running?,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                    else: "bg-blue-600 text-white hover:bg-blue-700"
                  )
                ]}
                disabled={@download_running?}
              >
                <.icon name="hero-play" class="w-4 h-4 mr-1" />
                {if @download_running?, do: "Download Running...", else: "Run Download"}
                <.icon name="hero-chevron-down" class="w-3 h-3 ml-1" />
              </button>
              <%= if @show_download_selector do %>
                <div
                  id="download-selector"
                  class="absolute right-0 top-full mt-1 z-50 bg-white dark:bg-[#18181B] border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg"
                  phx-click-away="close_download_selector"
                >
                  <div class="min-w-[300px] p-3">
                    <.runner_unavailable_banner :if={not @runner_available?} />
                    <.callout
                      :if={@runner_available? and not @download_runner_available?}
                      kind={:warning}
                      size={:sm}
                      class="mb-2"
                    >
                      The download suite is not bundled with this deployment.
                    </.callout>
                    <p class="mb-2 text-xs text-gray-500 dark:text-gray-300">
                      Resolves a large Maven dependency tree twice — direct and through the
                      proxy — and SHA-256 compares every artifact. Maven runs in a docker
                      sidecar; traffic is attributed to the Load Test tenant.
                    </p>
                    <div class="mb-2">
                      <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                        Protocol
                      </span>
                      <div class="mt-1 flex gap-2">
                        <.loading_pill
                          :for={
                            {value, label} <- [
                              {"http1", "HTTP/1.1 (TLS)"},
                              {"http2", "HTTP/2"},
                              {"both", "Both"}
                            ]
                          }
                          click="select_download_protocol"
                          param="protocol"
                          value={value}
                          label={label}
                          selected={@selected_download_protocol == value}
                        />
                      </div>
                    </div>
                    <p
                      :if={@selected_download_protocol == "both"}
                      class="mb-2 text-xs text-gray-500 dark:text-gray-300"
                    >
                      Both protocols run as two runs, one after the other.
                    </p>
                    <button
                      type="button"
                      id="trigger-download-button"
                      phx-click="trigger_download"
                      disabled={
                        not @runner_available? or not @download_runner_available? or
                          @download_running?
                      }
                      class={[
                        "mt-2 w-full h-[32px] text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center justify-center",
                        if(
                          not @runner_available? or not @download_runner_available? or
                            @download_running?,
                          do:
                            "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                          else: "bg-blue-600 text-white hover:bg-blue-700"
                        )
                      ]}
                    >
                      <.icon name="hero-play" class="w-4 h-4 mr-1" /> Run download verification
                    </button>
                  </div>
                </div>
              <% end %>
            </div>
            <div :if={@active_tab == "load"} class="relative" data-palette-section="Actions">
              <button
                type="button"
                phx-click="toggle_load_selector"
                class={[
                  "h-[38px] px-4 text-sm rounded-md focus:outline-none focus:ring-2 focus:ring-green-500 flex items-center",
                  if(@load_running?,
                    do:
                      "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                    else: "bg-green-700 text-white hover:bg-green-800"
                  )
                ]}
                disabled={@load_running?}
              >
                <.icon name="hero-play" class="w-4 h-4 mr-1" />
                {if @load_running?, do: "Load Running...", else: "Run Load"}
                <.icon name="hero-chevron-down" class="w-3 h-3 ml-1" />
              </button>
              <%= if @show_load_selector do %>
                <div
                  id="load-selector-panel"
                  class="absolute right-0 top-full mt-1 z-50 w-[calc(100vw-2rem)] max-w-[44rem] max-h-[calc(100vh-10rem)] overflow-y-auto bg-white dark:bg-[#18181B] border border-gray-200 dark:border-gray-700 rounded-lg shadow-lg"
                  phx-click-away="close_load_selector"
                >
                  <div class="p-3">
                    <.runner_unavailable_banner :if={not @runner_available?} />
                    <div class="grid grid-cols-1 md:grid-cols-2 gap-x-4">
                      <%!-- Left: what to run against and which protocols. --%>
                      <div id="load-selector-left" class="min-w-0">
                        <.target_picker
                          :if={@admin?}
                          id="load-target-picker"
                          label="Load test target"
                          event="select_load_target"
                          active_targets={@active_targets}
                          selected_id={@selected_load_target_id}
                        />
                        <.load_preset_picker
                          presets={@load_presets}
                          selected={@selected_load_preset}
                        />
                        <div class="flex items-center justify-between mb-2 text-xs">
                          <span class="font-medium text-gray-700 dark:text-gray-300">
                            Protocols
                            <span
                              :if={@selected_load_preset}
                              class="font-normal text-gray-500 dark:text-gray-400"
                            >
                              (optional)
                            </span>
                          </span>
                          <div class="flex gap-2">
                            <button
                              type="button"
                              phx-click="select_all_load_protocols"
                              class="text-blue-600 dark:text-blue-400 hover:underline"
                            >
                              All
                            </button>
                            <button
                              type="button"
                              phx-click="deselect_all_load_protocols"
                              class="text-blue-600 dark:text-blue-400 hover:underline"
                            >
                              None
                            </button>
                          </div>
                        </div>
                        <div class="space-y-1 max-h-[160px] overflow-y-auto">
                          <label
                            :for={protocol <- @load_test_protocols}
                            class="flex items-center gap-2 px-2 py-1 rounded hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer text-sm"
                          >
                            <input
                              type="checkbox"
                              checked={MapSet.member?(@selected_load_protocols, protocol)}
                              phx-click="toggle_load_protocol"
                              phx-value-protocol={protocol}
                              class="rounded border-gray-300 dark:border-gray-600"
                            />
                            <span class="text-gray-800 dark:text-gray-200">{protocol}</span>
                          </label>
                        </div>
                      </div>
                      <%!-- Right: pipeline axes and the load knobs. The first
                           visible section drops its top rule. --%>
                      <div
                        id="load-selector-right"
                        class="min-w-0 mt-2 pt-2 border-t border-gray-200 dark:border-gray-700 md:mt-0 md:pt-0 md:border-t-0 md:pl-4 md:border-l [&>*:first-child]:mt-0 [&>*:first-child]:pt-0 [&>*:first-child]:border-t-0"
                      >
                        <div
                          :if={is_nil(@selected_load_preset)}
                          id="load-pipeline-axes"
                          class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700"
                        >
                          <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                            Pipeline
                            <span class="font-normal text-gray-500 dark:text-gray-400">(optional)</span>
                          </span>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-0.5">
                            Tick a profile to run the load through pipelines. Unticked doors
                            default to forward, unticked modes to interpreted.
                          </p>
                          <div
                            :for={
                              {axis, prefix, label, values, selected} <- [
                                {"doors", "door", "Door", @pipeline_doors, @selected_load_doors},
                                {"pipeline_profiles", "profile", "Pipeline profile",
                                 @pipeline_profiles, @selected_load_profiles},
                                {"modes", "mode", "Mode", @pipeline_modes, @selected_load_modes}
                              ]
                            }
                            id={"load-pipeline-#{axis}"}
                            class="mt-1.5"
                          >
                            <span class="block text-xs text-gray-600 dark:text-gray-400">{label}</span>
                            <div class="flex flex-wrap gap-x-3 gap-y-1 mt-0.5">
                              <label
                                :for={value <- values}
                                class="flex items-center gap-1.5 cursor-pointer text-sm"
                              >
                                <input
                                  type="checkbox"
                                  id={"load-#{prefix}-#{String.replace(value, ":", "-")}"}
                                  checked={MapSet.member?(selected, value)}
                                  phx-click="toggle_load_axis"
                                  phx-value-axis={axis}
                                  phx-value-option={value}
                                  class="rounded border-gray-300 dark:border-gray-600"
                                />
                                <span class="text-gray-800 dark:text-gray-200">{value}</span>
                              </label>
                            </div>
                          </div>
                        </div>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                            Payload Size
                          </span>
                          <div class="flex gap-2 mt-1">
                            <label
                              :for={payload <- @valid_payloads}
                              class="flex items-center gap-1.5 cursor-pointer text-sm"
                            >
                              <input
                                type="checkbox"
                                checked={MapSet.member?(@selected_payloads, payload)}
                                phx-click="toggle_load_payload"
                                phx-value-payload={payload}
                                class="rounded border-gray-300 dark:border-gray-600"
                              />
                              <span class="text-gray-800 dark:text-gray-200">
                                {String.capitalize(payload)}
                              </span>
                            </label>
                          </div>
                        </div>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                            HTTP Methods
                          </span>
                          <div class="flex flex-wrap gap-x-2 gap-y-1 mt-1">
                            <label
                              :for={method <- @valid_methods}
                              class="flex items-center gap-1.5 cursor-pointer text-sm"
                            >
                              <input
                                type="checkbox"
                                checked={MapSet.member?(@selected_methods, method)}
                                phx-click="toggle_load_method"
                                phx-value-method={method}
                                class="rounded border-gray-300 dark:border-gray-600"
                              />
                              <span class="text-gray-800 dark:text-gray-200">
                                {String.upcase(method)}
                              </span>
                            </label>
                          </div>
                        </div>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <div class="flex items-center justify-between">
                            <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                              Warmup Rounds
                            </span>
                            <select
                              phx-change="change_load_warmup"
                              name="warmup"
                              aria-label="Warmup rounds"
                              class="text-sm rounded border-gray-300 dark:border-gray-600 dark:bg-gray-800 py-0.5 px-2"
                            >
                              <option
                                :for={w <- @warmup_options}
                                value={w}
                                selected={w == @selected_warmup}
                              >
                                {w}
                              </option>
                            </select>
                          </div>
                        </div>
                        <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
                          <div class="flex items-center justify-between">
                            <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
                              Multiplier
                            </span>
                            <input
                              type="number"
                              name="multiplier"
                              value={@selected_multiplier}
                              min="1"
                              max="100"
                              phx-change="change_load_multiplier"
                              class="text-sm rounded border-gray-300 dark:border-gray-600 dark:bg-gray-800 py-0.5 px-2 w-16 text-right"
                            />
                          </div>
                        </div>
                      </div>
                    </div>
                    <button
                      type="button"
                      id="trigger-load-button"
                      phx-click="trigger_load"
                      disabled={
                        not @runner_available? or @load_running? or
                          (MapSet.size(@selected_load_protocols) == 0 and
                             is_nil(@selected_load_preset)) or
                          MapSet.size(@selected_payloads) == 0 or
                          MapSet.size(@selected_methods) == 0
                      }
                      class={[
                        "mt-3 w-full h-[32px] text-sm rounded-md flex items-center justify-center",
                        if(
                          not @runner_available? or @load_running? or
                            (MapSet.size(@selected_load_protocols) == 0 and
                               is_nil(@selected_load_preset)) or
                            MapSet.size(@selected_payloads) == 0 or
                            MapSet.size(@selected_methods) == 0,
                          do:
                            "bg-gray-300 dark:bg-gray-700 text-gray-500 dark:text-gray-300 cursor-not-allowed",
                          else: "bg-green-700 text-white hover:bg-green-800"
                        )
                      ]}
                    >
                      <.icon name="hero-play" class="w-4 h-4 mr-1" />
                      <%= if @selected_load_preset do %>
                        Run Preset
                      <% else %>
                        {run_tests_label(
                          load_run_count(
                            @selected_load_protocols,
                            @selected_payloads,
                            load_axes_params(
                              @selected_load_doors,
                              @selected_load_profiles,
                              @selected_load_modes
                            )
                          )
                        )}
                      <% end %>
                    </button>
                  </div>
                </div>
              <% end %>
            </div>
          </:action>
        </.reactive_filter_panel>

        <%!-- History Table --%>
        <div :if={@active_tab != "config"} data-palette-section="Test Runs">
          <.reactive_expandable_table
            id="observatory-runs"
            rows={@streams.runs}
            row_id={fn run -> run.id end}
            row_label={&run_row_label/1}
            empty_message="No test runs found"
            expanded_ids={@expanded_ids}
            expand_event="toggle_expand"
            resizable={true}
          >
            <:col
              :let={run}
              label={
                case @active_tab do
                  "load" -> "Protocol"
                  "conformance" -> "Suite"
                  "download" -> "Protocol"
                  _ -> "Run"
                end
              }
              class="w-96"
            >
              <div class="flex items-center gap-2" data-no-expand>
                <input
                  type="checkbox"
                  checked={MapSet.member?(@selected_runs, run.id)}
                  phx-click="toggle_select"
                  phx-value-id={run.id}
                  aria-label={"Select #{run_row_label(run)}"}
                  class="rounded border-gray-300"
                />
                <% {run_label, run_note} = run_label(run, @active_tab) %>
                <span class="font-medium">{run_label}</span>
                <span :if={run_note} class="text-xs text-gray-500 dark:text-gray-300">{run_note}</span>
                <%= if @active_tab == "load" and run.payload do %>
                  <span class="text-xs text-gray-500 dark:text-gray-300">({run.payload})</span>
                <% end %>
                <%!-- Pipeline axes (047). A stream row: the classes are a
                     literal so they stay a template static. --%>
                <% axes = @active_tab == "load" && PipelineAxes.label(run) %>
                <span
                  :if={axes}
                  id={"run-axes-#{run.id}"}
                  class="px-1.5 py-0.5 text-xs rounded bg-indigo-50 text-indigo-700 dark:bg-indigo-900/40 dark:text-indigo-300 whitespace-nowrap"
                  title="Pipeline profile · door · mode"
                >
                  {axes}
                </span>
                <% schedule_name = run_schedule_name(run) %>
                <span
                  :if={schedule_name}
                  class="text-xs text-gray-500 dark:text-gray-300 italic truncate"
                  title={"Triggered by schedule #{schedule_name}"}
                >
                  {schedule_name}
                </span>
              </div>
            </:col>
            <:col :let={run} label="Target" class="w-32">
              <%= if name = run_target_name(run) do %>
                <span class="truncate" title={name}>{name}</span>
              <% else %>
                <span class="text-gray-600 dark:text-gray-300">—</span>
              <% end %>
            </:col>
            <:col :let={run} label="Status" class="w-28">
              <div>
                <.obs_status_badge status={run.status} />
                <%= if run.failure_summary do %>
                  <div
                    class="text-xs text-red-600 dark:text-red-400 mt-0.5 truncate"
                    title={run.failure_summary}
                  >
                    {run.failure_summary}
                  </div>
                <% end %>
              </div>
            </:col>
            <:col :let={run} label="Started" class="w-44">
              <span class="text-gray-500 dark:text-gray-300">
                {format_absolute_datetime(run.started_at || run.inserted_at, @timezone)}
              </span>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Min Res" class="w-24">
              <%= if ms = Map.get(run, :min_response_ms) do %>
                <span class="font-mono">{ms}</span>
                <span class="text-xs text-gray-500 dark:text-gray-300">ms</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Avg Res" class="w-24">
              <%= if ms = Map.get(run, :avg_response_ms) do %>
                <span class="font-mono">{ms}</span>
                <span class="text-xs text-gray-500 dark:text-gray-300">ms</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Max Res" class="w-24">
              <%= if ms = Map.get(run, :max_response_ms) do %>
                <span class="font-mono">{ms}</span>
                <span class="text-xs text-gray-500 dark:text-gray-300">ms</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Avg" class="w-28">
              <%= if tp = Map.get(run, :avg_throughput) do %>
                <span class="font-mono">{format_metric_value(tp, "req/s")}</span>
                <span class="text-xs text-gray-500 dark:text-gray-300">req/s</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Max" class="w-28">
              <%= if tp = Map.get(run, :max_throughput) do %>
                <span class="font-mono">{format_metric_value(tp, "req/s")}</span>
                <span class="text-xs text-gray-500 dark:text-gray-300">req/s</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Red/Req" class="w-24">
              <%= if reds = Map.get(run, :reductions_per_request) do %>
                <span
                  class="font-mono"
                  title={
                    "#{reds} reductions per request at Heavy load, " <>
                      if(run.reductions_settled?,
                        do: "including clean-up work",
                        else: "until the last response"
                      ) <> ". Lower is better."
                  }
                >
                  {format_reductions(reds)}
                </span>
                <span :if={reds >= 1000} class="text-xs text-gray-500 dark:text-gray-300">k</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "download"} label="Files" class="w-28">
              <%= if total = download_figure(run, ["summary", "total_files"]) do %>
                <span class="font-mono">{download_matching(run)}/{total}</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "download"} label="Bytes" class="w-24">
              <%= if bytes = download_figure(run, ["summary", "total_bytes"]) do %>
                <span class="font-mono" title={"#{bytes} bytes"}>{format_bytes(bytes)}</span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "download"} label="Overhead" class="w-28">
              <%= if pct = download_figure(run, ["performance", "overhead_pct"]) do %>
                <span
                  class="font-mono"
                  title={
                    "direct #{download_figure(run, ["performance", "direct_duration_ms"])}ms, " <>
                      "proxy #{download_figure(run, ["performance", "proxy_duration_ms"])}ms"
                  }
                >
                  {format_overhead(pct)}
                </span>
              <% else %>
                —
              <% end %>
            </:col>
            <:col :let={run} label="Dur" class="w-20">
              <%= if run.status == :running && run.started_at do %>
                <span
                  id={"run-timer-#{run.id}"}
                  phx-hook="PendingTimer"
                  data-requested-at={DateTime.to_iso8601(run.started_at)}
                  class="font-mono text-xs text-yellow-600 dark:text-yellow-400 italic"
                >
                  ~0s
                </span>
              <% else %>
                <span class="text-gray-500 dark:text-gray-300">
                  {format_duration(run.started_at, run.finished_at)}
                </span>
              <% end %>
            </:col>
            <:col :let={run} label="Pass Rate" class="w-44">
              <%= cond do %>
                <% run.type == :load -> %>
                  <% nominal = Map.get(run, :nominal_success_rate) %>
                  <% overload = Map.get(run, :overload_success_rate) %>
                  <%= cond do %>
                    <% is_nil(nominal) and is_nil(overload) -> %>
                      —
                    <% is_nil(overload) -> %>
                      <span class={
                        if nominal == 100.0,
                          do: "text-sky-700 dark:text-sky-300 font-medium",
                          else: "text-amber-700 dark:text-amber-400 font-medium"
                      }>
                        {if nominal == 100.0, do: "✓", else: "✗"} {nominal}%
                      </span>
                    <% is_nil(nominal) -> %>
                      <span class="text-gray-500 dark:text-gray-300 text-sm">{overload}% overload</span>
                    <% true -> %>
                      <span class={
                        if nominal == 100.0,
                          do: "text-sky-700 dark:text-sky-300 font-medium",
                          else: "text-amber-700 dark:text-amber-400 font-medium"
                      }>
                        {if nominal == 100.0, do: "✓", else: "✗"} {nominal}%
                      </span>
                      <span class={[
                        "text-xs",
                        if(overload >= 90.0,
                          do: "text-gray-500 dark:text-gray-300",
                          else: "text-amber-600 dark:text-amber-400"
                        )
                      ]}>
                        ({overload}% OL)
                      </span>
                  <% end %>
                <% run.type == :system && run.total_tests && run.total_tests > 0 -> %>
                  <% passed = run.passed_count || 0
                  failed = run.failed_count || 0
                  executed = passed + failed
                  all_ok = run.status not in [:failed, :error] and failed == 0 %>
                  <span class={
                    if all_ok,
                      do: "text-sky-700 dark:text-sky-300 font-medium",
                      else: "text-amber-700 dark:text-amber-400 font-medium"
                  }>
                    {if all_ok, do: "✓", else: "✗"}
                    {passed}/{executed}
                  </span>
                <% run.type == :conformance && run.total_tests && run.total_tests > 0 -> %>
                  <% passed = run.passed_count || 0
                  failed = run.failed_count || 0
                  executed = passed + failed
                  diff = conformance_diff(run) %>
                  <span class={
                    if failed == 0,
                      do: "text-sky-700 dark:text-sky-300 font-medium",
                      else: "text-amber-700 dark:text-amber-400 font-medium"
                  }>
                    {if failed == 0, do: "✓", else: "✗"}
                    {passed}/{executed}
                  </span>
                  <%= if diff do %>
                    <span class="text-xs ml-1 space-x-1">
                      <span :if={diff.new > 0} class="text-red-600 dark:text-red-400">
                        +{diff.new} new
                      </span>
                      <span :if={diff.fixed > 0} class="text-green-600 dark:text-green-400">
                        +{diff.fixed} fixed
                      </span>
                      <span
                        :if={diff.new == 0 and diff.fixed == 0}
                        class="text-gray-500 dark:text-gray-300"
                      >
                        unchanged
                      </span>
                    </span>
                  <% end %>
                <% true -> %>
                  —
              <% end %>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Scenarios" class="w-28">
              <span class="text-xs font-mono text-gray-600 dark:text-gray-300">
                {get_in(run.config || %{}, ["scenarios"]) || "—"}
              </span>
            </:col>
            <:col :let={run} :if={@active_tab == "load"} label="Mul" class="w-16">
              <% mult = get_in(run.config || %{}, ["multiplier"]) %>
              <%= if mult do %>
                <span class="text-xs font-mono">{mult}×</span>
              <% else %>
                <span class="text-gray-500 dark:text-gray-300 text-xs">—</span>
              <% end %>
            </:col>
            <:col :let={run} label="Branch" class="min-w-40">
              {run.git_branch}
            </:col>

            <:expanded :let={run}>
              <.expanded_run_details
                run={run}
                data={Map.get(@expanded_data, run.id, %{loading: true})}
                live_output={Map.get(@live_output, run.id)}
                load_test_tenant_id={@load_test_tenant_id}
                system_test_tenant_id={@system_test_tenant_id}
                timezone={@timezone}
                search_range={search_range(assigns)}
              />
            </:expanded>
          </.reactive_expandable_table>
        </div>

        <%!-- Pagination --%>
        <.reactive_pagination
          :if={@active_tab != "config" and @total_count > @per_page}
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

  attr :click, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :selected, :boolean, required: true
  attr :param, :string, required: true

  # ⚠️ `type="button"` is load-bearing, not decoration. A <button> with no
  # type is a SUBMIT button, and these pills are rendered inside the filter
  # panel's <:action> slot — which sits inside its <form>. Without it,
  # clicking a pill submits the filter form: the browser leaves the page,
  # the LiveView is replaced by a fresh mount, and the operator sees the
  # view "crash" with nothing in the server log to explain it.
  defp loading_pill(assigns) do
    ~H"""
    <button
      type="button"
      phx-click={@click}
      {%{("phx-value-" <> @param) => @value}}
      class={[
        "group relative px-3 py-1 text-xs rounded-full",
        if(@selected,
          do: "bg-blue-500 text-white",
          else:
            "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300 [&:not(.phx-click-loading)]:hover:bg-gray-200 [&:not(.phx-click-loading)]:dark:hover:bg-gray-600"
        )
      ]}
    >
      <span class="group-[.phx-click-loading]:opacity-30">{@label}</span>
      <span class="hidden group-[.phx-click-loading]:flex absolute inset-0 items-center justify-center">
        <span class="size-3 border-2 border-current border-t-transparent rounded-full animate-spin inline-block" />
      </span>
    </button>
    """
  end

  attr :axis, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :selected, :boolean, required: true

  # A single-select trend pill for one pipeline axis: `loading_pill/1` takes
  # one phx-value, and this needs two (the axis and its value).
  defp axis_pill(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="change_trend_axis"
      phx-value-axis={@axis}
      phx-value-option={@value}
      id={"trend-#{@axis}-#{if @value == "", do: "any", else: String.replace(@value, ":", "-")}"}
      class={[
        "px-3 py-1 text-xs rounded-full",
        if(@selected,
          do: "bg-blue-500 text-white",
          else:
            "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300 hover:bg-gray-200 dark:hover:bg-gray-600"
        )
      ]}
    >
      {@label}
    </button>
    """
  end

  defp collapsible_section(assigns) do
    ~H"""
    <div class="mb-6">
      <button
        type="button"
        phx-click={@toggle_event}
        aria-label={if(@collapsed, do: "Expand #{@title}", else: "Collapse #{@title}")}
        aria-expanded={to_string(!@collapsed)}
        data-palette-section="Actions"
        class="flex items-center gap-1.5 mb-3 text-left hover:bg-gray-50 dark:hover:bg-gray-800 rounded transition-colors p-1 -m-1"
      >
        <.icon
          name="hero-chevron-right"
          class={
            "w-4 h-4 text-gray-500 transition-transform duration-150 " <>
              if(@collapsed, do: "", else: "rotate-90")
          }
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
          <.details_field label="Run ID" value={to_string(@run.id)} monospace />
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
          <.exchange_filter_link
            run={@run}
            tenant_id={@system_test_tenant_id}
            timezone={@timezone}
            search_range={@search_range}
            header_name="x-test-run-id"
            tenant_name="System Test"
          />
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
          <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
            Test Results ({length(@data.test_results)} results)
          </h3>
          <div class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden">
            <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700 text-sm">
              <thead class="bg-gray-50 dark:bg-gray-900">
                <tr>
                  <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                    Test
                  </th>
                  <th class="px-3 py-1.5 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                    Status
                  </th>
                  <th class="px-3 py-1.5 text-right text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                    Duration
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
                <%= for result <- @data.test_results do %>
                  <tr>
                    <td class="px-3 py-1.5">
                      <%= if result.test_name do %>
                        <div class="text-xs font-medium text-gray-900 dark:text-gray-100">
                          {result.test_name}
                        </div>
                        <div class="font-mono text-xs text-gray-500 dark:text-gray-300">
                          {result.test_file}
                        </div>
                      <% else %>
                        <div class="font-mono text-xs">{result.test_file}</div>
                      <% end %>
                    </td>
                    <td class="px-3 py-1.5">
                      <.obs_status_badge status={result.status} />
                    </td>
                    <td class="px-3 py-1.5 text-right text-gray-500 dark:text-gray-300">
                      <%= if result.duration_us do %>
                        {FormatHelpers.format_duration_us(result.duration_us)}
                      <% end %>
                    </td>
                  </tr>
                  <%= if result.error_message do %>
                    <tr>
                      <td colspan="3" class="px-3 py-2 bg-red-50 dark:bg-red-900/10">
                        <details>
                          <summary class="text-xs font-medium text-red-600 dark:text-red-400 cursor-pointer">
                            Error details
                          </summary>
                          <pre
                            tabindex="0"
                            role="region"
                            aria-label="Error details"
                            class="mt-2 p-2 text-xs font-mono bg-red-100 dark:bg-red-900/20 rounded overflow-auto max-h-40 whitespace-pre-wrap text-red-800 dark:text-red-300"
                          >{result.error_message}</pre>
                          <%= if result.stacktrace do %>
                            <details class="mt-1">
                              <summary class="text-xs text-gray-500 dark:text-gray-300 cursor-pointer">
                                Stacktrace
                              </summary>
                              <pre
                                tabindex="0"
                                role="region"
                                aria-label="Stacktrace"
                                class="mt-1 p-2 text-xs font-mono bg-gray-100 dark:bg-gray-800 rounded overflow-auto max-h-32 whitespace-pre-wrap text-gray-600 dark:text-gray-300"
                              >{result.stacktrace}</pre>
                            </details>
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

      <.live_or_static_output run={@run} live_output={@live_output} />
    </div>
    """
  end

  defp expanded_run_details(%{run: %{type: :conformance}} = assigns) do
    assigns = assign(assigns, :diff, ConformanceComponents.diff(assigns.run))

    ~H"""
    <div class="space-y-4">
      <.details_grid>
        <.details_section title="Run Info">
          <.details_field label="Run ID" value={to_string(@run.id)} monospace />
          <.details_field label="Git SHA" value={@run.git_sha || "—"} monospace />
          <.details_field label="Branch" value={@run.git_branch || "—"} />
          <.details_field label="Trigger" value={to_string(@run.trigger)} />
          <.details_field
            label="Duration"
            value={format_duration(@run.started_at, @run.finished_at)}
          />
          <.details_field label="Suite" value={@run.protocol || "—"} monospace />
          <%= if @run.git_commit_message do %>
            <.details_field label="Commit" value={@run.git_commit_message} />
          <% end %>
        </.details_section>
        <.details_section title="Case Summary">
          <.details_field label="Total" value={to_string(@run.total_tests || 0)} />
          <.details_field label="Passed" value={to_string(@run.passed_count || 0)} />
          <.details_field label="Failed" value={to_string(@run.failed_count || 0)} />
          <%!-- NOT "Skipped": these cases ran and returned a verdict, the suite
                just does not grade them (MAY-level, informational, or not
                decidable from the response alone). See the run detail page. --%>
          <.details_field label="Unscored" value={to_string(@run.skipped_count || 0)} />
        </.details_section>
      </.details_grid>

      <.conformance_diff_block :if={@diff} id={"conformance-diff-#{@run.id}"} diff={@diff} />

      <%= if @data[:test_results] && @data.test_results != [] do %>
        <div class="mt-4">
          <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
            Cases ({length(@data.test_results)})
          </h3>
          <.conformance_case_table
            id={"conformance-cases-#{@run.id}"}
            results={@data.test_results}
          />
        </div>
      <% end %>

      <.live_or_static_output run={@run} live_output={@live_output} />
    </div>
    """
  end

  defp expanded_run_details(%{run: %{type: :download}} = assigns) do
    assigns = assign(assigns, :figures, DownloadComponents.figures(assigns.run))

    ~H"""
    <div class="space-y-4">
      <.details_grid>
        <.details_section title="Run Info">
          <.details_field label="Run ID" value={to_string(@run.id)} monospace />
          <.details_field label="Git SHA" value={@run.git_sha || "—"} monospace />
          <.details_field label="Branch" value={@run.git_branch || "—"} />
          <.details_field label="Trigger" value={to_string(@run.trigger)} />
          <.details_field
            label="Duration"
            value={format_duration(@run.started_at, @run.finished_at)}
          />
          <.details_field label="Protocol" value={@run.protocol || "—"} monospace />
        </.details_section>
        <.details_section title="Comparison">
          <.details_field label="Artifacts compared" value={to_string(@run.total_tests || 0)} />
          <.details_field label="Matching" value={to_string(@run.passed_count || 0)} />
          <.details_field label="Differing" value={to_string(@run.failed_count || 0)} />
          <.details_field
            label="Bytes"
            value={format_bytes(download_figure(@run, ["summary", "total_bytes"]))}
          />
          <.details_field
            label="Direct"
            value={format_download_ms(download_figure(@run, ["performance", "direct_duration_ms"]))}
          />
          <.details_field
            label="Through the proxy"
            value={format_download_ms(download_figure(@run, ["performance", "proxy_duration_ms"]))}
          />
          <.details_field
            label="Proxy overhead"
            value={format_overhead(download_figure(@run, ["performance", "overhead_pct"]))}
          />
        </.details_section>
      </.details_grid>

      <%= if @data[:test_results] && @data.test_results != [] do %>
        <div class="mt-4">
          <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
            Differing artifacts ({length(@data.test_results)})
          </h4>
          <.download_failure_table
            id={"download-failures-#{@run.id}"}
            results={@data.test_results}
          />
        </div>
      <% end %>

      <.live_or_static_output run={@run} live_output={@live_output} />
    </div>
    """
  end

  defp expanded_run_details(%{run: %{type: :load}} = assigns) do
    assigns = assign(assigns, :summary, load_metric_summary(assigns.data[:metrics] || []))

    ~H"""
    <div class="space-y-4">
      <.details_grid>
        <.details_section title="Run Info">
          <.details_field label="Run ID" value={to_string(@run.id)} monospace />
          <.details_field label="Protocol" value={@run.protocol || "—"} />
          <.details_field label="Payload" value={@run.payload || "small"} />
          <.details_field label="Git SHA" value={@run.git_sha || "—"} monospace />
          <.details_field label="Branch" value={@run.git_branch || "—"} />
          <.details_field label="Trigger" value={to_string(@run.trigger)} />
          <.details_field
            label="Duration"
            value={format_duration(@run.started_at, @run.finished_at)}
          />
          <.exchange_filter_link
            run={@run}
            tenant_id={@load_test_tenant_id}
            timezone={@timezone}
            search_range={@search_range}
            header_name="x-load-test-run-id"
            tenant_name="Load Test"
          />
        </.details_section>
        <.details_section title="Configuration">
          <.details_field label="Warmup" value={config_value(@run, "warmup", "1")} />
          <.details_field label="Scenarios" value={config_value(@run, "scenarios", "1,2,3,4")} />
          <.details_field
            label="Multiplier"
            value={config_value(@run, "multiplier", "1") <> "x"}
          />
          <.details_field
            :if={config_value(@run, "methods", ["get"]) not in [nil, ["get"]]}
            label="Methods"
            value={
              @run
              |> config_value("methods", ["get"])
              |> List.wrap()
              |> Enum.map_join(", ", &String.upcase/1)
            }
          />
          <.details_field label="Status" value={to_string(@run.status)} />
        </.details_section>
      </.details_grid>

      <%!-- Key Metrics Summary Cards --%>
      <%= if @summary != %{} do %>
        <div class="grid grid-cols-2 sm:grid-cols-4 gap-3">
          <%= if @summary[:throughput] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 dark:text-gray-300 mb-1">Avg Throughput</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.throughput, "req/s")}
              </div>
              <div class="text-xs text-gray-500 dark:text-gray-300">req/s</div>
            </div>
          <% end %>
          <%= if @summary[:max_throughput] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 dark:text-gray-300 mb-1">Max Throughput</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.max_throughput, "req/s")}
              </div>
              <div class="text-xs text-gray-500 dark:text-gray-300">req/s (peak)</div>
            </div>
          <% end %>
          <%= if @summary[:p95_response_time] do %>
            <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
              <div class="text-xs text-gray-500 dark:text-gray-300 mb-1">P95 Response Time</div>
              <div class="text-lg font-bold font-mono">
                {format_metric_value(@summary.p95_response_time, "ms")}
              </div>
              <div class="text-xs text-gray-500 dark:text-gray-300">ms</div>
            </div>
          <% end %>
          <%= if @summary[:success_rate] do %>
            <div class={[
              "rounded-lg p-3 border",
              if(@summary.success_rate >= 99.0,
                do: "bg-sky-50 dark:bg-sky-900/10 border-sky-200 dark:border-sky-800",
                else: "bg-amber-50 dark:bg-amber-900/10 border-amber-200 dark:border-amber-800"
              )
            ]}>
              <div class="text-xs text-gray-500 dark:text-gray-300 mb-1">Success Rate</div>
              <div class={[
                "text-lg font-bold font-mono",
                if(@summary.success_rate >= 99.0,
                  do: "text-sky-700 dark:text-sky-300",
                  else: "text-amber-700 dark:text-amber-400"
                )
              ]}>
                {Float.round(@summary.success_rate, 1)}%
              </div>
              <div class="text-xs text-gray-500 dark:text-gray-300">avg across scenarios</div>
            </div>
          <% end %>
        </div>
        <%= if @summary[:proxy_overhead_pct] do %>
          <div class="text-sm text-gray-500 dark:text-gray-300">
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
            <% summary = scenario_summary(scenario_metrics) %>
            <.details_collapsible
              title={scenario_name(scenario_number)}
              id={"scenario-#{@run.id}-#{scenario_number}"}
              expanded={scenario_number == 1}
            >
              <:subtitle>
                <span class="flex items-center gap-3 text-xs font-normal text-gray-500 dark:text-gray-300">
                  <%= if summary.throughput do %>
                    <span class="font-mono">
                      {format_metric_value(summary.throughput, "req/s")}
                      <span class="text-gray-500 dark:text-gray-300">req/s</span>
                    </span>
                  <% end %>
                  <%= if summary.error_rate do %>
                    <span class={[
                      "font-mono",
                      if(summary.error_rate > 0, do: "text-red-400", else: "text-green-400")
                    ]}>
                      {Float.round(summary.error_rate, 2)}%
                      <span class="text-gray-500 dark:text-gray-300">errors</span>
                    </span>
                  <% end %>
                </span>
              </:subtitle>
              <div class="overflow-x-auto">
                <table class="w-full text-sm">
                  <thead>
                    <tr class="border-b border-gray-200 dark:border-gray-700">
                      <th class="text-left py-1 pr-4 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                        Metric
                      </th>
                      <th class="text-right py-1 px-4 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                        Direct
                      </th>
                      <th class="text-right py-1 px-4 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                        Proxy
                      </th>
                      <th class="text-right py-1 pl-4 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                        Overhead
                      </th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-gray-100 dark:divide-gray-800">
                    <%= for {label, proxy_val, direct_val, unit} <- table.rows do %>
                      <tr>
                        <td class="py-1 pr-4 text-gray-500 dark:text-gray-300">{label}</td>
                        <td class="py-1 px-4 text-right font-mono">
                          <%= if direct_val do %>
                            {format_metric_value(direct_val, unit)}
                            <span class="text-gray-500 dark:text-gray-300 text-xs">{unit}</span>
                          <% else %>
                            <span class="text-gray-500 dark:text-gray-300">—</span>
                          <% end %>
                        </td>
                        <td class="py-1 px-4 text-right font-mono">
                          <%= if proxy_val do %>
                            {format_metric_value(proxy_val, unit)}
                            <span class="text-gray-500 dark:text-gray-300 text-xs">{unit}</span>
                          <% else %>
                            <span class="text-gray-500 dark:text-gray-300">—</span>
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
              <div class="mt-2 flex flex-wrap gap-4 text-xs text-gray-500 dark:text-gray-300">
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

      <%!-- Server Telemetry --%>
      <%= if @data[:server_metrics] do %>
        <.details_collapsible
          title="Server Telemetry"
          id={"server-telemetry-#{@run.id}"}
        >
          <.server_telemetry_section metrics={@data.server_metrics} run_id={@run.id} />
        </.details_collapsible>
      <% end %>

      <.live_or_static_output run={@run} live_output={@live_output} />
    </div>
    """
  end

  defp live_or_static_output(%{live_output: live_output} = assigns) when is_binary(live_output) do
    ~H"""
    <div class="border border-blue-200 dark:border-blue-800 rounded">
      <div class="flex items-center gap-2 p-2 bg-blue-50 dark:bg-blue-900/20">
        <span class="relative flex h-2 w-2">
          <span class="animate-ping absolute h-full w-full rounded-full bg-blue-400 opacity-75" />
          <span class="relative rounded-full h-2 w-2 bg-blue-500" />
        </span>
        <span class="text-xs font-medium text-blue-700 dark:text-blue-300">Live Output</span>
      </div>
      <pre
        id={"live-output-#{@run.id}"}
        phx-hook="LiveOutput"
        phx-update="ignore"
        data-run-id={@run.id}
        tabindex="0"
        role="region"
        aria-label="Live output"
        class="text-xs overflow-auto max-h-96 whitespace-pre-wrap p-3 bg-gray-900 text-green-400 font-mono"
      >{@live_output}</pre>
    </div>
    """
  end

  defp live_or_static_output(%{run: %{raw_output: raw_output}} = assigns)
       when is_binary(raw_output) do
    ~H"""
    <.details_collapsible title="Raw Output" id={"raw-output-#{@run.id}"}>
      <pre
        tabindex="0"
        role="region"
        aria-label="Raw output"
        class="text-xs overflow-auto max-h-60 whitespace-pre-wrap"
      >{@run.raw_output}</pre>
    </.details_collapsible>
    """
  end

  defp live_or_static_output(assigns) do
    ~H"""
    """
  end

  defp server_telemetry_section(assigns) do
    pool = assigns.metrics["pool"] || %{}
    timing = assigns.metrics["timing"] || %{}
    db = assigns.metrics["db"] || %{}
    assigns = assign(assigns, pool: pool, timing: timing, db: db)

    ~H"""
    <div class="space-y-4">
      <%!-- Pool Lifecycle & HTTP/2 Flow Control --%>
      <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
        <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
          <h3 class="text-xs font-semibold text-gray-500 dark:text-gray-300 uppercase mb-2">
            Pool Lifecycle
          </h3>
          <dl class="text-xs space-y-1">
            <.telemetry_stat label="Connections created" value={@pool["http2_connections_created"]} />
            <.telemetry_stat
              label="Connections exhausted"
              value={@pool["http2_connections_exhausted"]}
            />
            <.telemetry_stat label="Pool cleanups" value={@pool["http2_pool_cleanups"]} />
            <.telemetry_stat label="Sparse indices" value={@pool["http2_pool_sparse_indices"]} />
            <.telemetry_stat label="GoAway received" value={@pool["http2_goaway_count"]} />
            <.telemetry_stat label="Idle timeouts" value={@pool["idle_timeout_count"]} />
            <.telemetry_stat label="Connections closed" value={@pool["connection_closed_count"]} />
          </dl>
        </div>

        <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
          <h3 class="text-xs font-semibold text-gray-500 dark:text-gray-300 uppercase mb-2">
            HTTP/2 Flow Control
          </h3>
          <dl class="text-xs space-y-1">
            <.telemetry_stat
              label="Fallback found"
              value={@pool["http2_pool_fallback_found"]}
            />
            <.telemetry_stat
              label="Fallback all full"
              value={@pool["http2_pool_fallback_all_full"]}
              warn_above={0}
            />
            <.telemetry_stat
              label="Stream contention"
              value={@pool["http2_stream_contention"]}
            />
            <.telemetry_stat label="Queue wait success" value={@pool["http2_queue_wait_success"]} />
            <.telemetry_stat
              label="Queue wait timeout"
              value={@pool["http2_queue_wait_timeout"]}
              warn_above={0}
            />
            <.telemetry_stat
              label="Mailbox full"
              value={@pool["http2_mailbox_full_count"]}
              warn_above={0}
            />
            <.telemetry_stat
              label="Immediate retry success"
              value={@pool["http2_immediate_retry_success"]}
            />
          </dl>
          <%= if @pool["http2_fallback_reasons"] && @pool["http2_fallback_reasons"] != %{} do %>
            <div class="mt-2 pt-2 border-t border-gray-200 dark:border-gray-700">
              <span class="text-xs text-gray-500 dark:text-gray-300">Fallback reasons:</span>
              <dl class="text-xs space-y-0.5 mt-1">
                <%= for {reason, count} <- @pool["http2_fallback_reasons"] do %>
                  <.telemetry_stat label={reason} value={count} />
                <% end %>
              </dl>
            </div>
          <% end %>
        </div>
      </div>

      <%!-- Per-Protocol Overhead Comparison --%>
      <% h1_timing = @timing["total_request_h1"]
      h2_timing = @timing["total_request_h2"]
      h1_outbound = @timing["request_http1"]
      h2_outbound = @timing["request_http2"] %>
      <%= if h1_timing || h2_timing do %>
        <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
          <div class="bg-blue-50 dark:bg-blue-900/20 rounded-lg p-3 border border-blue-200 dark:border-blue-800">
            <h3 class="text-xs font-semibold text-blue-700 dark:text-blue-300 uppercase mb-2">
              HTTP/1.1 Overhead
            </h3>
            <%= if h1_timing do %>
              <dl class="text-xs space-y-1">
                <.telemetry_stat label="Requests" value={h1_timing["count"]} />
                <div class="flex justify-between">
                  <dt class="text-gray-500 dark:text-gray-300">Total Avg</dt>
                  <dd class="font-mono text-gray-700 dark:text-gray-300">
                    {format_us_value(h1_timing["avg"])}
                  </dd>
                </div>
                <div class="flex justify-between">
                  <dt class="text-gray-500 dark:text-gray-300">Total P95</dt>
                  <dd class="font-mono text-gray-700 dark:text-gray-300">
                    {format_us_value(h1_timing["p95"])}
                  </dd>
                </div>
                <%= if h1_outbound do %>
                  <div class="flex justify-between pt-1 border-t border-blue-200 dark:border-blue-700">
                    <dt class="text-blue-600 dark:text-blue-400 font-medium">Overhead Avg</dt>
                    <dd class="font-mono font-semibold text-blue-800 dark:text-blue-200">
                      {format_us_value(safe_subtract(h1_timing["avg"], h1_outbound["avg"]))}
                    </dd>
                  </div>
                  <div class="flex justify-between">
                    <dt class="text-blue-600 dark:text-blue-400 font-medium">Overhead P95</dt>
                    <dd class="font-mono font-semibold text-blue-800 dark:text-blue-200">
                      {format_us_value(safe_subtract(h1_timing["p95"], h1_outbound["p95"]))}
                    </dd>
                  </div>
                <% end %>
              </dl>
            <% else %>
              <p class="text-xs text-gray-500 dark:text-gray-300">No HTTP/1.1 data</p>
            <% end %>
          </div>

          <div class="bg-green-50 dark:bg-green-900/20 rounded-lg p-3 border border-green-200 dark:border-green-800">
            <h3 class="text-xs font-semibold text-green-700 dark:text-green-300 uppercase mb-2">
              HTTP/2 Overhead
            </h3>
            <%= if h2_timing do %>
              <dl class="text-xs space-y-1">
                <.telemetry_stat label="Requests" value={h2_timing["count"]} />
                <div class="flex justify-between">
                  <dt class="text-gray-500 dark:text-gray-300">Total Avg</dt>
                  <dd class="font-mono text-gray-700 dark:text-gray-300">
                    {format_us_value(h2_timing["avg"])}
                  </dd>
                </div>
                <div class="flex justify-between">
                  <dt class="text-gray-500 dark:text-gray-300">Total P95</dt>
                  <dd class="font-mono text-gray-700 dark:text-gray-300">
                    {format_us_value(h2_timing["p95"])}
                  </dd>
                </div>
                <%= if h2_outbound do %>
                  <div class="flex justify-between pt-1 border-t border-green-200 dark:border-green-700">
                    <dt class="text-green-600 dark:text-green-400 font-medium">Overhead Avg</dt>
                    <dd class="font-mono font-semibold text-green-800 dark:text-green-200">
                      {format_us_value(safe_subtract(h2_timing["avg"], h2_outbound["avg"]))}
                    </dd>
                  </div>
                  <div class="flex justify-between">
                    <dt class="text-green-600 dark:text-green-400 font-medium">Overhead P95</dt>
                    <dd class="font-mono font-semibold text-green-800 dark:text-green-200">
                      {format_us_value(safe_subtract(h2_timing["p95"], h2_outbound["p95"]))}
                    </dd>
                  </div>
                <% end %>
              </dl>
            <% else %>
              <p class="text-xs text-gray-500 dark:text-gray-300">No HTTP/2 data</p>
            <% end %>
          </div>
        </div>
      <% end %>

      <%!-- Server-Side Timing --%>
      <% timing_rows = build_timing_rows(@timing) %>
      <%= if timing_rows != [] do %>
        <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
          <h3 class="text-xs font-semibold text-gray-500 dark:text-gray-300 uppercase mb-2">
            Server-Side Timing
          </h3>
          <div class="overflow-x-auto">
            <table class="w-full text-xs">
              <thead>
                <tr class="border-b border-gray-200 dark:border-gray-700">
                  <th class="text-left py-1 pr-3 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                    Metric
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Count
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Avg
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    P50
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    P95
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    P99
                  </th>
                  <th class="text-right py-1 pl-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Max
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-gray-100 dark:divide-gray-800">
                <%= for {label, stats} <- timing_rows do %>
                  <tr>
                    <td class="py-1 pr-3 text-gray-500 dark:text-gray-300">{label}</td>
                    <td class="py-1 px-2 text-right font-mono">{stats["count"]}</td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["avg"])}
                    </td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["p50"])}
                    </td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["p95"])}
                    </td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["p99"])}
                    </td>
                    <td class="py-1 pl-2 text-right font-mono">
                      {format_us_value(stats["max"])}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
        </div>
      <% end %>

      <%!-- Database Queue Times --%>
      <% db_rows = build_timing_rows(@db)
      db_counters = db_counter_rows(@db)
      pool_queue = db_gauge(@db["traffic_pool_queue"]) %>
      <%= if db_rows != [] or db_counters != [] or not is_nil(pool_queue) do %>
        <div class="bg-gray-50 dark:bg-gray-900/50 rounded-lg p-3 border border-gray-200 dark:border-gray-700">
          <h3 class="text-xs font-semibold text-gray-500 dark:text-gray-300 uppercase mb-2">
            Database
          </h3>
          <div class={["overflow-x-auto", db_rows == [] && "hidden"]}>
            <table class="w-full text-xs">
              <thead>
                <tr class="border-b border-gray-200 dark:border-gray-700">
                  <th class="text-left py-1 pr-3 text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                    Metric
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Count
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Avg
                  </th>
                  <th class="text-right py-1 px-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    P95
                  </th>
                  <th class="text-right py-1 pl-2 text-xs font-medium text-gray-500 dark:text-gray-300">
                    Max
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-gray-100 dark:divide-gray-800">
                <%= for {label, stats} <- db_rows do %>
                  <tr>
                    <td class="py-1 pr-3 text-gray-500 dark:text-gray-300">{label}</td>
                    <td class="py-1 px-2 text-right font-mono">{stats["count"]}</td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["avg"])}
                    </td>
                    <td class="py-1 px-2 text-right font-mono">
                      {format_us_value(stats["p95"])}
                    </td>
                    <td class="py-1 pl-2 text-right font-mono">
                      {format_us_value(stats["max"])}
                    </td>
                  </tr>
                <% end %>
              </tbody>
            </table>
          </div>
          <dl class="text-xs space-y-1 mt-2">
            <%= for {label, value} <- db_counters do %>
              <.telemetry_stat label={label} value={value} warn_above={0} />
            <% end %>
            <%= if pool_queue do %>
              <div class="flex justify-between">
                <dt class="text-gray-500 dark:text-gray-300">Traffic pool queue (min/avg/max)</dt>
                <dd class="font-mono text-gray-700 dark:text-gray-300">{pool_queue}</dd>
              </div>
            <% end %>
          </dl>
        </div>
      <% end %>
    </div>
    """
  end

  defp telemetry_stat(assigns) do
    assigns = assign_new(assigns, :warn_above, fn -> nil end)

    ~H"""
    <div class="flex justify-between">
      <dt class="text-gray-500 dark:text-gray-300">{@label}</dt>
      <dd class={[
        "font-mono",
        if(@warn_above && is_number(@value) && @value > @warn_above,
          do: "text-amber-600 dark:text-amber-400 font-semibold",
          else: "text-gray-700 dark:text-gray-300"
        )
      ]}>
        {format_counter(@value)}
      </dd>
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
    # For response time/ms: higher proxy = worse (positive overhead is bad)
    # For rates (%): skip overhead
    assigns =
      cond do
        unit in ["%", "errors"] ->
          assign(assigns, :overhead, nil)

        direct == 0 or direct == 0.0 ->
          assign(assigns, :overhead, nil)

        unit in ["req/s", "MB/s", "MB"] ->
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
          do: "text-amber-600 dark:text-amber-400",
          else: if(@overhead < -5, do: "text-sky-600 dark:text-sky-400", else: "text-gray-400")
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
    do: "bg-sky-100 text-sky-800 dark:bg-sky-900/30 dark:text-sky-300"

  defp status_class(:pass),
    do: "bg-sky-100 text-sky-800 dark:bg-sky-900/30 dark:text-sky-300"

  defp status_class(:failed),
    do: "bg-amber-100 text-amber-800 dark:bg-amber-900/30 dark:text-amber-400"

  defp status_class(:fail),
    do: "bg-amber-100 text-amber-800 dark:bg-amber-900/30 dark:text-amber-400"

  defp status_class(:running),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"

  defp status_class(:pending), do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"
  defp status_class(:skip), do: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"

  defp status_class(:error),
    do: "bg-orange-100 text-orange-800 dark:bg-orange-900/30 dark:text-orange-400"

  # Deliberately neutral, not red: a cancelled run did not fail, somebody
  # stopped it.
  defp status_class(:cancelled),
    do: "bg-gray-200 text-gray-700 dark:bg-gray-600 dark:text-gray-200"

  defp status_class(_), do: "bg-gray-100 text-gray-600"

  # Config tab components

  attr :runner_available?, :boolean, required: true
  attr :runner_manifest, :any, required: true
  attr :targets, :list, required: true
  attr :schedules, :list, required: true

  defp config_tab(assigns) do
    ~H"""
    <div class="space-y-6" data-palette-section="Configuration">
      <.runner_status_card runner_available?={@runner_available?} runner_manifest={@runner_manifest} />
      <.targets_section targets={@targets} />
      <.schedules_section schedules={@schedules} />
    </div>
    """
  end

  attr :runner_available?, :boolean, required: true
  attr :runner_manifest, :any, required: true

  defp runner_status_card(assigns) do
    ~H"""
    <div
      id="runner-status-card"
      class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 p-4"
    >
      <h2 class="text-sm font-semibold text-gray-900 dark:text-white mb-2">Test Runner</h2>
      <%= if @runner_available? do %>
        <div class="flex items-center gap-2 text-sm">
          <span class="inline-block h-2 w-2 rounded-full bg-sky-500" />
          <span class="text-gray-700 dark:text-gray-300">Runner available</span>
        </div>
        <%= if @runner_manifest do %>
          <dl class="mt-3 grid grid-cols-2 sm:grid-cols-4 gap-3 text-sm">
            <div>
              <dt class="text-xs text-gray-500 dark:text-gray-300">Git SHA</dt>
              <dd class="font-mono text-gray-700 dark:text-gray-300">
                {String.slice(@runner_manifest["git_sha"] || "—", 0, 7)}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 dark:text-gray-300">Branch</dt>
              <dd class="text-gray-700 dark:text-gray-300">
                {@runner_manifest["git_branch"] || "—"}
              </dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 dark:text-gray-300">Built At</dt>
              <dd class="text-gray-700 dark:text-gray-300">{@runner_manifest["built_at"] || "—"}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500 dark:text-gray-300">Mix Env</dt>
              <dd class="font-mono text-gray-700 dark:text-gray-300">
                {@runner_manifest["mix_env"] || "—"}
              </dd>
            </div>
          </dl>
        <% else %>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            Dev checkout — running tests from the source tree (no bundled runner manifest).
          </p>
        <% end %>
      <% else %>
        <div class="flex items-center gap-2 text-sm">
          <span class="inline-block h-2 w-2 rounded-full bg-amber-500" />
          <span class="text-amber-700 dark:text-amber-400">
            Runner not available — tests cannot execute on this deployment.
          </span>
        </div>
      <% end %>
    </div>
    """
  end

  defp runner_unavailable_banner(assigns) do
    ~H"""
    <.callout kind={:warning} size={:sm} class="mb-2">
      Runner not available — tests cannot execute on this deployment.
    </.callout>
    """
  end

  attr :targets, :list, required: true

  defp targets_section(assigns) do
    ~H"""
    <div
      id="observatory-targets"
      class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 overflow-hidden"
    >
      <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700 flex items-center justify-between">
        <h2 class="font-medium text-gray-900 dark:text-white">Targets</h2>
        <button
          type="button"
          id="new-target-button"
          phx-click="new_target"
          class="h-[30px] px-3 text-sm rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center"
        >
          <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add Target
        </button>
      </div>
      <%= if @targets == [] do %>
        <p class="px-4 py-6 text-sm text-gray-500 dark:text-gray-300">No targets configured.</p>
      <% else %>
        <table id="targets-table" class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-50 dark:bg-gray-900">
            <tr>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Name
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Proxy
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Phoenix
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Keys
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Telemetry Node
              </th>
              <th class="px-4 py-2 text-right text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                <span class="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
            <tr
              :for={target <- @targets}
              id={"target-row-#{target.id}"}
              class={[not target.enabled && "opacity-50"]}
            >
              <td class="px-4 py-2 text-sm">
                <div class="flex items-center gap-2">
                  <span class="font-medium text-gray-900 dark:text-gray-100">{target.name}</span>
                  <span
                    :if={target.is_local}
                    class="inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-medium bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-300"
                  >
                    local
                  </span>
                  <span
                    :if={not target.enabled}
                    class="inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-medium bg-gray-100 text-gray-500 dark:bg-gray-700 dark:text-gray-300"
                  >
                    disabled
                  </span>
                </div>
              </td>
              <td class="px-4 py-2 text-sm font-mono text-gray-600 dark:text-gray-300">
                {target.proxy_host}:{target.proxy_port}
              </td>
              <td class="px-4 py-2 text-sm font-mono text-gray-600 dark:text-gray-300">
                {target.phoenix_scheme}://{target.phoenix_host}:{target.phoenix_port}
              </td>
              <td class="px-4 py-2 text-sm">
                <div class="flex items-center gap-1">
                  <.key_indicator label="sys" set?={is_binary(target.encrypted_system_api_key)} />
                  <.key_indicator
                    label="sys2"
                    set?={is_binary(target.encrypted_system_api_key_2)}
                  />
                  <.key_indicator label="load" set?={is_binary(target.encrypted_load_api_key)} />
                </div>
              </td>
              <td class="px-4 py-2 text-sm font-mono text-gray-600 dark:text-gray-300">
                {target.telemetry_node || "—"}
              </td>
              <td class="px-4 py-2 text-right">
                <div class="flex items-center justify-end gap-2">
                  <button
                    type="button"
                    id={"edit-target-#{target.id}"}
                    phx-click="edit_target"
                    phx-value-id={target.id}
                    title="Edit target"
                    class="text-gray-400 hover:text-blue-600 dark:hover:text-blue-400"
                  >
                    <.icon name="hero-pencil-square" class="w-4 h-4" />
                  </button>
                  <button
                    type="button"
                    id={"delete-target-#{target.id}"}
                    phx-click="delete_target"
                    phx-value-id={target.id}
                    disabled={target.is_local}
                    data-confirm={if(!target.is_local, do: "Delete target \"#{target.name}\"?")}
                    title={
                      if(target.is_local,
                        do: "The local target cannot be deleted",
                        else: "Delete target"
                      )
                    }
                    class={[
                      if(target.is_local,
                        do: "text-gray-300 dark:text-gray-600 cursor-not-allowed",
                        else: "text-gray-400 hover:text-red-600 dark:hover:text-red-400"
                      )
                    ]}
                  >
                    <.icon name="hero-trash" class="w-4 h-4" />
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      <% end %>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :set?, :boolean, required: true

  defp key_indicator(assigns) do
    ~H"""
    <span
      title={if(@set?, do: "#{@label} API key set", else: "#{@label} API key not set")}
      class={[
        "inline-flex items-center px-1.5 py-0.5 rounded text-[10px] font-medium",
        if(@set?,
          do: "bg-sky-100 text-sky-800 dark:bg-sky-900/30 dark:text-sky-300",
          else: "bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"
        )
      ]}
    >
      {@label} {if @set?, do: "✓", else: "—"}
    </span>
    """
  end

  attr :schedules, :list, required: true

  defp schedules_section(assigns) do
    ~H"""
    <div
      id="observatory-schedules"
      class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 overflow-hidden"
    >
      <div class="px-4 py-3 border-b border-gray-200 dark:border-gray-700 flex items-center justify-between">
        <h2 class="font-medium text-gray-900 dark:text-white">Schedules</h2>
        <button
          type="button"
          id="new-schedule-button"
          phx-click="new_schedule"
          class="h-[30px] px-3 text-sm rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500 flex items-center"
        >
          <.icon name="hero-plus" class="w-4 h-4 mr-1" /> Add Schedule
        </button>
      </div>
      <%= if @schedules == [] do %>
        <p class="px-4 py-6 text-sm text-gray-500 dark:text-gray-300">
          No schedules configured. Schedules run system or load tests on a cron cadence.
        </p>
      <% else %>
        <table id="schedules-table" class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-50 dark:bg-gray-900">
            <tr>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Name
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Cron
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Type
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Target
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Enabled
              </th>
              <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                Last Run
              </th>
              <th class="px-4 py-2 text-right text-xs font-medium text-gray-500 dark:text-gray-300 uppercase">
                <span class="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody class="divide-y divide-gray-200 dark:divide-gray-700">
            <tr
              :for={schedule <- @schedules}
              id={"schedule-row-#{schedule.id}"}
              class={[not schedule.enabled && "opacity-50"]}
            >
              <td class="px-4 py-2 text-sm font-medium text-gray-900 dark:text-gray-100">
                {schedule.name}
              </td>
              <td class="px-4 py-2 text-sm">
                <code class="text-xs font-mono bg-gray-100 dark:bg-gray-900 px-1.5 py-0.5 rounded text-gray-700 dark:text-gray-300">
                  {schedule.cron_schedule}
                </code>
              </td>
              <td class="px-4 py-2 text-sm">
                <.schedule_type_badge type={schedule.test_type} />
                <div
                  :if={schedule_options_summary(schedule)}
                  id={"schedule-options-#{schedule.id}"}
                  class="mt-0.5 text-xs text-gray-500 dark:text-gray-300"
                >
                  {schedule_options_summary(schedule)}
                </div>
              </td>
              <td class="px-4 py-2 text-sm text-gray-600 dark:text-gray-300">
                {schedule_target_name(schedule)}
              </td>
              <td class="px-4 py-2">
                <button
                  type="button"
                  id={"toggle-schedule-#{schedule.id}"}
                  phx-click="toggle_schedule"
                  phx-value-id={schedule.id}
                  title={if(schedule.enabled, do: "Disable schedule", else: "Enable schedule")}
                  class={[
                    "relative inline-flex h-5 w-9 items-center rounded-full transition-colors",
                    if(schedule.enabled, do: "bg-blue-500", else: "bg-gray-300 dark:bg-gray-600")
                  ]}
                >
                  <span class={[
                    "inline-block h-3.5 w-3.5 transform rounded-full bg-white transition-transform",
                    if(schedule.enabled, do: "translate-x-4.5", else: "translate-x-0.5")
                  ]} />
                </button>
              </td>
              <td class="px-4 py-2 text-sm text-gray-500">
                <span title={schedule.last_run_at && DateTime.to_iso8601(schedule.last_run_at)}>
                  {format_relative_time(schedule.last_run_at)}
                </span>
                <.link
                  :if={schedule.last_run_id}
                  navigate={~p"/observatory/runs/#{schedule.last_run_id}"}
                  class="ml-1 text-xs text-blue-600 dark:text-blue-400 hover:underline"
                >
                  view
                </.link>
              </td>
              <td class="px-4 py-2 text-right">
                <div class="flex items-center justify-end gap-2">
                  <button
                    type="button"
                    id={"edit-schedule-#{schedule.id}"}
                    phx-click="edit_schedule"
                    phx-value-id={schedule.id}
                    title="Edit schedule"
                    class="text-gray-400 hover:text-blue-600 dark:hover:text-blue-400"
                  >
                    <.icon name="hero-pencil-square" class="w-4 h-4" />
                  </button>
                  <button
                    type="button"
                    id={"delete-schedule-#{schedule.id}"}
                    phx-click="delete_schedule"
                    phx-value-id={schedule.id}
                    data-confirm={"Delete schedule \"#{schedule.name}\"?"}
                    title="Delete schedule"
                    class="text-gray-400 hover:text-red-600 dark:hover:text-red-400"
                  >
                    <.icon name="hero-trash" class="w-4 h-4" />
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      <% end %>
    </div>
    """
  end

  attr :type, :atom, required: true

  defp schedule_type_badge(assigns) do
    ~H"""
    <span class={[
      "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium",
      case @type do
        :load -> "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"
        :conformance -> "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-300"
        :download -> "bg-sky-100 text-sky-800 dark:bg-sky-900/30 dark:text-sky-300"
        _ -> "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-300"
      end
    ]}>
      {@type}
    </span>
    """
  end

  # Target picker used inside the trigger selector dropdowns. Rendered as a
  # phx-click list (not a <select> with phx-change): the trigger selectors
  # live in the filter panel's <:action> slot, which renders inside the
  # panel's <.form> when expanded — a nested <form> there is dropped by
  # HTML5 parsing — and outside any form when the panel is collapsed, where
  # LiveView refuses phx-change on form-less inputs. phx-click buttons work
  # reliably in both placements.
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :event, :string, required: true
  attr :active_targets, :list, required: true
  attr :selected_id, :string, default: nil

  defp target_picker(assigns) do
    ~H"""
    <div class="mb-2">
      <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
        Target
      </span>
      <div
        id={@id}
        role="listbox"
        aria-label={@label}
        class="mt-1 space-y-0.5 max-h-[160px] overflow-y-auto"
      >
        <button
          :for={target <- @active_targets}
          type="button"
          role="option"
          aria-selected={to_string(target.id == @selected_id)}
          phx-click={@event}
          phx-value-target_id={target.id}
          class={[
            "w-full text-left px-2 py-1 text-sm rounded flex items-center justify-between gap-2",
            if(target.id == @selected_id,
              do: "bg-blue-50 dark:bg-blue-900/30 text-blue-700 dark:text-blue-300",
              else: "text-gray-800 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700"
            )
          ]}
        >
          <span class="truncate">{target.name}</span>
          <.icon
            :if={target.id == @selected_id}
            name="hero-check"
            class="w-4 h-4 shrink-0"
          />
        </button>
      </div>
    </div>
    """
  end

  # The load trigger's preset choice (spec 047). A phx-click listbox, not a
  # <select phx-change>, for the same reason as `target_picker/1`: the
  # trigger dropdown renders inside the filter panel's form when expanded
  # and outside any form when collapsed. With a preset chosen, a read-only
  # summary of what it runs sits under the list.
  attr :presets, :map, required: true
  attr :selected, :string, default: nil

  defp load_preset_picker(assigns) do
    assigns =
      assign(assigns,
        names: assigns.presets |> Map.keys() |> Enum.sort(),
        preset: assigns.selected && Map.get(assigns.presets, assigns.selected)
      )

    ~H"""
    <div class="mb-2">
      <span class="font-medium text-xs text-gray-700 dark:text-gray-300">
        Preset
      </span>
      <div
        id="load-preset-picker"
        role="listbox"
        aria-label="Preset"
        class="mt-1 space-y-0.5"
      >
        <button
          :for={{value, label} <- [{"", "None (custom)"} | Enum.map(@names, &{&1, &1})]}
          type="button"
          role="option"
          aria-selected={to_string((@selected || "") == value)}
          phx-click="change_load_preset"
          phx-value-preset={value}
          class={[
            "w-full text-left px-2 py-1 text-sm rounded flex items-center justify-between gap-2",
            if((@selected || "") == value,
              do: "bg-blue-50 dark:bg-blue-900/30 text-blue-700 dark:text-blue-300",
              else: "text-gray-800 dark:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700"
            )
          ]}
        >
          <span class="truncate">{label}</span>
          <.icon
            :if={(@selected || "") == value}
            name="hero-check"
            class="w-4 h-4 shrink-0"
          />
        </button>
      </div>
      <.load_preset_summary :if={@preset} id="load-preset-summary" preset={@preset} />
    </div>
    """
  end

  # What a preset runs, read-only: under the load trigger's preset picker
  # and the schedule form's Preset select.
  attr :id, :string, required: true
  attr :preset, :map, required: true

  defp load_preset_summary(assigns) do
    ~H"""
    <dl
      id={@id}
      class="mt-1 px-2 py-1 grid grid-cols-[auto_1fr] gap-x-2 gap-y-0.5 text-xs rounded bg-gray-50 dark:bg-gray-800/60 text-gray-700 dark:text-gray-300"
    >
      <dt class="font-medium">Profiles</dt>
      <dd>{Enum.join(@preset["pipeline_profiles"] || [], ", ")}</dd>
      <dt class="font-medium">Doors</dt>
      <dd>{Enum.join(@preset["doors"] || [], ", ")}</dd>
      <dt class="font-medium">Modes</dt>
      <dd>{Enum.join(@preset["modes"] || [], ", ")}</dd>
      <dt class="font-medium">Protocols</dt>
      <dd>{Enum.join(@preset["protocols"] || [], ", ")}</dd>
      <dt class="font-medium">Scenarios</dt>
      <dd>{@preset["scenarios"]}</dd>
    </dl>
    """
  end

  attr :form, Phoenix.HTML.Form, required: true
  attr :editing, :boolean, required: true

  defp target_modal(assigns) do
    ~H"""
    <.reactive_modal
      id="target-modal"
      title={if(@editing, do: "Edit Target", else: "New Target")}
      on_cancel="close_target_modal"
      size="lg"
    >
      <:body>
        <.form for={@form} id="target-form" phx-submit="save_target" class="space-y-4">
          <.reactive_input
            label="Name"
            type="text"
            id={@form[:name].id}
            name={@form[:name].name}
            value={@form[:name].value}
            error={field_error(@form[:name])}
            required
          />
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <.reactive_input
              label="Proxy Host"
              type="text"
              id={@form[:proxy_host].id}
              name={@form[:proxy_host].name}
              value={@form[:proxy_host].value}
              error={field_error(@form[:proxy_host])}
              required
            />
            <.reactive_input
              label="Proxy Port"
              type="number"
              id={@form[:proxy_port].id}
              name={@form[:proxy_port].name}
              value={@form[:proxy_port].value}
              error={field_error(@form[:proxy_port])}
              min="1"
              max="65535"
              required
            />
            <.reactive_select
              label="Phoenix Scheme"
              id={@form[:phoenix_scheme].id}
              name={@form[:phoenix_scheme].name}
              value={@form[:phoenix_scheme].value}
              options={[{"http", "http"}, {"https", "https"}]}
              error={field_error(@form[:phoenix_scheme])}
            />
            <.reactive_input
              label="Phoenix Host"
              type="text"
              id={@form[:phoenix_host].id}
              name={@form[:phoenix_host].name}
              value={@form[:phoenix_host].value}
              error={field_error(@form[:phoenix_host])}
              required
            />
            <.reactive_input
              label="Phoenix Port"
              type="number"
              id={@form[:phoenix_port].id}
              name={@form[:phoenix_port].name}
              value={@form[:phoenix_port].value}
              error={field_error(@form[:phoenix_port])}
              min="1"
              max="65535"
              required
            />
            <.reactive_input
              label="Telemetry Node"
              type="text"
              id={@form[:telemetry_node].id}
              name={@form[:telemetry_node].name}
              value={@form[:telemetry_node].value}
              error={field_error(@form[:telemetry_node])}
              placeholder="reactive_proxy@127.0.0.1"
            />
            <.reactive_select
              label="Test Auth Mode"
              id={@form[:test_auth_mode].id}
              name={@form[:test_auth_mode].name}
              value={@form[:test_auth_mode].value}
              options={[
                {"auto", "Auto (basic for remote, IP for local)"},
                {"ip", "Source-IP binding"},
                {"basic", "Basic auth (minted per run)"},
                {"none", "None (front-end handles auth, e.g. tunnel)"}
              ]}
              error={field_error(@form[:test_auth_mode])}
            />
            <.reactive_input
              label="System Tenant ID"
              type="text"
              id={@form[:system_tenant_id].id}
              name={@form[:system_tenant_id].name}
              value={@form[:system_tenant_id].value}
              error={field_error(@form[:system_tenant_id])}
              placeholder="Tenant UUID on the target instance"
            />
            <.reactive_input
              label="System Tenant 2 ID"
              type="text"
              id={@form[:system_tenant_2_id].id}
              name={@form[:system_tenant_2_id].name}
              value={@form[:system_tenant_2_id].value}
              error={field_error(@form[:system_tenant_2_id])}
              placeholder="Second tenant UUID — needed for isolation tests"
            />
            <.reactive_input
              label="Load Tenant ID"
              type="text"
              id={@form[:load_tenant_id].id}
              name={@form[:load_tenant_id].name}
              value={@form[:load_tenant_id].value}
              error={field_error(@form[:load_tenant_id])}
              placeholder="Tenant UUID on the target instance"
            />
            <.reactive_input
              label="System API Key"
              type="password"
              id={@form[:system_api_key].id}
              name={@form[:system_api_key].name}
              value={@form[:system_api_key].value}
              error={field_error(@form[:system_api_key])}
              autocomplete="new-password"
              placeholder={if(@editing, do: "unchanged", else: nil)}
            />
            <.reactive_input
              label="System API Key 2"
              type="password"
              id={@form[:system_api_key_2].id}
              name={@form[:system_api_key_2].name}
              value={@form[:system_api_key_2].value}
              error={field_error(@form[:system_api_key_2])}
              autocomplete="new-password"
              placeholder={if(@editing, do: "unchanged", else: "Key scoped to System Tenant 2")}
            />
            <.reactive_input
              label="Load API Key"
              type="password"
              id={@form[:load_api_key].id}
              name={@form[:load_api_key].name}
              value={@form[:load_api_key].value}
              error={field_error(@form[:load_api_key])}
              autocomplete="new-password"
              placeholder={if(@editing, do: "unchanged", else: nil)}
            />
          </div>
          <p :if={@editing} class="text-xs text-gray-500 dark:text-gray-300 -mt-2">
            Leave an API key blank to keep the stored key.
          </p>
          <div>
            <input type="hidden" name={@form[:enabled].name} value="false" />
            <.reactive_checkbox
              label="Enabled"
              id={@form[:enabled].id}
              name={@form[:enabled].name}
              checked={Phoenix.HTML.Form.normalize_value("checkbox", @form[:enabled].value)}
            />
          </div>
        </.form>
      </:body>
      <:actions>
        <button
          type="submit"
          id="target-form-submit"
          form="target-form"
          class="h-[34px] px-4 text-sm rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
        >
          {if @editing, do: "Save Target", else: "Create Target"}
        </button>
        <button
          type="button"
          phx-click="close_target_modal"
          class="h-[34px] px-4 text-sm rounded-md border border-gray-300 dark:border-gray-600 text-gray-700 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-700"
        >
          Cancel
        </button>
      </:actions>
    </.reactive_modal>
    """
  end

  attr :form, Phoenix.HTML.Form, required: true
  attr :editing, :boolean, required: true
  attr :active_targets, :list, required: true
  attr :load_test_protocols, :list, required: true
  attr :valid_payloads, :list, required: true
  attr :valid_methods, :list, required: true
  attr :warmup_options, :list, required: true
  attr :conformance_suites, :list, required: true
  attr :presets, :map, required: true
  attr :pipeline_doors, :list, required: true
  attr :pipeline_profiles, :list, required: true
  attr :pipeline_modes, :list, required: true

  defp schedule_modal(assigns) do
    ~H"""
    <.reactive_modal
      id="schedule-modal"
      title={if(@editing, do: "Edit Schedule", else: "New Schedule")}
      on_cancel="close_schedule_modal"
      size="lg"
    >
      <:body>
        <.form
          for={@form}
          id="schedule-form"
          phx-change="validate_schedule"
          phx-submit="save_schedule"
          class="space-y-4"
        >
          <.reactive_input
            label="Name"
            type="text"
            id={@form[:name].id}
            name={@form[:name].name}
            value={@form[:name].value}
            error={field_error(@form[:name])}
            required
          />
          <.reactive_input
            label="Cron Expression"
            type="text"
            id={@form[:cron_schedule].id}
            name={@form[:cron_schedule].name}
            value={@form[:cron_schedule].value}
            error={field_error(@form[:cron_schedule])}
            placeholder="0 2 * * *"
            help="Standard cron (minute hour day month weekday) — e.g. 0 2 * * * runs daily at 02:00."
            required
          />
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <.reactive_select
              label="Test Type"
              id={@form[:test_type].id}
              name={@form[:test_type].name}
              value={@form[:test_type].value}
              options={[
                {"load", "Load"},
                {"system", "System"},
                {"conformance", "Conformance"},
                {"download", "Download"}
              ]}
              error={field_error(@form[:test_type])}
            />
            <.reactive_select
              label="Target"
              id={@form[:target_id].id}
              name={@form[:target_id].name}
              value={@form[:target_id].value}
              prompt="Select target"
              options={Enum.map(@active_targets, &{&1.id, &1.name})}
              error={field_error(@form[:target_id])}
              required
            />
          </div>
          <%= if @form[:test_type].value == "conformance" do %>
            <div>
              <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                Suites
              </span>
              <div
                id="schedule_suites"
                class="space-y-1 max-h-[140px] overflow-y-auto border border-gray-300 dark:border-gray-600 rounded-md p-2"
              >
                <label
                  :for={suite <- @conformance_suites}
                  title={suite.description}
                  class="flex items-center gap-2 px-1 py-0.5 rounded hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer text-sm"
                >
                  <input
                    type="checkbox"
                    name="schedule[suites][]"
                    value={suite.id}
                    checked={suite.id in List.wrap(@form[:suites].value || [])}
                    class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                  />
                  <span class="text-gray-800 dark:text-gray-200">{suite.name}</span>
                  <span class="text-xs text-gray-500 dark:text-gray-300 truncate">
                    {suite.target}
                  </span>
                </label>
              </div>
              <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
                Conformance suites run one after another against the local target's listeners.
              </p>
            </div>
          <% end %>
          <%= if @form[:test_type].value == "download" do %>
            <div>
              <.reactive_select
                label="Protocol"
                id={@form[:protocol].id}
                name={@form[:protocol].name}
                value={@form[:protocol].value || "http1"}
                options={[
                  {"http1", "HTTP/1.1 (TLS)"},
                  {"http2", "HTTP/2"},
                  {"both", "Both, one after the other"}
                ]}
                error={field_error(@form[:protocol])}
              />
              <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
                Resolves a large Maven dependency tree direct and through the proxy, then
                SHA-256 compares every artifact. Needs docker on the target's runner host.
              </p>
            </div>
          <% end %>
          <%= if @form[:test_type].value == "load" do %>
            <% preset = Map.get(@presets, @form[:preset].value || "") %>
            <div>
              <.reactive_select
                label="Preset"
                id={@form[:preset].id}
                name={@form[:preset].name}
                value={@form[:preset].value || ""}
                options={[{"", "None (custom)"} | Enum.map(Enum.sort(Map.keys(@presets)), &{&1, &1})]}
                error={field_error(@form[:preset])}
              />
              <.load_preset_summary :if={preset} id="schedule-preset-summary" preset={preset} />
            </div>
            <div>
              <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                Protocols
                <span :if={preset} class="font-normal text-xs text-gray-500 dark:text-gray-300">
                  (optional: ticked ones replace the preset's)
                </span>
              </span>
              <div class="space-y-1 max-h-[140px] overflow-y-auto border border-gray-300 dark:border-gray-600 rounded-md p-2">
                <label
                  :for={protocol <- @load_test_protocols}
                  class="flex items-center gap-2 px-1 py-0.5 rounded hover:bg-gray-100 dark:hover:bg-gray-700 cursor-pointer text-sm"
                >
                  <input
                    type="checkbox"
                    name="schedule[protocols][]"
                    value={protocol}
                    checked={protocol in List.wrap(@form[:protocols].value || [])}
                    class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                  />
                  <span class="text-gray-800 dark:text-gray-200">{protocol}</span>
                </label>
              </div>
            </div>
            <div>
              <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                Payload Sizes
              </span>
              <div class="flex gap-4">
                <label
                  :for={payload <- @valid_payloads}
                  class="flex items-center gap-1.5 cursor-pointer text-sm"
                >
                  <input
                    type="checkbox"
                    name="schedule[payloads][]"
                    value={payload}
                    checked={payload in List.wrap(@form[:payloads].value || [])}
                    class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                  />
                  <span class="text-gray-800 dark:text-gray-200">{String.capitalize(payload)}</span>
                </label>
              </div>
            </div>
            <div>
              <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                HTTP Methods
              </span>
              <div class="flex flex-wrap gap-x-4 gap-y-1">
                <label
                  :for={method <- @valid_methods}
                  class="flex items-center gap-1.5 cursor-pointer text-sm"
                >
                  <input
                    type="checkbox"
                    name="schedule[methods][]"
                    value={method}
                    checked={method in List.wrap(@form[:methods].value || [])}
                    class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                  />
                  <span class="text-gray-800 dark:text-gray-200">{String.upcase(method)}</span>
                </label>
              </div>
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
              <.reactive_select
                label="Warmup Rounds"
                id={@form[:warmup].id}
                name={@form[:warmup].name}
                value={@form[:warmup].value}
                options={@warmup_options}
                error={field_error(@form[:warmup])}
              />
              <.reactive_input
                label="Multiplier"
                type="number"
                id={@form[:multiplier].id}
                name={@form[:multiplier].name}
                value={@form[:multiplier].value}
                error={field_error(@form[:multiplier])}
                min="1"
                max="100"
              />
            </div>
            <div :if={is_nil(preset)} id="schedule-pipeline-axes" class="space-y-2">
              <p class="text-xs text-gray-500 dark:text-gray-300">
                Pipeline axes (optional): tick a profile to run the load through pipelines.
                Unticked doors default to forward, unticked modes to interpreted.
              </p>
              <div
                :for={
                  {key, label, values} <- [
                    {"pipeline_profiles", "Pipeline Profiles", @pipeline_profiles},
                    {"doors", "Doors", @pipeline_doors},
                    {"modes", "Modes", @pipeline_modes}
                  ]
                }
                id={"schedule_#{key}"}
              >
                <span class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                  {label}
                </span>
                <div class="flex flex-wrap gap-x-4 gap-y-1">
                  <label
                    :for={value <- values}
                    class="flex items-center gap-1.5 cursor-pointer text-sm"
                  >
                    <input
                      type="checkbox"
                      name={"schedule[#{key}][]"}
                      value={value}
                      checked={value in List.wrap(@form.params[key] || [])}
                      class="rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                    />
                    <span class="text-gray-800 dark:text-gray-200">{value}</span>
                  </label>
                </div>
              </div>
            </div>
          <% end %>
          <div>
            <input type="hidden" name={@form[:enabled].name} value="false" />
            <.reactive_checkbox
              label="Enabled"
              id={@form[:enabled].id}
              name={@form[:enabled].name}
              checked={Phoenix.HTML.Form.normalize_value("checkbox", @form[:enabled].value)}
            />
          </div>
        </.form>
      </:body>
      <:actions>
        <button
          type="submit"
          id="schedule-form-submit"
          form="schedule-form"
          class="h-[34px] px-4 text-sm rounded-md bg-blue-600 text-white hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
        >
          {if @editing, do: "Save Schedule", else: "Create Schedule"}
        </button>
        <button
          type="button"
          phx-click="close_schedule_modal"
          class="h-[34px] px-4 text-sm rounded-md border border-gray-300 dark:border-gray-600 text-gray-700 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-700"
        >
          Cancel
        </button>
      </:actions>
    </.reactive_modal>
    """
  end

  defp run_row_label(run) do
    id8 = String.slice(to_string(run.id), 0, 8)

    cond do
      run.type == :conformance -> "#{run.protocol} conformance run #{id8}"
      run.type == :download -> "#{run.protocol} download run #{id8}"
      run.protocol -> "#{run.protocol} run #{id8}"
      true -> "System run #{id8}"
    end
  end

  defp run_target_name(run) do
    case run.config do
      %{"target_snapshot" => %{"name" => name}} when is_binary(name) -> name
      _ -> nil
    end
  end

  defp run_schedule_name(%{schedule: %Schedule{name: name}}), do: name
  defp run_schedule_name(_run), do: nil

  # A load schedule's pipeline workload in the schedules list: the preset's
  # name, or its custom axes ("transform:full, headers · forward, reverse ·
  # interpreted, compiled"). Nil for a plain load run and the other types.
  defp schedule_options_summary(%Schedule{test_type: :load, options: %{"preset" => preset}})
       when is_binary(preset) and preset != "",
       do: preset

  defp schedule_options_summary(%Schedule{
         test_type: :load,
         options: %{"pipeline_profiles" => [_ | _] = profiles} = options
       }) do
    [profiles, Map.get(options, "doors") || [], Map.get(options, "modes") || []]
    |> Enum.reject(&(&1 == []))
    |> Enum.map_join(" · ", &Enum.join(&1, ", "))
  end

  defp schedule_options_summary(_schedule), do: nil

  defp schedule_target_name(%Schedule{target: %Target{name: name}}), do: name
  defp schedule_target_name(_schedule), do: "—"

  defp format_relative_time(nil), do: "—"

  defp format_relative_time(%DateTime{} = datetime) do
    diff = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff < 60 -> "just now"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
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
    |> Enum.reject(&(&1.scenario_number == 0))
    |> Enum.group_by(& &1.scenario_number)
    |> Enum.sort_by(fn {num, _} -> num end)
  end

  defp scenario_name(n) do
    label = Map.get(@scenario_labels, n, "Unknown")
    "Scenario #{n}: #{label} load"
  end

  defp scenario_summary(scenario_metrics) do
    by_name = Map.new(scenario_metrics, &{&1.metric_name, &1.value})

    %{
      throughput: Map.get(by_name, "throughput"),
      error_rate: Map.get(by_name, "error_rate")
    }
  end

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

  defp format_metric_value(value, "MB/s") do
    "#{Float.round(value, 2)}"
  end

  defp format_metric_value(value, "MB") do
    "#{Float.round(value, 1)}"
  end

  defp format_metric_value(value, _unit) when is_integer(value), do: "#{value}"

  defp format_metric_value(value, _unit) do
    if value == Float.round(value) do
      "#{round(value)}"
    else
      "#{Float.round(value, 2)}"
    end
  end

  # Server telemetry helpers

  # Two generations of key live here on purpose. `server_metrics` is a JSON
  # snapshot persisted on each TestRun, so runs recorded before feature 033
  # still carry the old keys and must keep rendering with real labels — same
  # reason the server-overhead chart was left in place. Unlabelled keys fall
  # back to the raw key and sort last, so a missing label is cosmetic, not a
  # crash; these exist so the current metric set does not read as debug output.
  @timing_labels %{
    # Current (feature 033) — `PerformanceMetrics.get_metrics_summary/0`
    "total_request" => "Total Request",
    "checkout" => "H1: Pool Checkout",
    "h2_acquire" => "H2: Connection Acquire",
    "ssl_handshake" => "Upstream TLS Handshake",
    "authentication" => "Authentication",
    "pipelines" => "Pipelines",
    "test_matching" => "Test Matching",
    "ws_upgrade" => "WebSocket Upgrade",
    # Historical only — emitters deleted in features 024/033
    "total_request_h1" => "Total Request (HTTP/1.1)",
    "total_request_h2" => "Total Request (HTTP/2)",
    "connect_http1" => "Connect (HTTP/1.1)",
    "connect_http2" => "Connect (HTTP/2)",
    "request_http1" => "Request (HTTP/1.1)",
    "request_http2" => "Request (HTTP/2)",
    "cert_lookup_ets" => "Cert Lookup (ETS)",
    "h2_hpax_decode" => "H2: HPAX Decode",
    "h2_hpax_encode" => "H2: HPAX Encode",
    "h2_upstream_call" => "H2: Upstream Call",
    "h2_task_schedule" => "H2: Task Schedule",
    "h2_writer_completion" => "H2: Writer Completion",
    "h2_message_queue_delay" => "H2: Message Queue Delay"
  }

  @timing_key_order ~w(
    total_request checkout h2_acquire ssl_handshake
    authentication pipelines test_matching ws_upgrade
    total_request_h1 total_request_h2
    connect_http1 connect_http2 request_http1 request_http2
    cert_lookup_ets
    h2_hpax_decode h2_hpax_encode h2_upstream_call h2_task_schedule
    h2_writer_completion h2_message_queue_delay
  )

  @db_labels %{
    # Current (feature 033)
    "queue_time" => "Main Repo Queue",
    "traffic_queue_time" => "Traffic Repo Queue",
    # Historical only
    "main_queue_time" => "Main Repo Queue",
    "main_query_time" => "Main Repo Query",
    "traffic_query_time" => "Traffic Repo Query"
  }

  @db_key_order ~w(queue_time main_queue_time main_query_time traffic_queue_time traffic_query_time)

  defp build_timing_rows(timing_map) when is_map(timing_map) do
    {label_map, key_order} =
      if Enum.any?(
           ~w(queue_time main_queue_time traffic_queue_time),
           &Map.has_key?(timing_map, &1)
         ),
         do: {@db_labels, @db_key_order},
         else: {@timing_labels, @timing_key_order}

    timing_map
    |> Enum.filter(fn {_key, val} -> timing_stats?(val) end)
    |> Enum.sort_by(fn {key, _} -> Enum.find_index(key_order, &(&1 == key)) || 99 end)
    |> Enum.map(fn {key, stats} ->
      {Map.get(label_map, key, key), stats}
    end)
  end

  defp build_timing_rows(_), do: []

  # The summary's timing groups are not the only thing under "db" and
  # "timing": 033/035 added plain counters (queue timeouts) and folded
  # gauges (%{"min", "avg", "max"} — no "count"). Rendering one of those in
  # the percentile table crashed the WHOLE LiveView on expand
  # (`Access.get(0, "count", nil)`), which is why no run could be opened.
  # Only a real timing summary belongs in that table; the rest is rendered
  # as its own line below it.
  defp timing_stats?(%{"count" => _}), do: true
  defp timing_stats?(_), do: false

  @db_counter_labels [
    {"main_queue_timeouts", "Main pool checkout timeouts"},
    {"traffic_queue_timeouts", "Traffic pool checkout timeouts"}
  ]

  defp db_counter_rows(db) when is_map(db) do
    for {key, label} <- @db_counter_labels,
        is_number(db[key]),
        do: {label, db[key]}
  end

  defp db_counter_rows(_), do: []

  defp db_gauge(%{"min" => min, "avg" => avg, "max" => max}),
    do: "#{format_counter(min)} / #{format_counter(round_avg(avg))} / #{format_counter(max)}"

  defp db_gauge(_), do: nil

  defp round_avg(avg) when is_float(avg), do: Float.round(avg, 1)
  defp round_avg(avg), do: avg

  defp format_us_value(nil), do: "—"

  defp format_us_value(us) when is_number(us) and us >= 1_000_000,
    do: "#{Float.round(us / 1_000_000, 2)}s"

  defp format_us_value(us) when is_number(us) and us >= 1000,
    do: "#{Float.round(us / 1000, 1)}ms"

  defp format_us_value(us) when is_number(us), do: "#{Float.round(us / 1.0, 1)}us"
  defp format_us_value(_), do: "—"

  defp format_counter(nil), do: "0"
  defp format_counter(n) when is_number(n), do: to_string(n)
  defp format_counter(_), do: "—"

  defp safe_subtract(a, b) when is_number(a) and is_number(b), do: max(a - b, 0)
  defp safe_subtract(_, _), do: nil

  defp config_value(%{config: config}, key, default) when is_map(config) do
    Map.get(config, key, default)
  end

  defp config_value(_run, _key, default), do: default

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

    max_metric = fn name ->
      vals =
        metrics
        |> Enum.filter(&(&1.metric_name == name))
        |> Enum.map(& &1.value)

      if vals != [], do: Enum.max(vals), else: nil
    end

    %{
      throughput: avg_metric.("throughput"),
      max_throughput: max_metric.("throughput"),
      p95_response_time: avg_metric.("p95_response_time"),
      success_rate: avg_metric.("success_rate"),
      proxy_overhead_pct: avg_metric.("proxy_overhead_pct")
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # Rows shown side-by-side: {label, proxy_metric_name, direct_metric_name}
  @comparison_rows [
    {"Throughput", "throughput", "direct_throughput", "req/s"},
    {"Data Throughput", "data_throughput_mbps", "direct_data_throughput_mbps", "MB/s"},
    {"Bytes Transferred", "bytes_transferred", "direct_bytes_transferred", "MB"},
    {"P50 Response Time", "p50_response_time", "direct_p50_response_time", "ms"},
    {"Avg Response Time", "avg_response_time", "direct_avg_response_time", "ms"},
    {"P95 Response Time", "p95_response_time", "direct_p95_response_time", "ms"},
    {"Max Response Time", "max_response_time", "direct_max_response_time", "ms"},
    {"Min Response Time", "min_response_time", "direct_min_response_time", "ms"},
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

  defp patch_page(socket, page) do
    url_params = Map.put(socket.assigns.url_params, "page", to_string(page))
    push_patch(socket, to: build_observatory_uri(url_params))
  end

  defp load_expanded_data(socket, run_id) do
    actor = ReactiveProxy.SystemActor.new()

    case get_run_by_id(run_id, actor) do
      nil ->
        socket

      run ->
        data = load_run_data(run, actor)
        assign(socket, expanded_data: Map.put(socket.assigns.expanded_data, run_id, data))
    end
  end

  defp load_run_data(%{type: :system, id: run_id}, actor) do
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
  end

  defp load_run_data(%{type: :conformance, id: run_id}, actor) do
    case TestResult
         |> Ash.Query.filter(test_run_id == ^run_id)
         |> Ash.read(actor: actor) do
      {:ok, results} ->
        %{test_results: ConformanceComponents.sort_results(results)}

      {:error, error} ->
        Logger.error(
          "Observatory: failed to load conformance cases for run #{run_id}: #{inspect(error)}"
        )

        %{test_results: []}
    end
  end

  defp load_run_data(%{type: :download, id: run_id}, actor) do
    # Only failing artifacts have rows (a passing run compares ~1200), so the
    # expanded row shows what differed or nothing at all.
    case TestResult
         |> Ash.Query.filter(test_run_id == ^run_id)
         |> Ash.Query.sort([:test_name, :test_file])
         |> Ash.read(actor: actor) do
      {:ok, results} ->
        %{test_results: results}

      {:error, error} ->
        Logger.error(
          "Observatory: failed to load download failures for run #{run_id}: #{inspect(error)}"
        )

        %{test_results: []}
    end
  end

  defp load_run_data(%{type: :load, id: run_id} = run, actor) do
    case PerformanceMetric
         |> Ash.Query.filter(test_run_id == ^run_id)
         |> Ash.Query.sort([:scenario_number, :metric_name])
         |> Ash.read(actor: actor) do
      {:ok, metrics} ->
        %{metrics: metrics, server_metrics: run.server_metrics}

      {:error, error} ->
        Logger.error("Observatory: failed to load metrics for run #{run_id}: #{inspect(error)}")

        %{metrics: [], server_metrics: run.server_metrics}
    end
  end

  defp force_restream_run(socket, run_id) do
    actor = ReactiveProxy.SystemActor.new()

    case get_run_by_id(run_id, actor) do
      nil -> socket
      run -> stream_insert(socket, :runs, run)
    end
  end

  # Live output streaming helpers

  defp maybe_subscribe_live_output(socket, run_id) do
    if LiveOutput.streaming?(run_id) and
         not MapSet.member?(socket.assigns.live_output_subscriptions, run_id) do
      # Atomic subscribe + get to prevent duplicate chunks on late join
      catch_up = LiveOutput.subscribe_and_get(run_id)

      # Re-check streaming? after subscribe: if the run completed during the
      # subscribe_and_get call, we'd never receive :output_complete and the
      # "Live Output" indicator would be stuck. Unsubscribe immediately instead.
      if LiveOutput.streaming?(run_id) do
        socket
        |> assign(
          live_output: Map.put(socket.assigns.live_output, run_id, catch_up),
          live_output_subscriptions: MapSet.put(socket.assigns.live_output_subscriptions, run_id)
        )
      else
        Phoenix.PubSub.unsubscribe(ReactiveProxy.PubSub, LiveOutput.output_topic(run_id))
        socket
      end
    else
      socket
    end
  end

  defp maybe_unsubscribe_live_output(socket, run_id) do
    if MapSet.member?(socket.assigns.live_output_subscriptions, run_id) do
      Phoenix.PubSub.unsubscribe(ReactiveProxy.PubSub, LiveOutput.output_topic(run_id))

      socket
      |> assign(
        live_output: Map.delete(socket.assigns.live_output, run_id),
        live_output_subscriptions: MapSet.delete(socket.assigns.live_output_subscriptions, run_id)
      )
    else
      socket
    end
  end

  defp unsubscribe_all_live_output(socket) do
    Enum.reduce(socket.assigns.live_output_subscriptions, socket, fn run_id, acc ->
      Phoenix.PubSub.unsubscribe(ReactiveProxy.PubSub, LiveOutput.output_topic(run_id))
      acc
    end)
    |> assign(live_output: %{}, live_output_subscriptions: MapSet.new())
  end

  defp reload_stream(socket, actor) do
    bounds = time_range_bounds(socket)
    tab_type = socket.assigns.active_tab

    {runs, total_count, _shown_page} =
      get_runs_with_count(
        socket.assigns.filters,
        socket.assigns.current_page,
        actor,
        bounds,
        tab_type
      )

    total_pages = max(ceil(total_count / @page_size), 1)

    # Unlike `maybe_reload_runs/4` and `goto_page/2`, this reload is not
    # something the viewer asked for — it is the fallback for a `:run_created`
    # broadcast about a run that may not even be theirs. Wiping `expanded_ids`
    # here shut every open row whenever ANY run was created, losing the output
    # someone was reading. Keep the expansions whose run is still listed and
    # drop only those that fell out of the list.
    #
    # The suite felt this too: `observatory:runs` is one global topic, so a
    # `TestWorker` call in one async test collapsed the expansions of every
    # ObservatoryLive mounted in every other async test.
    listed = MapSet.new(runs, & &1.id)
    kept_ids = MapSet.intersection(socket.assigns.expanded_ids, listed)
    dropped_ids = MapSet.difference(socket.assigns.expanded_ids, kept_ids)

    socket =
      socket
      |> stream(:runs, runs, reset: true)
      |> assign(
        total_count: total_count,
        displayed_count: length(runs),
        total_pages: total_pages,
        expanded_ids: kept_ids,
        expanded_data: Map.take(socket.assigns.expanded_data, MapSet.to_list(kept_ids))
      )

    Enum.reduce(dropped_ids, socket, fn run_id, acc ->
      maybe_unsubscribe_live_output(acc, run_id)
    end)
  end

  # Trend data loading (from trends.ex)

  defp load_trend_data(socket) do
    case socket.assigns.active_tab do
      "system" -> load_system_trend(socket)
      "conformance" -> load_conformance_trend(socket)
      # No download chart yet: a run's figures live on the run row, and
      # loading the LOAD trend here would draw another run type's numbers
      # under a download heading.
      "download" -> socket
      "load" -> load_load_trend(socket)
      _ -> load_load_trend(socket)
    end
  end

  defp load_conformance_trend(socket) do
    actor = ReactiveProxy.SystemActor.new()
    bounds = time_range_bounds(socket)

    runs =
      case TestRun
           |> Ash.Query.filter(type == :conformance and status in [:passed, :failed])
           |> maybe_filter_time_range(bounds, :started_at)
           |> Ash.Query.sort(started_at: :asc)
           |> Ash.read(actor: actor) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Observatory: failed to load conformance trend data: #{inspect(error)}")
          []
      end

    point = fn run, count ->
      ts = run.started_at || run.inserted_at
      %{x: DateTime.to_unix(ts, :millisecond), y: count || 0}
    end

    passed_data = Enum.map(runs, &point.(&1, &1.passed_count))
    failed_data = Enum.map(runs, &point.(&1, &1.failed_count))

    socket
    |> assign(conformance_trend_empty?: runs == [])
    |> push_event("observatory:init", %{
      chart_id: "conformance-chart",
      series_names: ["Passed", "Failed"],
      y_label: "Cases",
      # Not a named format in the ObservatoryChart hook — the fallback
      # formatter is the plain integer one, which is what case counts want.
      y_format: "integer",
      colors: ["#10B981", "#EF4444"]
    })
    |> push_event("observatory:data", %{
      chart_id: "conformance-chart",
      series: [%{name: "Passed", data: passed_data}, %{name: "Failed", data: failed_data}]
    })
  end

  defp load_system_trend(socket) do
    actor = ReactiveProxy.SystemActor.new()
    bounds = time_range_bounds(socket)

    runs =
      case TestRun
           |> Ash.Query.filter(type == :system and status in [:passed, :failed])
           |> maybe_filter_time_range(bounds, :started_at)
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
            passed = run.passed_count || 0
            executed = passed + (run.failed_count || 0)
            if executed > 0, do: passed / executed * 100.0, else: 0.0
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
    bounds = time_range_bounds(socket)
    protocols = socket.assigns.protocols
    scenarios = socket.assigns.scenarios
    payloads = socket.assigns.payloads
    methods = socket.assigns.methods
    axes = {socket.assigns.trend_door, socket.assigns.trend_profile, socket.assigns.trend_mode}

    # Batch fetch all needed metrics in a single query
    metric_names =
      ~w(p50_response_time p95_response_time avg_response_time throughput direct_throughput direct_avg_response_time error_rate direct_error_rate proxy_overhead_pct data_throughput_mbps direct_data_throughput_mbps) ++
        Enum.map(
          @node_cpu_chart_metrics ++ @node_reductions_chart_metrics ++ @node_memory_chart_metrics,
          &elem(&1, 0)
        )

    all_data =
      load_all_metric_trends(
        metric_names,
        scenarios,
        protocols,
        payloads,
        methods,
        axes,
        bounds,
        actor
      )

    combos = trend_combos(protocols, scenarios, payloads, all_data)
    multi? = length(combos) > 1

    show_direct = socket.assigns.show_direct

    # Response time chart: P50/P95/Avg + optional Direct Avg
    {response_series, response_colors} =
      build_response_time_chart_data(combos, multi?, all_data, show_direct)

    # Throughput chart: Proxy + Direct per combo
    {throughput_series, throughput_colors} =
      build_paired_chart_data(
        combos,
        multi?,
        all_data,
        "throughput",
        "direct_throughput",
        show_direct
      )

    # Error chart: Proxy + Direct per combo
    {error_series, error_colors} =
      build_paired_chart_data(
        combos,
        multi?,
        all_data,
        "error_rate",
        "direct_error_rate",
        show_direct
      )

    # Data throughput chart: Proxy + Direct MB/s per combo
    {data_throughput_series, data_throughput_colors} =
      build_paired_chart_data(
        combos,
        multi?,
        all_data,
        "data_throughput_mbps",
        "direct_data_throughput_mbps",
        show_direct
      )

    # Overhead chart: proxy overhead in ms per combo
    {overhead_series, overhead_colors} = build_overhead_chart_data(combos, multi?, all_data)

    # Proxy-node charts: measured on the proxy itself, so there is no direct
    # series and the Show Direct toggle does not apply
    {node_cpu_series, node_cpu_colors} =
      build_node_chart_data(combos, multi?, all_data, @node_cpu_chart_metrics)

    {node_reductions_series, node_reductions_colors} =
      build_node_chart_data(combos, multi?, all_data, @node_reductions_chart_metrics)

    {node_memory_series, node_memory_colors} =
      build_node_chart_data(combos, multi?, all_data, @node_memory_chart_metrics)

    # Server-side per-protocol overhead chart
    server_overhead_data =
      load_server_protocol_overhead_trends(protocols, axes, bounds, actor)

    {server_oh_series, server_oh_colors} =
      build_server_protocol_overhead_chart(server_overhead_data)

    has_data =
      Enum.any?(
        response_series ++
          throughput_series ++
          error_series ++
          data_throughput_series ++
          overhead_series ++
          server_oh_series ++
          node_cpu_series ++
          node_reductions_series ++
          node_memory_series,
        fn s -> s.data != [] end
      )

    chart_height = if length(combos) > 4, do: 350, else: 250

    socket
    |> assign(load_trend_empty?: not has_data, load_trend_multi?: multi?)
    |> push_event("observatory:init", %{
      chart_id: "response-time-chart",
      series_names: Enum.map(response_series, & &1.name),
      y_label: "Response Time (ms)",
      y_format: "ms",
      colors: response_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{
      chart_id: "response-time-chart",
      series: response_series
    })
    |> push_event("observatory:init", %{
      chart_id: "throughput-chart",
      series_names: Enum.map(throughput_series, & &1.name),
      y_label: "Requests/s",
      y_format: "rps",
      colors: throughput_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{chart_id: "throughput-chart", series: throughput_series})
    |> push_event("observatory:init", %{
      chart_id: "error-chart",
      series_names: Enum.map(error_series, & &1.name),
      y_label: "Error Rate (%)",
      y_format: "percent",
      colors: error_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{chart_id: "error-chart", series: error_series})
    |> push_event("observatory:init", %{
      chart_id: "data-throughput-chart",
      series_names: Enum.map(data_throughput_series, & &1.name),
      y_label: "Data Throughput (MB/s)",
      y_format: "mbps",
      colors: data_throughput_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{
      chart_id: "data-throughput-chart",
      series: data_throughput_series
    })
    |> push_event("observatory:init", %{
      chart_id: "overhead-chart",
      series_names: Enum.map(overhead_series, & &1.name),
      y_label: "Proxy Overhead (ms)",
      y_format: "ms",
      colors: overhead_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{chart_id: "overhead-chart", series: overhead_series})
    |> push_event("observatory:init", %{
      chart_id: "server-protocol-overhead-chart",
      series_names: Enum.map(server_oh_series, & &1.name),
      y_label: "Server Overhead (ms)",
      y_format: "ms",
      colors: server_oh_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{
      chart_id: "server-protocol-overhead-chart",
      series: server_oh_series
    })
    |> push_event("observatory:init", %{
      chart_id: "node-cpu-chart",
      series_names: Enum.map(node_cpu_series, & &1.name),
      y_label: "CPU per Request (μs)",
      # Plain microseconds: the hook's "us" format switches to ms from 1000
      # up, which is where these values sit, and would split the axis
      # between two units.
      y_format: "us_plain",
      # No 0 baseline: this figure is compared across builds at the level of
      # a percent or two, which an axis from 0 flattens into a straight line.
      y_fit_data: true,
      colors: node_cpu_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{chart_id: "node-cpu-chart", series: node_cpu_series})
    |> push_event("observatory:init", %{
      chart_id: "node-reductions-chart",
      series_names: Enum.map(node_reductions_series, & &1.name),
      y_label: "Reductions per Request",
      # Whole numbers with a thousands separator: the default tooltip format
      # adds two decimals to a count.
      y_format: "count",
      # Same reason as CPU per request: read for changes of a percent or two.
      y_fit_data: true,
      colors: node_reductions_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{
      chart_id: "node-reductions-chart",
      series: node_reductions_series
    })
    |> push_event("observatory:init", %{
      chart_id: "node-memory-chart",
      series_names: Enum.map(node_memory_series, & &1.name),
      y_label: "Memory vs Baseline (MB)",
      y_format: "mb",
      # Growth after cleanup can be negative; every other chart pins the
      # axis at 0.
      y_allow_negative: true,
      colors: node_memory_colors,
      height: chart_height
    })
    |> push_event("observatory:data", %{
      chart_id: "node-memory-chart",
      series: node_memory_series
    })
  end

  # Batch-fetch all metric trends in a single query, grouped by
  # {metric_name, scenario, protocol, payload, {method_mix, pipeline_axes}}
  defp load_all_metric_trends(
         metric_names,
         scenarios,
         protocols,
         payloads,
         methods,
         axes,
         bounds,
         actor
       ) do
    query =
      build_metric_trends_query(metric_names, scenarios, protocols, payloads, axes, bounds)

    case Ash.read(query, actor: actor) do
      {:ok, metrics} ->
        metrics
        |> Enum.filter(&(run_methods(&1.test_run) -- methods == []))
        |> group_metrics_into_series()

      {:error, error} ->
        Logger.error("Observatory: failed to load metric trend data: #{inspect(error)}")
        %{}
    end
  end

  defp build_metric_trends_query(metric_names, scenarios, protocols, payloads, axes, bounds) do
    # Older runs have nil payload — treat them as "small"
    include_nil? = "small" in payloads

    PerformanceMetric
    |> Ash.Query.filter(
      metric_name in ^metric_names and
        scenario_number in ^scenarios and
        test_run.protocol in ^protocols
    )
    |> then(fn q ->
      if include_nil? do
        Ash.Query.filter(q, test_run.payload in ^payloads or is_nil(test_run.payload))
      else
        Ash.Query.filter(q, test_run.payload in ^payloads)
      end
    end)
    |> filter_trend_axes(axes)
    |> Ash.Query.load(:test_run)
    |> Ash.Query.sort(inserted_at: :asc)
    |> maybe_filter_time_range(bounds, :test_run_started_at)
  end

  # Which runs a load trend draws on its pipeline axes (047). With door,
  # profile and mode all on Any the trend draws ONLY runs without pipeline
  # axes (door nil) — exactly the series it drew before pipelines existed —
  # because a pipeline run keeps its real protocol and would otherwise share
  # the plain run's line. Choosing any one axis switches the trend to
  # pipeline runs, narrowed by every chosen axis; an axis left on Any then
  # splits into one line per value through the `{mix, axes}` grouping key in
  # `group_metrics_into_series/1`. `PipelineAxes.filter_trend_metrics/4`.
  defp filter_trend_axes(query, {door, profile, mode}),
    do: PipelineAxes.filter_trend_metrics(query, door, profile, mode)

  defp group_metrics_into_series(metrics) do
    metrics
    |> Enum.group_by(fn m ->
      payload = (m.test_run && m.test_run.payload) || "small"

      {m.metric_name, m.scenario_number, m.test_run && m.test_run.protocol, payload,
       trend_variant(m.test_run)}
    end)
    |> Map.new(fn {key, grouped} ->
      data =
        Enum.map(grouped, fn m ->
          ts = (m.test_run && m.test_run.started_at) || m.inserted_at
          %{x: DateTime.to_unix(ts, :millisecond), y: m.value}
        end)

      {key, data}
    end)
  end

  # The methods a load run mixed into every request. Runs from before the
  # method selector existed sent GET only, and carry no `methods` key.
  defp run_methods(%{config: %{"methods" => [_ | _] = methods}}), do: methods
  defp run_methods(_run), do: ["get"]

  defp method_mix(methods), do: Enum.join(methods, "+")

  # The fifth element of a trend series key: the method mix, and the run's
  # pipeline axes label (nil for a plain run), so two pipeline runs that
  # differ on an axis the filters left on Any never share a line.
  defp trend_variant(run), do: {method_mix(run_methods(run)), PipelineAxes.label(run)}

  # One chart line per selected protocol x scenario x payload, and per method
  # mix (and, for pipeline runs, axes label) the matching runs actually used: a GET+POST run is its own line, never
  # averaged into the GET-only one. A selection with no data still gets its
  # GET line, so a single selection keeps the single-combo chart layout.
  defp trend_combos(protocols, scenarios, payloads, all_data) do
    mixes =
      all_data
      |> Map.keys()
      |> Enum.group_by(fn {_metric, s, p, pl, _mix} -> {p, s, pl} end, &elem(&1, 4))

    for p <- protocols,
        s <- scenarios,
        pl <- payloads,
        mix <- mixes |> Map.get({p, s, pl}, [{"get", nil}]) |> Enum.uniq() |> Enum.sort(),
        do: {p, s, pl, mix}
  end

  defp build_response_time_chart_data([], _multi?, _all_data, _show_direct), do: {[], []}

  defp build_response_time_chart_data(
         [{proto, scenario, payload, mix}],
         false = _multi?,
         all_data,
         show_direct
       ) do
    series =
      [
        %{
          name: "P50",
          data: Map.get(all_data, {"p50_response_time", scenario, proto, payload, mix}, [])
        },
        %{
          name: "P95",
          data: Map.get(all_data, {"p95_response_time", scenario, proto, payload, mix}, [])
        },
        %{
          name: "Avg",
          data: Map.get(all_data, {"avg_response_time", scenario, proto, payload, mix}, [])
        }
      ] ++
        if(show_direct,
          do: [
            %{
              name: "Direct Avg",
              data:
                Map.get(all_data, {"direct_avg_response_time", scenario, proto, payload, mix}, [])
            }
          ],
          else: []
        )

    colors =
      if show_direct,
        do: ["#3B82F6", "#F59E0B", "#EF4444", "#10B981"],
        else: ["#3B82F6", "#F59E0B", "#EF4444"]

    {series, colors}
  end

  defp build_response_time_chart_data(combos, true = _multi?, all_data, show_direct) do
    series =
      combos
      |> Enum.flat_map(fn {proto, scenario, payload, mix} ->
        label = combo_label(proto, scenario, payload, mix)

        [
          %{
            name: "#{label} Avg",
            data: Map.get(all_data, {"avg_response_time", scenario, proto, payload, mix}, [])
          }
        ] ++
          if(show_direct,
            do: [
              %{
                name: "#{label} Direct",
                data:
                  Map.get(
                    all_data,
                    {"direct_avg_response_time", scenario, proto, payload, mix},
                    []
                  )
              }
            ],
            else: []
          )
      end)
      |> Enum.reject(fn s -> s.data == [] end)

    {series, series_colors(length(series))}
  end

  defp build_overhead_chart_data([], _multi?, _all_data), do: {[], []}

  defp build_overhead_chart_data([{proto, scenario, payload, mix}], false = _multi?, all_data) do
    data = compute_overhead_ms(all_data, proto, scenario, payload, mix)
    series = [%{name: "Overhead", data: data}]
    {series, ["#8B5CF6"]}
  end

  defp build_overhead_chart_data(combos, true = _multi?, all_data) do
    series =
      combos
      |> Enum.map(fn {proto, scenario, payload, mix} ->
        %{
          name: combo_label(proto, scenario, payload, mix),
          data: compute_overhead_ms(all_data, proto, scenario, payload, mix)
        }
      end)
      |> Enum.reject(fn s -> s.data == [] end)

    {series, series_colors(length(series))}
  end

  # Compute proxy overhead in ms: avg_response_time - direct_avg_response_time, matched by timestamp
  defp compute_overhead_ms(all_data, proto, scenario, payload, mix) do
    proxy_data = Map.get(all_data, {"avg_response_time", scenario, proto, payload, mix}, [])

    direct_map =
      Map.new(
        Map.get(all_data, {"direct_avg_response_time", scenario, proto, payload, mix}, []),
        &{&1.x, &1.y}
      )

    proxy_data
    |> Enum.filter(fn point -> Map.has_key?(direct_map, point.x) end)
    |> Enum.map(fn point ->
      %{x: point.x, y: Float.round(point.y - Map.get(direct_map, point.x, 0), 2)}
    end)
  end

  # Load server-side per-protocol overhead metrics (scenario 0, not filtered by scenario)
  defp load_server_protocol_overhead_trends(protocols, axes, bounds, actor) do
    metric_names =
      ~w(server_h1_overhead_avg server_h1_overhead_p95 server_h2_overhead_avg server_h2_overhead_p95)

    query =
      PerformanceMetric
      |> Ash.Query.filter(
        metric_name in ^metric_names and
          scenario_number == 0 and
          test_run.protocol in ^protocols
      )
      |> filter_trend_axes(axes)
      |> Ash.Query.load(:test_run)
      |> Ash.Query.sort(inserted_at: :asc)
      |> maybe_filter_time_range(bounds, :test_run_started_at)

    case Ash.read(query, actor: actor) do
      {:ok, metrics} ->
        metrics
        |> Enum.group_by(& &1.metric_name)
        |> Map.new(fn {name, grouped} ->
          data =
            Enum.map(grouped, fn m ->
              ts = (m.test_run && m.test_run.started_at) || m.inserted_at
              %{x: DateTime.to_unix(ts, :millisecond), y: m.value}
            end)

          {name, data}
        end)

      {:error, error} ->
        Logger.error("Observatory: failed to load server overhead trends: #{inspect(error)}")
        %{}
    end
  end

  defp build_server_protocol_overhead_chart(data) when data == %{}, do: {[], []}

  defp build_server_protocol_overhead_chart(data) do
    series =
      [
        %{name: "H1 Avg", data: Map.get(data, "server_h1_overhead_avg", [])},
        %{name: "H1 P95", data: Map.get(data, "server_h1_overhead_p95", [])},
        %{name: "H2 Avg", data: Map.get(data, "server_h2_overhead_avg", [])},
        %{name: "H2 P95", data: Map.get(data, "server_h2_overhead_p95", [])}
      ]
      |> Enum.reject(fn s -> s.data == [] end)

    # Blue tones for H1, green tones for H2
    colors = ["#3B82F6", "#93C5FD", "#10B981", "#6EE7B7"]
    {series, Enum.take(colors, length(series))}
  end

  # Proxy-node charts. `metrics` is one of the `@node_*_chart_metrics` lists.
  # With one combo every metric is a series; with several only
  # the headline is drawn per combo, as the response-time chart does with Avg,
  # so the line count stays one per combo.
  defp build_node_chart_data([], _multi?, _all_data, _metrics), do: {[], []}

  defp build_node_chart_data(
         [{proto, scenario, payload, mix}],
         false = _multi?,
         all_data,
         metrics
       ) do
    series =
      Enum.map(metrics, fn {metric_name, label} ->
        %{name: label, data: Map.get(all_data, {metric_name, scenario, proto, payload, mix}, [])}
      end)

    {series, Enum.take(["#3B82F6", "#10B981", "#8B5CF6"], length(series))}
  end

  defp build_node_chart_data(combos, true = _multi?, all_data, [{metric_name, _label} | _]) do
    series =
      combos
      |> Enum.map(fn {proto, scenario, payload, mix} ->
        %{
          name: combo_label(proto, scenario, payload, mix),
          data: Map.get(all_data, {metric_name, scenario, proto, payload, mix}, [])
        }
      end)
      |> Enum.reject(fn s -> s.data == [] end)

    {series, series_colors(length(series))}
  end

  defp build_paired_chart_data([], _multi?, _all_data, _primary, _secondary, _show_direct),
    do: {[], []}

  defp build_paired_chart_data(
         [{proto, scenario, payload, mix}],
         false = _multi?,
         all_data,
         primary,
         secondary,
         show_direct
       ) do
    series =
      [%{name: "Proxy", data: Map.get(all_data, {primary, scenario, proto, payload, mix}, [])}] ++
        if(show_direct,
          do: [
            %{
              name: "Direct",
              data: Map.get(all_data, {secondary, scenario, proto, payload, mix}, [])
            }
          ],
          else: []
        )

    colors = if show_direct, do: ["#3B82F6", "#10B981"], else: ["#3B82F6"]
    {series, colors}
  end

  defp build_paired_chart_data(combos, true = _multi?, all_data, primary, secondary, show_direct) do
    series =
      combos
      |> Enum.flat_map(fn {proto, scenario, payload, mix} ->
        label = combo_label(proto, scenario, payload, mix)

        [
          %{
            name: "#{label} Proxy",
            data: Map.get(all_data, {primary, scenario, proto, payload, mix}, [])
          }
        ] ++
          if(show_direct,
            do: [
              %{
                name: "#{label} Direct",
                data: Map.get(all_data, {secondary, scenario, proto, payload, mix}, [])
              }
            ],
            else: []
          )
      end)
      |> Enum.reject(fn s -> s.data == [] end)

    {series, series_colors(length(series))}
  end

  defp combo_label(protocol, scenario_number, payload, {mix, axes}) do
    label = Map.get(@scenario_labels, scenario_number, "S#{scenario_number}")

    base =
      if payload != "small" do
        "#{protocol}/#{label}/#{payload}"
      else
        "#{protocol}/#{label}"
      end

    base = if mix != "get", do: "#{base}/#{String.upcase(mix)}", else: base
    if axes, do: "#{base} (#{axes})", else: base
  end

  defp series_colors(count) do
    @chart_colors
    |> Stream.cycle()
    |> Enum.take(count)
  end

  # Returns {from_cutoff, to_cutoff} for time range filtering
  # from/to are DateTime or nil (nil means unbounded)
  defp time_range_bounds(socket), do: range_bounds(socket.assigns)

  # The page's time range as Search reads it from a URL, with the bounds it
  # covers, for the run links (`ExchangeLink.build/5`): a link keeps the
  # range the reader chose when it holds the run. nil without a range.
  defp search_range(assigns) do
    params =
      case assigns.time_range do
        "custom" ->
          [
            {"time_range", "custom"},
            {"date_from", assigns.date_from},
            {"date_to", assigns.date_to}
          ]

        range when range in [nil, ""] ->
          []

        range ->
          case Periods.to_param(assigns.time_anchor) do
            nil -> [{"time_range", range}]
            at -> [{"time_range", range}, {"time_at", at}]
          end
      end

    {from, to} = range_bounds(assigns)
    %{params: params, from: from, to: to}
  end

  defp range_bounds(assigns) do
    case assigns.time_range do
      # The shared parser, because this page's own copy required seconds: the
      # `datetime-local` inputs, the page's own default range and the chart
      # zoom all produce "2026-02-23T14:30", so both ends parsed to nil and a
      # custom range removed the time bound altogether.
      "custom" ->
        {DatetimeHelpers.parse_datetime(assigns.date_from, assigns.timezone),
         DatetimeHelpers.parse_datetime(assigns.date_to, assigns.timezone)}

      "" ->
        {nil, nil}

      nil ->
        {nil, nil}

      time_range ->
        case {Periods.range_value(time_range), assigns.time_anchor} do
          {nil, _anchor} ->
            {nil, nil}

          {range, nil} ->
            {Periods.range_from(range, assigns.timezone, DateTime.utc_now()), nil}

          {range, anchor} ->
            Periods.bounds(range, anchor, assigns.timezone, nil)
        end
    end
  end

  defp maybe_filter_time_range(query, {nil, nil}, _field), do: query

  defp maybe_filter_time_range(query, {from, nil}, :started_at) do
    Ash.Query.filter(query, started_at >= ^from)
  end

  defp maybe_filter_time_range(query, {nil, to}, :started_at) do
    Ash.Query.filter(query, started_at <= ^to)
  end

  defp maybe_filter_time_range(query, {from, to}, :started_at) do
    Ash.Query.filter(query, started_at >= ^from and started_at <= ^to)
  end

  defp maybe_filter_time_range(query, {from, nil}, :inserted_at) do
    Ash.Query.filter(query, inserted_at >= ^from)
  end

  defp maybe_filter_time_range(query, {nil, to}, :inserted_at) do
    Ash.Query.filter(query, inserted_at <= ^to)
  end

  defp maybe_filter_time_range(query, {from, to}, :inserted_at) do
    Ash.Query.filter(query, inserted_at >= ^from and inserted_at <= ^to)
  end

  # Filter metrics by their parent test_run's started_at (for chart consistency)
  defp maybe_filter_time_range(query, {from, nil}, :test_run_started_at) do
    Ash.Query.filter(query, test_run.started_at >= ^from)
  end

  defp maybe_filter_time_range(query, {nil, to}, :test_run_started_at) do
    Ash.Query.filter(query, test_run.started_at <= ^to)
  end

  defp maybe_filter_time_range(query, {from, to}, :test_run_started_at) do
    Ash.Query.filter(query, test_run.started_at >= ^from and test_run.started_at <= ^to)
  end

  # Data queries

  # Returns the page it read as well as the rows: a page past the end reads
  # the last page instead, so a stale link shows runs rather than none.
  defp get_runs_with_count(filters, page, actor, bounds, tab_type) do
    base_query =
      TestRun
      |> apply_filters(filters, tab_type)
      |> maybe_filter_type(tab_type)
      |> maybe_filter_time_range(bounds, :inserted_at)

    total =
      case Ash.count(base_query, actor: actor) do
        {:ok, count} ->
          count

        {:error, error} ->
          Logger.error("Observatory: failed to count runs: #{inspect(error)}")
          0
      end

    page = min(page, max(ceil(total / @page_size), 1))

    runs =
      case base_query
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.Query.limit(@page_size)
           |> Ash.Query.offset((page - 1) * @page_size)
           |> Ash.Query.load(:schedule)
           |> Ash.read(actor: actor) do
        {:ok, results} ->
          attach_load_stats(results)

        {:error, error} ->
          Logger.error("Observatory: failed to load runs: #{inspect(error)}")
          []
      end

    {runs, total, page}
  end

  defp attach_load_stats(runs) do
    load_run_ids =
      runs
      |> Enum.filter(&(&1.type == :load))
      |> Enum.map(& &1.id)

    if load_run_ids == [] do
      runs
    else
      stats_by_id = compute_load_run_stats(load_run_ids)

      Enum.map(runs, fn run ->
        case Map.get(stats_by_id, run.id) do
          nil -> run
          stats -> Map.merge(run, stats)
        end
      end)
    end
  end

  # Raw SQL for performance: aggregate query across many run_ids.
  # This bypasses Ash policies but is only used for display-level read access
  # and the run_ids are already filtered through Ash above.
  defp compute_load_run_stats(run_ids) do
    # Convert string UUIDs to raw binary for Postgrex
    binary_ids = Enum.map(run_ids, fn id -> Ecto.UUID.dump!(id) end)
    # $1 = overload threshold, $2..$N = run IDs
    id_placeholders = Enum.map_join(1..length(binary_ids), ", ", fn i -> "$#{i + 1}" end)

    query = """
    SELECT test_run_id,
           -- MIN = worst-case (floor) pass rate across scenarios in each group.
           -- A run where scenarios 1-3 hit 100% but scenario 4 hits 95% shows 95%.
           MIN(CASE WHEN metric_name = 'success_rate' AND scenario_number < $1 THEN value END) as nominal_success_rate,
           MIN(CASE WHEN metric_name = 'success_rate' AND scenario_number >= $1 THEN value END) as overload_success_rate,
           AVG(CASE WHEN metric_name = 'throughput' THEN value END) as avg_throughput,
           MAX(CASE WHEN metric_name = 'throughput' THEN value END) as max_throughput,
           AVG(CASE WHEN metric_name = 'avg_response_time' THEN value END) as avg_response_ms,
           MIN(CASE WHEN metric_name = 'min_response_time' THEN value END) as min_response_ms,
           MAX(CASE WHEN metric_name = 'max_response_time' THEN value END) as max_response_ms,
           AVG(CASE WHEN metric_name = 'node_reductions_per_request_settled' AND scenario_number = #{@run_list_reductions_scenario} THEN value END) as reductions_settled,
           AVG(CASE WHEN metric_name = 'node_reductions_per_request' AND scenario_number = #{@run_list_reductions_scenario} THEN value END) as reductions
    FROM observatory_performance_metrics
    WHERE metric_name IN ('success_rate', 'throughput', 'avg_response_time', 'min_response_time', 'max_response_time',
                          'node_reductions_per_request_settled', 'node_reductions_per_request')
      AND test_run_id IN (#{id_placeholders})
    GROUP BY test_run_id
    """

    case ReactiveProxy.Repo.query(query, [@overload_scenario_threshold | binary_ids]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [
                           id,
                           nominal_rate,
                           overload_rate,
                           avg_tp,
                           max_tp,
                           avg_resp,
                           min_resp,
                           max_resp,
                           reductions_settled,
                           reductions
                         ] ->
          stats =
            %{}
            |> maybe_put(:nominal_success_rate, nominal_rate, &Float.round(&1, 1))
            |> maybe_put(:overload_success_rate, overload_rate, &Float.round(&1, 1))
            |> maybe_put(:avg_throughput, avg_tp, &Float.round(&1, 1))
            |> maybe_put(:max_throughput, max_tp, &Float.round(&1, 1))
            |> maybe_put(:avg_response_ms, avg_resp, &round/1)
            |> maybe_put(:min_response_ms, min_resp, &round/1)
            |> maybe_put(:max_response_ms, max_resp, &round/1)
            # Including clean-up when the run has it; runs before the settled
            # figure existed only have the one that stops at the last response
            |> maybe_put(:reductions_per_request, reductions_settled || reductions, &round/1)
            |> maybe_put(:reductions_settled?, reductions_settled || reductions, fn _ ->
              reductions_settled != nil
            end)

          {Ecto.UUID.load!(id), stats}
        end)

      {:error, error} ->
        Logger.error("Failed to compute load run stats: #{inspect(error)}")
        %{}
    end
  end

  # Reductions per request for the run list in thousands ("24.2", the
  # template adds the "k") so the column stays narrow; the exact figure is in
  # the cell's title.
  defp format_reductions(reds) when reds >= 1000,
    do: :erlang.float_to_binary(reds / 1000, decimals: 1)

  defp format_reductions(reds), do: Integer.to_string(reds)

  defp maybe_put(map, _key, nil, _formatter), do: map
  defp maybe_put(map, key, value, formatter), do: Map.put(map, key, formatter.(value))

  defp apply_filters(query, filters, tab_type) do
    query
    # Hide parent wrapper rows (load runs with no protocol): internal
    # orchestrator records that group per-protocol child runs.
    #
    # ⚠️ Except while they are PENDING. A queued load run has no children yet —
    # the wrapper IS the run as far as the operator is concerned — so hiding it
    # left the list saying "Showing 0 runs" next to an "Abort queued (1)"
    # button. Once it starts, its per-protocol children carry the information
    # and the wrapper goes back to being invisible.
    #
    # Keep in sync with wrapper_run?/1, which the PubSub live-update path uses.
    |> Ash.Query.filter(
      not (type == :load and (is_nil(protocol) or protocol == "") and status != :pending)
    )
    |> maybe_filter_status(filters["status"])
    |> maybe_filter_target(filters["target"])
    |> maybe_filter_run_id(filters["run_id"])
    |> then(fn q ->
      # Payload and protocol filters are load-test-only concepts, and the
      # suite filter is conformance-only. System tests have nil
      # payload/protocol; conformance runs carry the suite id in `protocol`
      # (hence the suite filter's own key — the load protocol names and the
      # suite ids are different vocabularies over the same column).
      case tab_type do
        "conformance" ->
          maybe_filter_suite(q, filters["suite"])

        type when type in ["system", "download"] ->
          q

        _ ->
          q
          |> maybe_filter_payload(filters["payload"])
          |> maybe_filter_protocol(filters["protocol"])
          |> PipelineAxes.filter_runs(filters["door"], filters["profile"], filters["mode"])
      end
    end)
  end

  defp maybe_filter_type(query, nil), do: query
  defp maybe_filter_type(query, ""), do: query

  @valid_types ~w(system load conformance download)
  defp maybe_filter_type(query, type) when type in @valid_types do
    type = String.to_existing_atom(type)
    Ash.Query.filter(query, type == ^type)
  end

  defp maybe_filter_type(query, _type), do: query

  defp maybe_filter_status(query, nil), do: query
  defp maybe_filter_status(query, ""), do: query

  @valid_statuses ~w(passed failed error running pending cancelled)
  defp maybe_filter_status(query, status) when status in @valid_statuses do
    status = String.to_existing_atom(status)
    Ash.Query.filter(query, status == ^status)
  end

  defp maybe_filter_status(query, _status), do: query

  defp maybe_filter_payload(query, nil), do: query
  defp maybe_filter_payload(query, ""), do: query

  defp maybe_filter_payload(query, payload) when payload in @valid_payloads do
    Ash.Query.filter(query, payload == ^payload)
  end

  defp maybe_filter_payload(query, _payload), do: query

  # Target filter matches on the run's stored snapshot name (not target_id),
  # so history from deleted or since-renamed targets remains filterable.
  # The sentinel matches runs without a snapshot (pre-027 rows).
  defp maybe_filter_target(query, nil), do: query
  defp maybe_filter_target(query, ""), do: query

  defp maybe_filter_target(query, @no_target_sentinel) do
    Ash.Query.filter(query, fragment("(config->'target_snapshot'->>'name') IS NULL"))
  end

  defp maybe_filter_target(query, name) when is_binary(name) do
    Ash.Query.filter(query, fragment("(config->'target_snapshot'->>'name') = ?", ^name))
  end

  # Run id, so a `x-load-test-run-id` value read off a request header (or a
  # run link pasted from somewhere else) finds the run that produced it.
  # A full uuid matches exactly; anything shorter matches as a prefix, which
  # is what makes the first block of an id enough to type. Applies on every
  # tab — an id identifies a run whatever its type.
  #
  # Both branches are case-insensitive, and have to be: `Ecto.UUID.cast/1`
  # normalises an uppercase uuid to the lowercase canonical form before the
  # `==`, so a full id pasted in either casing matches. A stored id is always
  # lowercase and `CAST(uuid AS TEXT)` yields lowercase, so a case-SENSITIVE
  # prefix would silently miss the shorter form of the very string the full
  # path accepts. `ILIKE` is also what `Search.FieldOps.apply_uuid_field/5` uses
  # for uuid prefix matching.
  defp maybe_filter_run_id(query, nil), do: query
  defp maybe_filter_run_id(query, ""), do: query

  defp maybe_filter_run_id(query, value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        Ash.Query.filter(query, id == ^uuid)

      :error ->
        prefix = QueryBuilder.escape_like_pattern(value) <> "%"
        Ash.Query.filter(query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^prefix))
    end
  end

  defp maybe_filter_run_id(query, _value), do: query

  defp maybe_filter_protocol(query, nil), do: query
  defp maybe_filter_protocol(query, ""), do: query

  defp maybe_filter_protocol(query, protocol) when protocol in @load_test_protocols do
    Ash.Query.filter(query, protocol == ^protocol)
  end

  defp maybe_filter_protocol(query, _protocol), do: query

  defp maybe_filter_suite(query, nil), do: query
  defp maybe_filter_suite(query, ""), do: query

  defp maybe_filter_suite(query, suite) when is_binary(suite) do
    if ReactiveProxy.Conformance.valid_suite?(suite) do
      Ash.Query.filter(query, protocol == ^suite)
    else
      query
    end
  end

  defp maybe_filter_suite(query, _suite), do: query

  defp count_active_filters(filters) do
    Enum.count(filters, fn {_k, v} -> v != "" and not is_nil(v) end)
  end

  # Distinct target-snapshot names present in run history — self-maintaining
  # filter options that keep deleted/renamed targets' history filterable.
  # Raw SQL for the jsonb DISTINCT; display-level read only (same precedent
  # as compute_load_run_stats).
  defp target_filter_select_options(names) do
    [{"All Targets", ""}] ++
      Enum.map(names, fn name -> {name, name} end) ++
      [{"(no target)", @no_target_sentinel}]
  end

  defp list_target_filter_options do
    query =
      "SELECT DISTINCT config->'target_snapshot'->>'name' FROM observatory_test_runs " <>
        "WHERE config->'target_snapshot'->>'name' IS NOT NULL ORDER BY 1"

    case ReactiveProxy.Repo.query(query, []) do
      {:ok, %{rows: rows}} ->
        for [name] <- rows, is_binary(name), do: name

      {:error, error} ->
        Logger.error("Observatory: failed to load target filter options: #{inspect(error)}")
        []
    end
  end

  defp get_run_by_id(id, actor) do
    case Ash.get(TestRun, id, actor: actor, load: [:schedule]) do
      {:ok, run} ->
        [run] |> attach_load_stats() |> List.first()

      {:error, error} ->
        Logger.error("Observatory: failed to get run #{id}: #{inspect(error)}")
        nil
    end
  end

  # Whether a run announced over PubSub belongs in the list as it is now.
  defp run_in_view?(run, socket) do
    %{filters: filters, active_tab: active_tab} = socket.assigns
    run_passes_filters?(run, filters, active_tab, time_range_bounds(socket))
  end

  # Mirrors `get_runs_with_count/5`: `apply_filters/3`, the tab's type and
  # the time range. `bounds` is REQUIRED, from `time_range_bounds/1`, so a new
  # call site cannot skip the window — without it a custom range that had
  # already ended still took every new run.
  defp run_passes_filters?(run, filters, active_tab, bounds) do
    not wrapper_run?(run) and
      run.type == String.to_atom(active_tab) and
      within_time_bounds?(run.inserted_at, bounds) and
      run_id_filter_matches?(filters["run_id"], run.id) and
      filter_matches?(filters["status"], run.status) and
      target_filter_matches?(filters["target"], run_target_name(run)) and
      tab_filters_match?(run, filters, active_tab)
  end

  # The filters only some tabs have, as `apply_filters/3` applies them: payload
  # and protocol are load-test concepts, and the suite lives in the
  # conformance run's `protocol`.
  defp tab_filters_match?(run, filters, "load") do
    filter_matches?(filters["payload"], run.payload) and
      filter_matches?(filters["protocol"], run.protocol) and
      PipelineAxes.run_matches?(run, filters["door"], filters["profile"], filters["mode"])
  end

  defp tab_filters_match?(run, filters, "conformance"),
    do: filter_matches?(filters["suite"], run.protocol)

  defp tab_filters_match?(_run, _filters, _system_or_download), do: true

  @doc false
  # What a run row calls itself: `{label, note}`, where the note is the
  # "(+N more)" suffix for a run that stands for several.
  #
  # Every type has the same problem in a different shape — a row that
  # represents more than itself, and must not read as a single thing:
  #
  #   * a LOAD wrapper has no protocol yet (its per-protocol children do not
  #     exist), so it names the first protocol it was asked for;
  #   * a CONFORMANCE batch creates each suite's run only when the previous
  #     finishes, so its row shows the first suite;
  #   * a SYSTEM run names the first of the files it was told to run.
  #
  # ⚠️ Everything here comes from what `PullWorker` recorded on the ROW. When
  # the request is not on the row the label claims nothing rather than
  # guessing — an earlier version told an operator "all protocols" about a
  # two-protocol run.
  defp run_label(run, "load") do
    case run.protocol do
      protocol when is_binary(protocol) and protocol != "" -> {protocol, nil}
      _wrapper -> labelled(config_list(run, "protocols"), "Queued run")
    end
  end

  defp run_label(run, "conformance") do
    {run.protocol || "Queued run", batch_note(run, config_list(run, "suites"))}
  end

  defp run_label(run, "download"), do: {run.protocol || "Queued run", download_batch_note(run)}

  defp run_label(run, _system) do
    case config_list(run, "test_files") do
      [] -> {"System", nil}
      files -> labelled(files, "System")
    end
  end

  defp labelled([], fallback), do: {fallback, nil}
  defp labelled([only], _fallback), do: {label_of(only), nil}
  defp labelled([first | rest], _fallback), do: {label_of(first), "(+#{length(rest)} more)"}

  # Test files are paths; the basename is what identifies them in a narrow
  # column. Protocols and suites are already short names.
  defp label_of(value), do: Path.basename(to_string(value))

  # A batch's later runs do not exist until the current one finishes, so the
  # note is shown while the run is unfinished and dropped afterwards — by then
  # the siblings have rows of their own and repeating "+N more" is noise.
  defp batch_note(%{status: status}, [_, _ | rest]) when status in [:pending, :running],
    do: "(+#{length(rest) + 1} more)"

  defp batch_note(_run, _suites), do: nil

  # A download run asked for "both" protocols runs http1 first and chains
  # http2 when it finishes, so its row stands for two runs. `config["protocol"]`
  # is the REQUEST ("both"); the follow-on's own config carries its single
  # protocol, so it never draws a note.
  defp download_batch_note(%{status: status, config: %{"protocol" => "both"}})
       when status in [:pending, :running],
       do: "(+1 more)"

  defp download_batch_note(_run), do: nil

  defp config_list(%{config: %{} = config}, key) do
    case Map.get(config, key) do
      list when is_list(list) -> list
      _other -> []
    end
  end

  defp config_list(_run, _key), do: []

  # Figures a download run stored under config["download"] (037). Nil for a
  # run that never produced a report — the column then renders an em dash
  # rather than a confident zero.
  defp download_figure(%{config: %{"download" => %{} = download}}, path),
    do: get_in(download, path)

  defp download_figure(_run, _path), do: nil

  defp download_matching(run), do: download_figure(run, ["summary", "matching_files"]) || 0

  defp format_download_ms(nil), do: "—"
  defp format_download_ms(ms) when ms < 1000, do: "#{ms} ms"
  defp format_download_ms(ms), do: "#{Float.round(ms / 1000, 1)} s"

  defp format_overhead(pct) when is_number(pct) do
    # The sign is the point: a negative overhead means the proxied resolution
    # beat the direct one, which is real and worth seeing.
    sign = if pct > 0, do: "+", else: ""
    "#{sign}#{:erlang.float_to_binary(pct / 1, decimals: 1)}%"
  end

  defp format_overhead(_pct), do: "—"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)} GB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp format_bytes(_bytes), do: "—"

  # Counts of new/fixed failures from a conformance run's stored diff, or nil.
  defp conformance_diff(run), do: ConformanceComponents.diff_counts(run)

  defp target_filter_matches?(nil, _name), do: true
  defp target_filter_matches?("", _name), do: true
  defp target_filter_matches?(@no_target_sentinel, name), do: is_nil(name)
  defp target_filter_matches?(filter, name), do: name == filter

  # A queued load wrapper is shown (see apply_filters/3); every other wrapper
  # is an orchestrator record the UI hides.
  defp wrapper_run?(%{type: :load, protocol: nil, status: :pending}), do: false
  defp wrapper_run?(%{type: :load, protocol: "", status: :pending}), do: false
  defp wrapper_run?(%{type: :load, protocol: nil}), do: true
  defp wrapper_run?(%{type: :load, protocol: ""}), do: true
  defp wrapper_run?(_), do: false

  defp within_time_bounds?(_at, {nil, nil}), do: true

  defp within_time_bounds?(at, {from, to}) do
    (is_nil(from) or DateTime.compare(at, from) != :lt) and
      (is_nil(to) or DateTime.compare(at, to) != :gt)
  end

  # Same two branches as `maybe_filter_run_id/2`: a whole uuid matches
  # exactly (Ecto.UUID.cast/1 lowercases it), anything shorter is a
  # case-insensitive prefix. A stored id is always lowercase.
  defp run_id_filter_matches?(filter, _id) when filter in [nil, ""], do: true

  defp run_id_filter_matches?(filter, id) do
    case Ecto.UUID.cast(filter) do
      {:ok, uuid} -> id == uuid
      :error -> String.starts_with?(id, String.downcase(filter))
    end
  end

  defp filter_matches?(nil, _value), do: true
  defp filter_matches?("", _value), do: true
  defp filter_matches?(filter, value), do: to_string(value) == filter

  defp count_filtered_runs(filters, actor, tab_type, bounds) do
    case TestRun
         |> apply_filters(filters, tab_type)
         |> maybe_filter_type(tab_type)
         |> maybe_filter_time_range(bounds, :inserted_at)
         |> Ash.count(actor: actor) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("Observatory: failed to count filtered runs: #{inspect(error)}")
        0
    end
  end

  # URL state helpers

  defp validated_param(nil, _valid_values, default), do: default

  defp validated_param(val, valid_values, default) do
    if val in valid_values, do: val, else: default
  end

  # Multi-select param parsing: "all" or nil → all values, "none" → empty, "a,b,c" → filtered
  defp parse_multi_select(nil, _valid_values), do: []
  defp parse_multi_select("all", valid_values), do: valid_values
  defp parse_multi_select("none", _valid_values), do: []

  defp parse_multi_select(param, valid_values) do
    param
    |> String.split(",")
    |> Enum.filter(&(&1 in valid_values))
  end

  # Serialize selected list back to URL param: all → "all", none → "none", subset → "a,b,c"
  defp serialize_multi_select([], _all_values), do: "none"

  defp serialize_multi_select(selected, all_values) do
    if Enum.sort(selected) == Enum.sort(all_values) do
      "all"
    else
      Enum.join(selected, ",")
    end
  end

  defp toggle_in_list(list, item) do
    if item in list do
      case List.delete(list, item) do
        # Prevent empty selection - at least one must remain
        [] -> list
        remaining -> remaining
      end
    else
      list ++ [item]
    end
  end

  # Every key `build_url_params/2` writes below. A filter missing here is
  # NOT simply absent from the URL: it survives on `passthrough` as the raw
  # `params` value the browser sent, so the parsed-and-validated value is
  # discarded and every later patch re-sends the raw one. `filter_suite` and
  # `filter_run_id` were both passed to `build_url_params/2` and dropped —
  # the run id visibly so, keeping the untrimmed text of a pasted header
  # value in the URL while the query and the input used the trimmed one.
  @observatory_params ~w(tab time_range date_from date_to time_at protocol scenario payload method trend_door trend_profile trend_mode trends_collapsed filters_collapsed filter_status filter_payload filter_protocol filter_door filter_profile filter_mode filter_suite filter_target filter_run_id show_direct page)

  defp build_url_params(params, values) do
    observatory = %{
      "tab" => values.tab,
      "time_range" => values.time_range,
      "date_from" => values.date_from,
      "date_to" => values.date_to,
      "time_at" => values.time_at,
      "protocol" => values.protocol,
      "scenario" => values.scenario,
      "payload" => values.payload,
      "method" => values.method,
      "trend_door" => values.trend_door,
      "trend_profile" => values.trend_profile,
      "trend_mode" => values.trend_mode,
      "trends_collapsed" => to_string(values.trends_collapsed),
      "filters_collapsed" => to_string(values.filters_collapsed),
      "filter_status" => values.filter_status,
      "filter_payload" => values.filter_payload,
      "filter_protocol" => values.filter_protocol,
      "filter_door" => values.filter_door,
      "filter_profile" => values.filter_profile,
      "filter_mode" => values.filter_mode,
      "filter_suite" => values.filter_suite,
      "filter_target" => values.filter_target,
      "filter_run_id" => values.filter_run_id,
      "show_direct" => to_string(values.show_direct),
      "page" => to_string(values.page)
    }

    # Preserve all non-observatory params (tenant_id, etc.) from the URL
    passthrough =
      params
      |> Map.drop(@observatory_params)
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()

    Map.merge(passthrough, observatory)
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
      |> Map.new()

    if map_size(clean_params) > 0 do
      "/observatory?" <> SafeParams.encode_query(clean_params)
    else
      "/observatory"
    end
  end

  # Renders the "Filter HTTP exchanges by this run" link, or a disabled
  # placeholder when the target tenant id couldn't be resolved (e.g. fresh
  # dev DB without seeds). The placeholder is shown deliberately so we
  # don't silently navigate the user into the wrong tenant's exchanges.
  attr :run, :map, required: true
  attr :tenant_id, :any, required: true
  attr :timezone, :string, required: true
  attr :header_name, :string, required: true
  attr :tenant_name, :string, required: true

  attr :search_range, :map,
    default: nil,
    doc: "this page's time range for Search (`search_range/1`), kept when it holds the run"

  defp exchange_filter_link(%{tenant_id: tid} = assigns) when tid in [nil, ""] do
    ~H"""
    <div
      class="pt-1 text-xs text-gray-600 dark:text-gray-300"
      title={"Cannot link to exchanges — '#{@tenant_name}' tenant not found in this environment"}
    >
      Filter HTTP exchanges by this run (unavailable — '{@tenant_name}' tenant missing)
    </div>
    """
  end

  defp exchange_filter_link(assigns) do
    ~H"""
    <div class="pt-1">
      <.link
        navigate={ExchangeLink.build(@run, @tenant_id, @timezone, @header_name, @search_range)}
        class="text-xs text-blue-600 dark:text-blue-400 hover:underline"
      >
        Filter HTTP exchanges by this run →
      </.link>
    </div>
    """
  end

  # Look up tenant ids for a list of names in a single Ash read. Returns
  # a `%{name => id}` map; missing tenants simply don't appear in the
  # result. Called from :load_deferred_state so the synchronous Ash
  # query doesn't block the LiveView's first paint.
  defp lookup_tenant_ids_by_name(names) do
    case ReactiveProxy.Accounts.Tenant
         |> Ash.Query.filter(name in ^names)
         |> Ash.Query.select([:id, :name])
         |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, tenants} -> Map.new(tenants, fn t -> {t.name, t.id} end)
      _ -> %{}
    end
  end
end
