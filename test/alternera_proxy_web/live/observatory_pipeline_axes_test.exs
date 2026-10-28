defmodule AlterneraProxyWeb.ObservatoryPipelineAxesTest do
  @moduledoc """
  The pipeline axes of a load run (047: door, pipeline_profile,
  pipeline_mode) on the Observatory: the run-list filters, the axes badge on
  a run row, and which runs the load trends draw.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.{PerformanceMetric, TestRun}

  @actor AlterneraProxy.SystemActor.new()

  setup %{conn: conn} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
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

  describe "run list" do
    setup do
      plain = load_run(%{}, 100.0)

      json =
        load_run(
          %{door: "reverse", pipeline_profile: "transform:full", pipeline_mode: "compiled"},
          200.0
        )

      headers =
        load_run(
          %{door: "forward", pipeline_profile: "headers", pipeline_mode: "interpreted"},
          300.0
        )

      %{plain: plain, json: json, headers: headers}
    end

    test "a pipeline run row shows its axes, a plain run row none", ctx do
      {:ok, view, _html} = live(ctx.conn, "/observatory?tab=load")

      assert has_element?(
               view,
               "#run-axes-#{ctx.json.id}",
               "transform:full · reverse · compiled"
             )

      assert has_element?(view, "#run-axes-#{ctx.headers.id}", "headers · forward · interpreted")
      refute has_element?(view, "#run-axes-#{ctx.plain.id}")
    end

    test "the run page and Compare name the axes of a pipeline run", ctx do
      {:ok, show, _html} = live(ctx.conn, "/observatory/runs/#{ctx.json.id}")
      assert has_element?(show, "#run-pipeline-axes", "transform:full · reverse · compiled")

      {:ok, plain_show, _html} = live(ctx.conn, "/observatory/runs/#{ctx.plain.id}")
      refute has_element?(plain_show, "#run-pipeline-axes")

      {:ok, compare, _html} =
        live(ctx.conn, "/observatory/compare?run1=#{ctx.plain.id}&run2=#{ctx.json.id}")

      assert has_element?(compare, "#compare-axes-#{ctx.json.id}", "transform:full")
      refute has_element?(compare, "#compare-axes-#{ctx.plain.id}")
    end

    test "the profile filter lists only matching runs", ctx do
      {:ok, view, html} = live(ctx.conn, "/observatory?tab=load")

      assert html =~ ctx.plain.id
      assert html =~ ctx.json.id
      assert html =~ ctx.headers.id

      filtered =
        render_change(view, "update_filters", %{"filters" => %{"profile" => "transform:full"}})

      assert filtered =~ ctx.json.id
      refute filtered =~ ctx.plain.id
      refute filtered =~ ctx.headers.id
      assert_patch(view)
    end

    test "door and mode filters round-trip through the URL", ctx do
      {:ok, view, html} =
        live(ctx.conn, "/observatory?tab=load&filter_door=forward&filter_mode=interpreted")

      assert html =~ ctx.headers.id
      refute html =~ ctx.json.id
      refute html =~ ctx.plain.id
      assert has_element?(view, "select[name='filters[door]'] option[selected][value='forward']")
    end

    test "an unknown filter value falls back to Any", ctx do
      {:ok, _view, html} = live(ctx.conn, "/observatory?tab=load&filter_profile=bogus")

      assert html =~ ctx.plain.id
      assert html =~ ctx.json.id
      assert html =~ ctx.headers.id
    end
  end

  describe "load trends" do
    setup do
      load_run(%{}, 100.0)

      load_run(
        %{door: "reverse", pipeline_profile: "transform:full", pipeline_mode: "compiled"},
        200.0
      )

      load_run(
        %{door: "forward", pipeline_profile: "headers", pipeline_mode: "compiled"},
        300.0
      )

      :ok
    end

    test "with every axis on Any only runs without pipelines are drawn", %{conn: conn} do
      {:ok, view, _html} =
        live(conn, "/observatory?tab=load&trends_collapsed=false&show_direct=false")

      render(view)

      assert_push_event(view, "observatory:data", %{
        chart_id: "response-time-chart",
        series: [_p50, _p95, %{name: "Avg", data: [%{y: 100.0}]}]
      })
    end

    test "choosing a profile draws only that profile's runs", %{conn: conn} do
      {:ok, view, _html} =
        live(
          conn,
          "/observatory?tab=load&trends_collapsed=false&show_direct=false&trend_profile=transform:full"
        )

      render(view)

      assert has_element?(view, "#trend-profile-transform-full.bg-blue-500")

      assert_push_event(view, "observatory:data", %{
        chart_id: "response-time-chart",
        series: [_p50, _p95, %{name: "Avg", data: [%{y: 200.0}]}]
      })
    end

    test "an axis left on Any splits pipeline runs into one line each", %{conn: conn} do
      {:ok, view, _html} =
        live(conn, "/observatory?tab=load&trends_collapsed=false&show_direct=false")

      render(view)
      view |> element("#trend-mode-compiled") |> render_click()
      render(view)

      # A run another async test completes broadcasts on `observatory:runs`
      # and redraws the trends too, so each pattern names the shape it
      # waits for (`assert_push_event` skips pushes that do not match): the
      # Any view draws P50/P95/Avg, the split two pipeline lines.
      assert_push_event(view, "observatory:init", %{
        chart_id: "response-time-chart",
        series_names: ["P50", "P95", "Avg"]
      })

      assert_push_event(view, "observatory:init", %{
        chart_id: "response-time-chart",
        series_names: [_, _] = names_after_click
      })

      assert Enum.sort(names_after_click) == [
               "http/Light (headers · forward · compiled) Avg",
               "http/Light (transform:full · reverse · compiled) Avg"
             ]
    end
  end

  # A finished `http` load run with `axes` set, carrying an avg response time
  # (and the P50/P95 the single-combo chart draws) for scenario 1 — the
  # protocol, scenario and payload the trends tab selects by default.
  defp load_run(axes, avg) do
    run =
      TestRun.create!(
        Map.merge(%{type: :load, protocol: "http", payload: "small", trigger: :manual}, axes),
        actor: @actor
      )

    {:ok, run} = TestRun.start(run.id, actor: @actor)

    for {name, value} <- [
          {"avg_response_time", avg},
          {"p50_response_time", avg},
          {"p95_response_time", avg}
        ] do
      PerformanceMetric.create!(
        %{
          test_run_id: run.id,
          scenario_number: 1,
          scenario_name: "Light load",
          metric_name: name,
          value: value,
          unit: "us"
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
