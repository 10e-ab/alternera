defmodule AlterneraWeb.ObservatoryNodeMetricsTest do
  @moduledoc """
  The proxy-node (`node_*`) load-test metrics on the four Observatory
  surfaces that show them: the "Proxy node" block of the run detail page, the
  direction colouring of the compare page, the trend charts on the load tab
  and the run list's Red/Req column.

  The observatory feature flag is scoped to the test process (and the
  LiveView it spawns) via `Licensing.put_test_override/2`, so this stays
  async.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Observatory.{PerformanceMetric, TestRun}

  @actor Alternera.SystemActor.new()

  @latency_metrics [
    {"throughput", 5200.0, "req/s"},
    {"direct_throughput", 9100.0, "req/s"},
    {"avg_response_time", 1850.0, "us"},
    {"direct_avg_response_time", 900.0, "us"},
    {"proxy_overhead_pct", 12.5, "%"},
    {"concurrency", 10.0, "connections"}
  ]

  @node_metrics [
    {"node_cpu_us_per_request", 1420.0, "us"},
    {"node_cpu_us_per_request_settled", 1610.0, "us"},
    {"node_reductions_per_request", 17_938.0, "reductions"},
    {"node_reductions_per_request_settled", 18_412.0, "reductions"},
    {"node_cores_busy", 3.4, "cores"},
    {"node_memory_peak_growth", 64.25, "MB"},
    {"node_memory_settled_growth", -32.5, "MB"},
    {"node_max_mailbox", 12.0, "messages"},
    {"node_peak_exchange_queue", 0.0, "rows"}
  ]

  setup %{conn: conn} do
    # A topic no broadcaster uses: a run another test finishes would swap the
    # open charts for the loading text while they reload.
    Alternera.ScopedEnv.put_test_override(
      :observatory_runs_topic,
      "observatory:runs:node-metrics-#{System.unique_integer([:positive])}"
    )

    features = Application.get_env(:alternera, :features, %{})

    Alternera.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    admin =
      create_user(%{
        email: "obs_admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    {:ok, conn: log_in_user(conn, admin)}
  end

  describe "run detail page" do
    test "renders the node metrics in their own block, grouped and labelled", %{conn: conn} do
      run = load_run(@latency_metrics ++ @node_metrics)

      {:ok, view, _html} = live(conn, "/observatory/runs/#{run.id}")

      block = "#proxy-node-metrics-1"
      assert has_element?(view, "#{block} h3", "Proxy node")
      assert has_element?(view, "#{block} th", "CPU")
      assert has_element?(view, "#{block} th", "Memory")
      assert has_element?(view, "#{block} th", "Queues and load")

      assert has_element?(view, "#{block} td", "CPU per request incl. clean-up")
      assert has_element?(view, "#{block} td", "Memory left over after the run")
      assert has_element?(view, "#{block} td", "Deepest mailbox")
      assert has_element?(view, "#{block} td", "Peak recording queue")

      # A negative growth keeps its sign, a whole number carries no ".0", and
      # CPU per request stays in whole microseconds: rounded to "1.42 ms" and
      # "1.61 ms" the two figures lose the percent-level differences they are
      # read for.
      assert has_element?(view, "#{block} td", "-32.5")
      assert has_element?(view, "#{block} td", "17938")
      refute has_element?(view, "#{block} td", "17938.0")
      assert has_element?(view, "#{block} td", "1420")
      assert has_element?(view, "#{block} td", "1610")
      assert has_element?(view, "#{block} td", "µs")
      refute has_element?(view, "#{block} td", "1.61 ms")

      # ...and they are not rows of the proxy-vs-direct table or the summary line
      html = render(view)
      assert length(String.split(html, "Deepest mailbox")) == 2
      assert length(String.split(html, "Cores busy")) == 2
    end

    test "a run without node metrics has no Proxy node block", %{conn: conn} do
      run = load_run(@latency_metrics)

      {:ok, view, html} = live(conn, "/observatory/runs/#{run.id}")

      assert has_element?(view, "td", "Avg Response Time")
      refute has_element?(view, "#proxy-node-metrics-1")
      refute html =~ "Proxy node"
    end
  end

  describe "compare page" do
    test "colours node and overhead metrics by their own direction", %{conn: conn} do
      run_a =
        load_run([
          {"throughput", 5000.0, "req/s"},
          {"proxy_overhead_pct", 10.0, "%"},
          {"node_cpu_us_per_request_settled", 1500.0, "us"},
          {"node_memory_peak_growth", 80.0, "MB"},
          {"node_cores_busy", 3.0, "cores"}
        ])

      run_b =
        load_run([
          {"throughput", 5500.0, "req/s"},
          {"proxy_overhead_pct", 14.0, "%"},
          {"node_cpu_us_per_request_settled", 1700.0, "us"},
          {"node_memory_peak_growth", 60.0, "MB"},
          {"node_cores_busy", 3.6, "cores"}
        ])

      {:ok, view, _html} = live(conn, "/observatory/compare?run1=#{run_a.id}&run2=#{run_b.id}")

      assert has_element?(view, "#metric-delta-1-throughput[data-direction=improved]")
      assert has_element?(view, "#metric-delta-1-proxy_overhead_pct[data-direction=regressed]")

      assert has_element?(
               view,
               "#metric-delta-1-node_cpu_us_per_request_settled[data-direction=regressed]"
             )

      assert has_element?(
               view,
               "#metric-delta-1-node_memory_peak_growth[data-direction=improved]"
             )

      assert has_element?(view, "#metric-delta-1-node_cores_busy[data-direction=neutral]")

      # Same labels as the run detail page
      assert has_element?(
               view,
               "#metric-delta-1-node_cpu_us_per_request_settled td",
               "CPU per request incl. clean-up"
             )
    end
  end

  describe "run list Red/Req column" do
    # Heavy load (scenario 3), not Light: Light spreads the node's background
    # work over 100 requests and overstates the figure.
    test "shows reductions per request at Heavy load, including clean-up", %{conn: conn} do
      run =
        load_run([
          {1, "node_reductions_per_request_settled", 35_000.0, "reductions"},
          {3, "node_reductions_per_request_settled", 24_213.4, "reductions"},
          {3, "node_reductions_per_request", 22_000.0, "reductions"}
        ])

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      cell = "[data-row-id='#{run.id}'] span[title*='reductions per request']"
      assert has_element?(view, "#{cell}[title*='24213 reductions']", "24.2")
      assert has_element?(view, "#{cell}[title*='including clean-up work']")
      refute has_element?(view, cell, "35.0")
      refute has_element?(view, cell, "22.0")
    end

    test "falls back to the figure that stops at the last response", %{conn: conn} do
      run = load_run([{3, "node_reductions_per_request", 22_480.0, "reductions"}])

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      cell = "[data-row-id='#{run.id}'] span[title*='reductions per request']"
      assert has_element?(view, cell, "22.5")
      assert has_element?(view, "#{cell}[title*='until the last response']")
    end

    test "a run without the metric shows no figure", %{conn: conn} do
      run = load_run(@latency_metrics)

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      assert has_element?(view, "[data-row-id='#{run.id}']")
      refute has_element?(view, "[data-row-id='#{run.id}'] span[title*='reductions per request']")
    end
  end

  describe "load trends" do
    test "renders the CPU and memory chart containers and feeds them", %{conn: conn} do
      load_run(@latency_metrics ++ @node_metrics)

      {:ok, view, _html} = live(conn, "/observatory?tab=load&trends_collapsed=false")

      # The charts load in a follow-up message; render/1 waits for it
      render(view)

      assert has_element?(view, "#node-cpu-chart[phx-hook=ObservatoryChart][phx-update=ignore]")

      assert has_element?(
               view,
               "#node-memory-chart[phx-hook=ObservatoryChart][phx-update=ignore]"
             )

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-cpu-chart",
        series_names: ["Including clean-up", "Until the last response"],
        y_fit_data: true
      })

      assert has_element?(
               view,
               "#node-reductions-chart[phx-hook=ObservatoryChart][phx-update=ignore]"
             )

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-reductions-chart",
        series_names: ["Including clean-up", "Until the last response"],
        y_format: "count",
        y_fit_data: true
      })

      assert_push_event(view, "observatory:data", %{
        chart_id: "node-reductions-chart",
        series: [
          %{name: "Including clean-up", data: [%{y: 18_412.0}]},
          %{name: "Until the last response", data: [%{y: 17_938.0}]}
        ]
      })

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-memory-chart",
        series_names: [
          "Highest during the run",
          "Left over after the run",
          "Highest, binaries only"
        ],
        y_allow_negative: true
      })

      assert_push_event(view, "observatory:data", %{
        chart_id: "node-memory-chart",
        series: [_peak, %{name: "Left over after the run", data: [%{y: -32.5}]}, _binary]
      })

      # One combination selected: the text explains the two legend entries.
      assert has_element?(view, "#node-cpu-chart-help", "Until the last response")
      assert has_element?(view, "#node-cpu-chart-help", "Including clean-up")
      assert has_element?(view, "#node-memory-chart-help", "Left over after the run")
      assert has_element?(view, "#node-reductions-chart-help", "Until the last response")
      assert has_element?(view, "#node-reductions-chart-help", "TLS encryption")
    end

    # With several protocol/scenario combinations selected the chart draws ONE
    # figure per combination (CPU including clean-up, highest memory growth)
    # and names the line after the combination alone. The card's text says
    # which figure it is; repeating it in every legend entry made ten entries
    # read "http/Light incl. deferred".
    test "several combinations give one line each, named after the combination", %{conn: conn} do
      load_run(@latency_metrics ++ @node_metrics)

      {:ok, view, _html} = live(conn, "/observatory?tab=load&trends_collapsed=false&scenario=1,2")
      render(view)

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-cpu-chart",
        series_names: ["http/Light"]
      })

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-memory-chart",
        series_names: ["http/Light"]
      })

      # The text describes THIS view: it must not explain legend entries that
      # only exist when a single combination is selected.
      assert has_element?(view, "#node-cpu-chart-help", "One line per protocol and scenario")
      refute has_element?(view, "#node-cpu-chart-help", "Until the last response")
      assert has_element?(view, "#node-memory-chart-help", "One line per protocol and scenario")

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-reductions-chart",
        series_names: ["http/Light"]
      })

      assert has_element?(
               view,
               "#node-reductions-chart-help",
               "One line per protocol and scenario"
             )

      refute has_element?(view, "#node-reductions-chart-help", "Until the last response")
    end

    test "the Show Direct toggle does not change the node charts' series", %{conn: conn} do
      load_run(@latency_metrics ++ @node_metrics)

      {:ok, view, _html} =
        live(conn, "/observatory?tab=load&trends_collapsed=false&show_direct=false")

      render(view)

      assert_push_event(view, "observatory:init", %{
        chart_id: "throughput-chart",
        series_names: ["Proxy"]
      })

      assert_push_event(view, "observatory:init", %{
        chart_id: "node-cpu-chart",
        series_names: ["Including clean-up", "Until the last response"]
      })
    end
  end

  # A finished `http` load run carrying `metrics`: `{name, value, unit}` for
  # scenario 1 — the protocol, scenario and payload the trends tab selects by
  # default — or `{scenario_number, name, value, unit}` for another scenario.
  defp load_run(metrics) do
    run =
      TestRun.create!(
        %{type: :load, protocol: "http", payload: "small", trigger: :manual},
        actor: @actor
      )

    {:ok, run} = TestRun.start(run.id, actor: @actor)

    for metric <- metrics do
      {scenario, name, value, unit} =
        case metric do
          {name, value, unit} -> {1, name, value, unit}
          {_scenario, _name, _value, _unit} = full -> full
        end

      PerformanceMetric.create!(
        %{
          test_run_id: run.id,
          scenario_number: scenario,
          scenario_name: "Scenario #{scenario}",
          metric_name: name,
          value: value,
          unit: unit
        },
        actor: @actor
      )
    end

    TestRun.complete!(
      run.id,
      %{status: :passed, finished_at: DateTime.utc_now(), total_tests: 0},
      actor: @actor
    )
  end
end
