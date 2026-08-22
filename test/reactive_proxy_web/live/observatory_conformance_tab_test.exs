defmodule ReactiveProxyWeb.ObservatoryConformanceTabTest do
  @moduledoc """
  Mount and rendering tests for the Observatory `conformance` tab: the
  trigger dropdown, the run list (case counts + run-to-run diff badge), the
  expanded per-case table, conformance schedules, and the run detail page.

  The observatory feature flag is scoped to the test process (and the
  LiveView it spawns) via `Licensing.put_test_override/2`, so this stays
  async.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Observatory.{Schedule, Target, TestResult, TestRun}

  setup %{conn: conn} do
    features = Application.get_env(:reactive_proxy, :features, %{})

    ReactiveProxy.Licensing.put_test_override(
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

  test "mounts the conformance tab with the trigger button and suite picker", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    assert has_element?(view, "#observatory-tabs button[phx-value-tab=conformance]")
    assert has_element?(view, "#run-conformance-button", "Run Conformance")
    refute has_element?(view, "#conformance-selector")

    view |> element("#run-conformance-button") |> render_click()

    assert has_element?(view, "#conformance-selector")
    assert has_element?(view, "#conformance-suite-h2spec", "h2spec")
    assert has_element?(view, "#conformance-selector", "Runs against the local target")
    assert has_element?(view, "#trigger-conformance-button")

    # Load-test-only trigger surfaces are not shown on this tab
    refute has_element?(view, "button[phx-click=toggle_load_selector]")
    refute has_element?(view, "button[phx-click=toggle_system_selector]")
  end

  test "the picker lists every registered suite", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")
    view |> element("#run-conformance-button") |> render_click()

    for suite <- ReactiveProxy.Conformance.suites() do
      assert has_element?(view, "#conformance-suite-#{suite.id}", suite.name)
    end
  end

  test "the picker names the listener the SELECTED suite connects to", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")
    view |> element("#run-conformance-button") |> render_click()

    assert has_element?(view, "#conformance-selector", "reverse TLS listener")

    view |> element("#conformance-suite-autobahn-server") |> render_click()

    assert has_element?(view, "#conformance-selector", "reverse plain listener")
  end

  test "lists a completed conformance run with case counts and the diff badge", %{conn: conn} do
    run = create_conformance_run!()

    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    assert has_element?(view, "#run-#{run.id}")
    assert has_element?(view, "#run-#{run.id}", "h2spec")
    assert has_element?(view, "#run-#{run.id}", "101/146")
    assert has_element?(view, "#run-#{run.id}", "+1 new")
    assert has_element?(view, "#run-#{run.id}", "−2 fixed")

    # Conformance runs stay off the other tabs
    {:ok, system_view, _html} = live(conn, "/observatory?tab=system")
    refute has_element?(system_view, "#run-#{run.id}")
  end

  test "expanding a run shows the section-grouped case table and the diff block", %{conn: conn} do
    run = create_conformance_run!()

    create_result!(run, %{
      test_file: "http2/5.1/2",
      test_name: "idle: Sends a RST_STREAM frame",
      status: :fail,
      error_message: "expected GOAWAY | got Timeout"
    })

    create_result!(run, %{
      test_file: "generic/1/1",
      test_name: "Sends a client connection preface",
      status: :pass
    })

    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    render_click(view, "toggle_expand", %{"id" => run.id})

    table = "#conformance-cases-#{run.id}"
    assert has_element?(view, table)
    assert has_element?(view, "#{table} tr[data-conformance-section='http2/5.1']")
    assert has_element?(view, "#{table} tr[data-conformance-section='generic/1']")
    assert has_element?(view, table, "http2/5.1/2")
    assert has_element?(view, table, "generic/1/1")
    assert has_element?(view, table, "expected GOAWAY | got Timeout")

    diff = "#conformance-diff-#{run.id}"
    assert has_element?(view, diff, "http2/5.1/2")
    assert has_element?(view, diff, "http2/6.9/2")
    assert has_element?(view, diff, "hpack/4.2/1")
  end

  test "schedule modal offers a suite select for conformance and saves the suite option", %{
    conn: conn
  } do
    target = create_target!(%{name: "Local", is_local: true})

    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-schedule-button") |> render_click()
    assert has_element?(view, "#schedule-form")
    refute has_element?(view, "#schedule_suite")

    view
    |> element("#schedule-form")
    |> render_change(%{"schedule" => %{"test_type" => "conformance"}})

    assert has_element?(view, "#schedule_suite")
    assert has_element?(view, "#schedule_suite option[value=h2spec]")

    view
    |> element("#schedule-form")
    |> render_submit(%{
      "schedule" => %{
        "name" => "Nightly h2spec",
        "cron_schedule" => "0 3 * * *",
        "test_type" => "conformance",
        "target_id" => target.id,
        "suite" => "h2spec",
        "enabled" => "true"
      }
    })

    refute has_element?(view, "#schedule-form")

    assert [schedule] =
             Schedule
             |> Ash.read!(authorize?: false)
             |> Enum.filter(&(&1.name == "Nightly h2spec"))

    assert schedule.test_type == :conformance
    assert schedule.options == %{"suite" => "h2spec"}
    assert has_element?(view, "#observatory-schedules", "conformance")
  end

  test "run detail page renders the diff block and the case table", %{conn: conn} do
    run = create_conformance_run!()

    create_result!(run, %{
      test_file: "http2/5.1/2",
      test_name: "idle: Sends a RST_STREAM frame",
      status: :fail,
      error_message: "expected GOAWAY | got Timeout"
    })

    create_result!(run, %{test_file: "generic/1/1", test_name: "preface", status: :pass})

    {:ok, view, _html} = live(conn, "/observatory/runs/#{run.id}")

    assert has_element?(view, "h1", "Conformance Test Run")
    assert has_element?(view, "h1", "h2spec")
    assert has_element?(view, "#conformance-diff", "http2/6.9/2")
    assert has_element?(view, "#conformance-diff", "hpack/4.2/1")
    assert has_element?(view, "#conformance-cases tr[data-conformance-section='http2/5.1']")
    assert has_element?(view, "#conformance-cases", "expected GOAWAY | got Timeout")
    assert has_element?(view, "#conformance-cases", "generic/1/1")
  end

  defp create_conformance_run!(diff \\ default_diff()) do
    actor = ReactiveProxy.SystemActor.new()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    run =
      TestRun.create!(
        %{
          type: :conformance,
          protocol: "h2spec",
          trigger: :manual,
          config: %{"suite" => "h2spec"}
        },
        actor: actor
      )

    {:ok, run} = TestRun.start(run.id, actor: actor)

    TestRun.complete!(
      run.id,
      %{
        status: :failed,
        finished_at: now,
        total_tests: 147,
        passed_count: 101,
        failed_count: 45,
        skipped_count: 1,
        failure_summary: "45 failing case(s) (+1 new, −2 fixed)",
        config: %{"suite" => "h2spec", "diff" => diff}
      },
      actor: actor
    )
  end

  defp default_diff do
    %{
      "previous_run_id" => Ash.UUID.generate(),
      "previous_failed_count" => 46,
      "new_failures" => ["http2/5.1/2"],
      "fixed" => ["http2/6.9/2", "hpack/4.2/1"]
    }
  end

  defp create_result!(run, attrs) do
    TestResult.create!(Map.put(attrs, :test_run_id, run.id),
      actor: ReactiveProxy.SystemActor.new()
    )
  end

  defp create_target!(attrs) do
    defaults = %{
      proxy_host: "127.0.0.1",
      proxy_port: 8888,
      phoenix_scheme: :http,
      phoenix_host: "127.0.0.1",
      phoenix_port: 4000,
      enabled: true
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs), authorize?: false)
    |> Ash.create!()
  end
end
