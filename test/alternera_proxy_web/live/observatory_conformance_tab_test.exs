defmodule AlterneraProxyWeb.ObservatoryConformanceTabTest do
  @moduledoc """
  Mount and rendering tests for the Observatory `conformance` tab: the
  trigger dropdown, the run list (case counts + run-to-run diff badge), the
  expanded per-case table, conformance schedules, and the run detail page.

  The observatory feature flag is scoped to the test process (and the
  LiveView it spawns) via `Licensing.put_test_override/2`, so this stays
  async.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.{Schedule, Target, TestResult, TestRun}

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

  test "mounts the conformance tab with the trigger button and suite picker", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    assert has_element?(view, "#observatory-tabs button[phx-value-tab=conformance]")
    assert has_element?(view, "#run-conformance-button", "Run Conformance")
    refute has_element?(view, "#conformance-selector")

    view |> element("#run-conformance-button") |> render_click()

    assert has_element?(view, "#conformance-selector")
    assert has_element?(view, "#conformance-suite-h2spec-reverse", "h2spec (reverse proxy)")
    assert has_element?(view, "#conformance-target", "local")
    assert has_element?(view, "#trigger-conformance-button")
    assert has_element?(view, "button[phx-click=select_all_conformance_suites]", "All")
    assert has_element?(view, "button[phx-click=deselect_all_conformance_suites]", "None")

    # Load-test-only trigger surfaces are not shown on this tab
    refute has_element?(view, "button[phx-click=toggle_load_selector]")
    refute has_element?(view, "button[phx-click=toggle_system_selector]")
  end

  test "the picker lists every registered suite", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")
    view |> element("#run-conformance-button") |> render_click()

    for suite <- AlterneraProxy.Conformance.suites() do
      assert has_element?(view, "#conformance-suite-#{suite.id}", suite.name)
    end
  end

  test "the picker names the listener each suite connects to", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")
    view |> element("#run-conformance-button") |> render_click()

    assert has_element?(view, "#conformance-suite-h2spec-reverse", "reverse TLS listener")
    assert has_element?(view, "#conformance-suite-autobahn-server", "reverse plain listener")
  end

  test "the picker is a multi-select with All/None and a counted Run button", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")
    view |> element("#run-conformance-button") |> render_click()

    # Every suite this box can run starts selected, like the load picker's
    # protocols; unavailable ones are rendered disabled and never selected.
    available =
      AlterneraProxy.Conformance.suites()
      |> Enum.filter(&AlterneraProxy.Conformance.suite_available?/1)

    assert has_element?(
             view,
             "#trigger-conformance-button",
             "Run #{length(available)} Suite"
           )

    for suite <- AlterneraProxy.Conformance.suites() do
      checkbox = "#conformance-suite-#{suite.id} input[type=checkbox]"

      if suite in available do
        assert has_element?(view, "#{checkbox}[checked]")
        refute has_element?(view, "#{checkbox}[disabled]")
      else
        refute has_element?(view, "#{checkbox}[checked]")
        assert has_element?(view, "#{checkbox}[disabled]")
      end
    end

    view |> element("button[phx-click=deselect_all_conformance_suites]") |> render_click()
    assert has_element?(view, "#trigger-conformance-button[disabled]", "Run 0 Suites")

    view |> element("#conformance-suite-h2spec-reverse input[type=checkbox]") |> render_click()
    assert has_element?(view, "#trigger-conformance-button", "Run 1 Suite")
    refute has_element?(view, "#trigger-conformance-button[disabled]")

    view |> element("#conformance-suite-testssl-reverse input[type=checkbox]") |> render_click()
    assert has_element?(view, "#trigger-conformance-button", "Run 2 Suites")

    view |> element("button[phx-click=select_all_conformance_suites]") |> render_click()
    assert has_element?(view, "#trigger-conformance-button", "Run #{length(available)} Suite")
  end

  test "lists a completed conformance run with case counts and the diff badge", %{conn: conn} do
    run = create_conformance_run!()

    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    assert has_element?(view, "#run-#{run.id}")
    assert has_element?(view, "#run-#{run.id}", "h2spec-reverse")
    assert has_element?(view, "#run-#{run.id}", "101/146")
    assert has_element?(view, "#run-#{run.id}", "+1 new")
    assert has_element?(view, "#run-#{run.id}", "+2 fixed")

    # Conformance runs stay off the other tabs
    {:ok, system_view, _html} = live(conn, "/observatory?tab=system")
    refute has_element?(system_view, "#run-#{run.id}")
  end

  test "the Suite filter narrows the list to one suite and round-trips through the URL",
       %{conn: conn} do
    h2spec = create_conformance_run!()
    testssl = create_conformance_run!(nil, "testssl-reverse")

    {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

    # The filter is conformance-only and offers every registered suite.
    assert has_element?(view, "select[name='filters[suite]'] option[value='']", "All Suites")

    for suite <- AlterneraProxy.Conformance.suites() do
      assert has_element?(view, "select[name='filters[suite]'] option[value=#{suite.id}]")
    end

    assert has_element?(view, "#run-#{h2spec.id}")
    assert has_element?(view, "#run-#{testssl.id}")

    view
    |> element("form[phx-change=update_filters]")
    |> render_change(%{"filters" => %{"suite" => "h2spec-reverse"}})

    assert has_element?(view, "#run-#{h2spec.id}")
    refute has_element?(view, "#run-#{testssl.id}")
    assert_patched_with_filter_suite(view, "h2spec-reverse")

    # A live run of the filtered-out suite must not appear either.
    other = create_conformance_run!(nil, "testssl-ingress")
    send(view.pid, {:run_completed, other.id})
    refute has_element?(view, "#run-#{other.id}")

    # ...while one of the filtered suite does.
    another = create_conformance_run!(nil, "h2spec-reverse")
    send(view.pid, {:run_completed, another.id})
    assert has_element?(view, "#run-#{another.id}")

    view
    |> element("button[phx-click=clear_filters]")
    |> render_click()

    assert has_element?(view, "#run-#{testssl.id}")
  end

  test "a suite filter in the URL is applied on mount, and a bogus one is ignored", %{conn: conn} do
    h2spec = create_conformance_run!()
    testssl = create_conformance_run!(nil, "testssl-reverse")

    {:ok, view, _html} = live(conn, "/observatory?tab=conformance&filter_suite=testssl-reverse")

    assert has_element?(view, "#run-#{testssl.id}")
    refute has_element?(view, "#run-#{h2spec.id}")

    assert has_element?(
             view,
             "select[name='filters[suite]'] option[value=testssl-reverse][selected]"
           )

    # An unknown suite id is dropped rather than filtering everything out.
    {:ok, bogus_view, _html} = live(conn, "/observatory?tab=conformance&filter_suite=nope")

    assert has_element?(bogus_view, "#run-#{testssl.id}")
    assert has_element?(bogus_view, "#run-#{h2spec.id}")

    # ...and dropped from the URL too, not kept on passthrough. A rejected
    # value that stays in the address bar rides along on every later patch
    # and reappears in any link built from `url_params`, still claiming a
    # filter that is not applied.
    bogus_view
    |> element("#observatory-tabs button[phx-value-tab=load]")
    |> render_click()

    refute assert_patch(bogus_view) =~ "filter_suite"
  end

  test "the Suite filter is not offered on the load or system tabs", %{conn: conn} do
    {:ok, load_view, _html} = live(conn, "/observatory?tab=load")
    refute has_element?(load_view, "select[name='filters[suite]']")
    assert has_element?(load_view, "select[name='filters[protocol]']")

    {:ok, system_view, _html} = live(conn, "/observatory?tab=system")
    refute has_element?(system_view, "select[name='filters[suite]']")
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

  test "schedule modal offers suite checkboxes for conformance and saves the suites option",
       %{conn: conn} do
    target = create_target!(%{name: "Local", is_local: true})

    {:ok, view, _html} = live(conn, "/observatory?tab=config")

    view |> element("#new-schedule-button") |> render_click()
    assert has_element?(view, "#schedule-form")
    refute has_element?(view, "#schedule_suites")

    view
    |> element("#schedule-form")
    |> render_change(%{"schedule" => %{"test_type" => "conformance"}})

    assert has_element?(view, "#schedule_suites")

    # Switching the type seeds every suite ticked (the change event that
    # switched the type carried no suites — the load form has none).
    for suite <- AlterneraProxy.Conformance.suites() do
      assert has_element?(
               view,
               "#schedule_suites input[name='schedule[suites][]'][value=#{suite.id}][checked]"
             )
    end

    # ...while unticking everything with the type unchanged stays unticked.
    # (Payloads sent straight to the event: `element |> render_change` merges
    # the DOM's ticked boxes back in, which a browser does not do.)
    render_change(view, "validate_schedule", %{
      "schedule" => %{"test_type" => "conformance", "name" => "x"}
    })

    refute has_element?(view, "#schedule_suites input[checked]")

    # And switching back to load re-seeds the protocols the same way.
    render_change(view, "validate_schedule", %{
      "schedule" => %{"test_type" => "load", "name" => "x"}
    })

    assert has_element?(view, "#schedule-form input[name='schedule[protocols][]'][checked]")

    render_change(view, "validate_schedule", %{
      "schedule" => %{"test_type" => "conformance", "name" => "x"}
    })

    # Ticked out of order: stored in registry (= execution) order.
    view
    |> element("#schedule-form")
    |> render_submit(%{
      "schedule" => %{
        "name" => "Nightly conformance",
        "cron_schedule" => "0 3 * * *",
        "test_type" => "conformance",
        "target_id" => target.id,
        "suites" => ["testssl-reverse", "h2spec-reverse"],
        "enabled" => "true"
      }
    })

    refute has_element?(view, "#schedule-form")

    assert [schedule] =
             Schedule
             |> Ash.read!(authorize?: false)
             |> Enum.filter(&(&1.name == "Nightly conformance"))

    assert schedule.test_type == :conformance
    assert schedule.options == %{"suites" => ["h2spec-reverse", "testssl-reverse"]}
    assert has_element?(view, "#observatory-schedules", "conformance")

    # Editing shows the saved suites ticked and nothing else
    view |> element("#edit-schedule-#{schedule.id}") |> render_click()
    assert has_element?(view, "#schedule_suites input[value=h2spec-reverse][checked]")
    assert has_element?(view, "#schedule_suites input[value=testssl-reverse][checked]")
    refute has_element?(view, "#schedule_suites input[value=autobahn-server][checked]")
  end

  test "a conformance schedule with no suite ticked is refused", %{conn: conn} do
    target = create_target!(%{name: "Local", is_local: true})

    {:ok, view, _html} = live(conn, "/observatory?tab=config")
    view |> element("#new-schedule-button") |> render_click()

    view
    |> element("#schedule-form")
    |> render_submit(%{
      "schedule" => %{
        "name" => "Empty",
        "cron_schedule" => "0 3 * * *",
        "test_type" => "conformance",
        "target_id" => target.id,
        "enabled" => "true"
      }
    })

    # Flash messages are not rendered into the page HTML in this app, so
    # assert it on the socket.
    assert flash_error(view) == "Select at least one suite"
    assert has_element?(view, "#schedule-form")
    assert [] = Schedule |> Ash.read!(authorize?: false) |> Enum.filter(&(&1.name == "Empty"))
  end

  test "editing a legacy single-suite conformance schedule ticks that suite", %{conn: conn} do
    target = create_target!(%{name: "Local", is_local: true})

    schedule =
      Schedule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Legacy h2spec",
          cron_schedule: "0 4 * * *",
          test_type: :conformance,
          target_id: target.id,
          options: %{"suite" => "h2spec-reverse"},
          enabled: true
        },
        authorize?: false
      )
      |> Ash.create!()

    {:ok, view, _html} = live(conn, "/observatory?tab=config")
    view |> element("#edit-schedule-#{schedule.id}") |> render_click()

    assert has_element?(view, "#schedule_suites input[value=h2spec-reverse][checked]")
    refute has_element?(view, "#schedule_suites input[value=testssl-reverse][checked]")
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
    assert has_element?(view, "h1", "h2spec-reverse")
    assert has_element?(view, "#conformance-diff", "http2/6.9/2")
    assert has_element?(view, "#conformance-diff", "hpack/4.2/1")
    assert has_element?(view, "#conformance-cases tr[data-conformance-section='http2/5.1']")
    assert has_element?(view, "#conformance-cases", "expected GOAWAY | got Timeout")
    assert has_element?(view, "#conformance-cases", "generic/1/1")
  end

  test "an unscored case is never labelled 'skipped' anywhere on the run page",
       %{conn: conn} do
    # A case the suite declines to GRADE still RAN and returned a verdict.
    # Calling that "skipped" reads as "switched off", which is the one thing
    # it does not mean — and it is how 54 of Http11Probe's 213 cases, the same
    # 54 for every server it publishes, were being presented.
    run = create_conformance_run!()

    create_result!(run, %{
      test_file: "cookies/COOK-NUL",
      test_name: "NUL byte in cookie value",
      status: :skip,
      error_message: "unscored by the tool (NotApplicable)"
    })

    create_result!(run, %{test_file: "generic/1/1", test_name: "preface", status: :pass})

    {:ok, view, html} = live(conn, "/observatory/runs/#{run.id}")

    assert html =~ "Unscored"
    refute html =~ "Skipped"

    # The per-case badge, not just the summary tile.
    assert has_element?(view, "#conformance-cases", "unscored")
    refute has_element?(view, "#conformance-cases td", "skip")

    # And the reason still travels with the case.
    assert has_element?(view, "#conformance-cases", "unscored by the tool (NotApplicable)")
  end

  test "the per-section rollup counts unscored separately from passed and failed",
       %{conn: conn} do
    run = create_conformance_run!()

    for {file, status} <- [
          {"cookies/COOK-NUL", :skip},
          {"cookies/COOK-EMPTY", :skip},
          {"cookies/COOK-ECHO", :pass}
        ] do
      create_result!(run, %{test_file: file, test_name: file, status: status})
    end

    {:ok, view, _html} = live(conn, "/observatory/runs/#{run.id}")

    assert has_element?(
             view,
             "#conformance-cases tr[data-conformance-section='cookies']",
             "1 passed, 0 failed, 2 unscored"
           )
  end

  defp flash_error(view) do
    view.pid
    |> :sys.get_state()
    |> then(& &1.socket.assigns.flash)
    |> Phoenix.Flash.get(:error)
  end

  describe "Compare" do
    test "two runs of one suite list the cases whose status moved", %{conn: conn} do
      run_a = create_conformance_run!()
      run_b = create_conformance_run!()

      for {run, status} <- [{run_a, :pass}, {run_b, :fail}],
          do:
            create_result!(run, %{test_file: "http2/6.10/1", test_name: "broke", status: status})

      for {run, status} <- [{run_a, :fail}, {run_b, :pass}],
          do:
            create_result!(run, %{test_file: "http2/6.2/1", test_name: "mended", status: status})

      for run <- [run_a, run_b],
          do: create_result!(run, %{test_file: "generic/1/1", test_name: "same", status: :pass})

      create_result!(run_a, %{test_file: "hpack/2/1", test_name: "graded", status: :pass})
      create_result!(run_b, %{test_file: "hpack/2/1", test_name: "graded", status: :skip})
      create_result!(run_b, %{test_file: "hpack/3/1", test_name: "added", status: :pass})

      {:ok, view, _html} =
        live(conn, "/observatory/compare?run1=#{run_a.id}&run2=#{run_b.id}")

      assert has_element?(view, "#conformance-comparison")
      assert has_element?(view, "#conformance-summary-a", "Run A: 3 passed, 1 failed")
      assert has_element?(view, "#conformance-summary-b", "Run B: 3 passed, 1 failed, 1 unscored")
      assert has_element?(view, "#conformance-unchanged", "1 case unchanged")

      assert has_element?(
               view,
               "tr[data-conformance-case='http2/6.10/1'][data-change=regression]",
               "Regression"
             )

      assert has_element?(
               view,
               "tr[data-conformance-case='http2/6.2/1'][data-change=fixed]",
               "Fixed"
             )

      assert has_element?(
               view,
               "tr[data-conformance-case='hpack/2/1'][data-change=changed]",
               "unscored"
             )

      assert has_element?(view, "tr[data-conformance-case='hpack/3/1'][data-change=added]", "New")
      refute has_element?(view, "tr[data-conformance-case='generic/1/1']")
      refute render(view) =~ "skipped"

      # Regressions first, then fixes, then other changes, then new cases.
      order =
        view
        |> render()
        |> Floki.parse_document!()
        |> Floki.attribute("tr[data-conformance-case]", "data-conformance-case")

      assert order == ["http2/6.10/1", "http2/6.2/1", "hpack/2/1", "hpack/3/1"]
    end

    test "two runs of different suites are refused, not compared", %{conn: conn} do
      run_a = create_conformance_run!(default_diff(), "h2spec-reverse")
      run_b = create_conformance_run!(default_diff(), "testssl-reverse")

      {:ok, view, _html} =
        live(conn, "/observatory/compare?run1=#{run_a.id}&run2=#{run_b.id}")

      assert render(view) =~
               "Cannot compare runs of different conformance suites (h2spec-reverse vs testssl-reverse)."

      refute has_element?(view, "#conformance-comparison")
    end
  end

  defp create_conformance_run!(diff \\ default_diff(), suite \\ "h2spec-reverse") do
    actor = AlterneraProxy.SystemActor.new()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    run =
      TestRun.create!(
        %{
          type: :conformance,
          protocol: suite,
          trigger: :manual,
          config: %{"suite" => suite}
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
        failure_summary: "45 failing case(s) (+1 new, +2 fixed)",
        config: %{"suite" => suite, "diff" => diff}
      },
      actor: actor
    )
  end

  defp assert_patched_with_filter_suite(view, suite) do
    assert_patch(view) =~ "filter_suite=#{suite}"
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
      actor: AlterneraProxy.SystemActor.new()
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
