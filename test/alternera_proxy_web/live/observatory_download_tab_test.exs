defmodule AlterneraProxyWeb.ObservatoryDownloadTabTest do
  @moduledoc """
  Mount and rendering tests for the Observatory `download` tab (037): the
  trigger dropdown and its protocol picker, the run list's own columns
  (artifacts compared, bytes, proxy overhead — not the load tab's latency
  columns), and the run detail page's summary and differing-artifact table.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.{TestResult, TestRun}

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

  defp download_run(attrs \\ %{}) do
    base = %{
      type: :download,
      protocol: "http1",
      trigger: :manual,
      git_sha: "abc1234",
      git_branch: "main",
      config: %{
        "download" => %{
          "summary" => %{
            "total_files" => 1187,
            "matching_files" => 1186,
            "missing_files" => 0,
            "unexpected_files" => 0,
            "mismatched_files" => 1,
            "total_bytes" => 41_903_221
          },
          "performance" => %{
            "direct_duration_ms" => 41_220,
            "proxy_duration_ms" => 48_930,
            "overhead_pct" => 18.7
          },
          "excluded_patterns" => ["_remote.repositories"]
        }
      }
    }

    run = TestRun.create!(Map.merge(base, attrs), actor: @actor)

    TestRun.complete!(
      run.id,
      %{
        status: :failed,
        finished_at: DateTime.utc_now(),
        total_tests: 1187,
        passed_count: 1186,
        failed_count: 1,
        failure_summary: "1 of 1187 artifacts differ"
      },
      actor: @actor
    )
  end

  test "mounts the download tab with the trigger button and protocol picker", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=download")

    assert has_element?(view, "#observatory-tabs button[phx-value-tab=download]")
    assert has_element?(view, "#run-download-button", "Run Download")
    refute has_element?(view, "#download-selector")

    view |> element("#run-download-button") |> render_click()

    html = render(view)
    assert has_element?(view, "#download-selector")
    assert html =~ "HTTP/1.1 (TLS)"
    assert html =~ "HTTP/2"
    assert has_element?(view, "#trigger-download-button")

    # Other tabs' trigger surfaces stay on their own tabs.
    refute has_element?(view, "button[phx-click=toggle_load_selector]")
    refute has_element?(view, "#run-conformance-button")
  end

  test "picking both protocols says it runs as two runs", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/observatory?tab=download")

    view |> element("#run-download-button") |> render_click()
    view |> element("button[phx-value-protocol=both]") |> render_click()

    assert render(view) =~ "two runs"
  end

  test "the run list shows this run type's figures, not the load tab's", %{conn: conn} do
    run = download_run()

    {:ok, view, _html} = live(conn, "/observatory?tab=download")

    html = render(view)

    # Artifacts compared, bytes and overhead — with the sign kept on overhead.
    assert html =~ "1186/1187"
    assert html =~ "40.0 MB"
    assert html =~ "+18.7%"
    assert html =~ "1 of 1187 artifacts differ"
    assert html =~ run.protocol

    # The load tab's latency columns have no meaning here.
    refute html =~ "Avg Res"
    refute html =~ "req/s"
  end

  test "the run detail page summarises the comparison and lists what differed", %{conn: conn} do
    run = download_run()

    TestResult.create!(
      %{
        test_run_id: run.id,
        test_file: "org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.jar",
        test_name: "hash_mismatch",
        status: :fail,
        error_message: "direct=9f2c1d4e proxy=1ab49e8c"
      },
      actor: @actor
    )

    {:ok, view, html} = live(conn, "/observatory/runs/#{run.id}")

    assert has_element?(view, "#download-summary")
    assert html =~ "Artifacts compared"
    assert html =~ "Proxy overhead"
    assert html =~ "+18.7%"

    assert has_element?(view, "#download-failures")
    assert html =~ "jruby-complete-9.4.5.0.jar"
    assert html =~ "hash_mismatch"
    assert html =~ "direct=9f2c1d4e proxy=1ab49e8c"
  end

  test "expanding a download run row renders its comparison", %{conn: conn} do
    # Regression: there was no `expanded_run_details` clause for :download, so
    # expanding the row raised instead of rendering.
    run = download_run()

    TestResult.create!(
      %{
        test_run_id: run.id,
        test_file: "org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.jar",
        test_name: "hash_mismatch",
        status: :fail,
        error_message: "direct=9f2c1d4e proxy=1ab49e8c"
      },
      actor: @actor
    )

    {:ok, view, _html} = live(conn, "/observatory?tab=download")

    view
    |> element("[data-row-id='#{run.id}'] .main-row-content")
    |> render_click()

    # The details load asynchronously; a crashed LiveView would have been
    # replaced by a fresh mount, losing the expansion entirely.
    assert Process.alive?(view.pid)

    html = render(view)
    assert html =~ "Artifacts compared"
    assert html =~ "Proxy overhead"
    assert has_element?(view, "#download-failures-#{run.id}")
  end

  test "the protocol pills do not submit the filter form they sit inside", %{conn: conn} do
    # Regression: the pills render inside the filter panel's <:action> slot,
    # which is inside its <form>. A <button> with no type is a SUBMIT button,
    # so clicking one navigated the browser away — the view appeared to crash,
    # with nothing in the server log. render_click/1 cannot catch this: it
    # dispatches the phx-click event directly and never performs a native
    # submit, so the assertion has to be on the markup.
    {:ok, view, _html} = live(conn, "/observatory?tab=download")

    html = view |> element("#run-download-button") |> render_click()

    pills =
      Regex.scan(~r/<button[^>]*phx-value-protocol="(?:http1|http2|both)"[^>]*>/, html)
      |> List.flatten()

    assert length(pills) == 3

    for pill <- pills do
      assert pill =~ ~s(type="button"),
             "a protocol pill would submit the filter form: #{pill}"
    end
  end
end
