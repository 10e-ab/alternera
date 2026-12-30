defmodule AlterneraWeb.ObservatoryAbortTest do
  @moduledoc """
  The Abort control on the Observatory run list and run detail page.

  Offered for every run type, only while a run is actually stoppable, and
  it must not be a submit button inside the filter panel's form (that bug
  cost a session once already).
  """
  # async, grouped: runs and `oban_jobs` rows sit in this test's private
  # sandbox, so no other test sees them. What stays shared is the global
  # `observatory:runs` topic, and the `:observatory` group keeps the modules
  # that broadcast on it or watch it from running at the same time. A
  # broadcast from outside the group (the async TestWorker tests) names a run
  # this sandbox cannot read, which the page answers with a reload of its own
  # list.
  use AlterneraWeb.ConnCase, async: true, group: :observatory

  # The abort button ends in `RunAbort.abort/3`, which cancels the run's
  # Oban jobs through the Oban repo — sandboxed only under this tag.
  @moduletag :use_oban_repo

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Observatory.TestRun

  @actor Alternera.SystemActor.new()

  @tabs %{system: "system", load: "load", conformance: "conformance", download: "download"}

  setup %{conn: conn} do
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

    {:ok, conn: log_in_user(conn, admin), admin: admin}
  end

  defp run(type, status) do
    protocol = if type == :system, do: nil, else: "http1"

    run =
      TestRun.create!(
        %{type: type, protocol: protocol, trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

    case status do
      :running ->
        TestRun.start!(run.id, %{}, actor: @actor)

      :pending ->
        run

      other ->
        TestRun.complete!(run.id, %{status: other, finished_at: DateTime.utc_now()},
          actor: @actor
        )
    end
  end

  describe "the trigger row" do
    test "every run type offers Abort current while a run is running", %{conn: conn} do
      for {type, tab} <- @tabs do
        run(type, :running)
        {:ok, view, _} = live(conn, "/observatory?tab=#{tab}")

        assert has_element?(view, "button[phx-click=abort_current]"),
               "no Abort current button for a running #{type} run"
      end
    end

    test "a queued run offers Abort queued, counted", %{conn: conn} do
      run(:download, :pending)
      run(:download, :pending)

      {:ok, view, _} = live(conn, "/observatory?tab=download")

      assert has_element?(view, "button[phx-click=abort_queued]")
      assert render(view) =~ "Abort queued (2)"
      # Nothing is executing, so there is nothing to abort "now".
      refute has_element?(view, "button[phx-click=abort_current]")
    end

    test "with nothing running or queued, neither button is offered", %{conn: conn} do
      run(:download, :passed)
      {:ok, view, _} = live(conn, "/observatory?tab=download")

      refute has_element?(view, "button[phx-click=abort_current]")
      refute has_element?(view, "button[phx-click=abort_queued]")
    end

    test "the buttons act on the tab in view, not on some other run type", %{conn: conn} do
      run(:load, :running)

      {:ok, view, _} = live(conn, "/observatory?tab=download")

      refute has_element?(view, "button[phx-click=abort_current]"),
             "the download tab offered to abort a LOAD run"
    end

    test "Abort current cancels the running run and names the operator", %{
      conn: conn,
      admin: admin
    } do
      r = run(:download, :running)
      {:ok, view, _} = live(conn, "/observatory?tab=download")

      view |> element("button[phx-click=abort_current]") |> render_click()

      reloaded = Ash.get!(TestRun, r.id, actor: @actor)
      assert reloaded.status == :cancelled
      assert reloaded.failure_summary =~ to_string(admin.email)
      # The list reflects the new status without a reload.
      assert render(view) =~ "cancelled"
    end

    test "Abort queued cancels the waiting runs and leaves the running one alone", %{conn: conn} do
      running = run(:download, :running)
      queued = run(:download, :pending)

      {:ok, view, _} = live(conn, "/observatory?tab=download")
      view |> element("button[phx-click=abort_queued]") |> render_click()

      assert Ash.get!(TestRun, queued.id, actor: @actor).status == :cancelled

      # Clearing a queue is not the same decision as killing the run in
      # flight, so it must not do both.
      assert Ash.get!(TestRun, running.id, actor: @actor).status == :running
    end

    test "a run moving from queued to running flips the buttons", %{conn: conn} do
      # Regression: the abort state was refreshed on run-created and
      # run-completed but NOT on run-started, so a queued run that began
      # executing left the row showing "Abort queued (1)" and never offered
      # "Abort current" — against a run that was visibly running.
      r = run(:download, :pending)

      {:ok, view, _} = live(conn, "/observatory?tab=download")
      assert render(view) =~ "Abort queued (1)"
      refute has_element?(view, "button[phx-click=abort_current]")

      TestRun.start!(r.id, %{}, actor: @actor)
      Phoenix.PubSub.broadcast(Alternera.PubSub, "observatory:runs", {:run_started, r.id})

      html = render(view)
      assert has_element?(view, "button[phx-click=abort_current]")
      refute html =~ "Abort queued (1)"
    end

    test "a queued LOAD run is visible, not just counted", %{conn: conn} do
      # Regression: load "wrapper" rows (no protocol — the record that groups
      # the per-protocol children) are hidden by design, and a queued load run
      # is exactly that. The list said "Showing 0 runs" beside an
      # "Abort queued (1)" button.
      wrapper =
        TestRun.create!(
          %{
            type: :load,
            protocol: nil,
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            config: %{"protocols" => ["http", "https"]}
          },
          actor: @actor
        )

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      html = render(view)
      assert html =~ "Showing 1"
      # It names the first protocol it was asked for and how many follow —
      # never a guess: an earlier version said "all protocols" to an operator
      # who had picked two.
      assert html =~ "http"
      assert html =~ "(+1 more)"
      refute html =~ "all protocols"
      assert has_element?(view, "button[phx-click=abort_queued]")

      # And aborting it from there works.
      view |> element("button[phx-click=abort_queued]") |> render_click()
      assert Ash.get!(TestRun, wrapper.id, actor: @actor).status == :cancelled
    end

    test "a queued load run disappears from the list the moment it starts", %{conn: conn} do
      # Regression: the wrapper is shown only while PENDING, and the live
      # update path IGNORED a run that stopped passing the filters instead of
      # removing it — leaving a stale "pending" row on screen underneath the
      # children the batch had already spawned.
      wrapper =
        TestRun.create!(
          %{
            type: :load,
            protocol: nil,
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            config: %{"protocols" => ["http"]}
          },
          actor: @actor
        )

      {:ok, view, _html} = live(conn, "/observatory?tab=load")
      assert has_element?(view, "[data-row-id='#{wrapper.id}']")

      TestRun.start!(wrapper.id, %{}, actor: @actor)

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "observatory:runs",
        {:run_started, wrapper.id}
      )

      refute has_element?(view, "[data-row-id='#{wrapper.id}']"),
             "the wrapper row was left on screen after it stopped being visible"
    end

    test "a finished load batch parent is removed too", %{conn: conn} do
      wrapper =
        TestRun.create!(
          %{type: :load, protocol: nil, trigger: :manual, git_sha: "abc", git_branch: "main"},
          actor: @actor
        )

      {:ok, view, _html} = live(conn, "/observatory?tab=load")
      assert has_element?(view, "[data-row-id='#{wrapper.id}']")

      TestRun.start!(wrapper.id, %{}, actor: @actor)

      TestRun.complete!(
        wrapper.id,
        %{status: :passed, finished_at: DateTime.utc_now()},
        actor: @actor
      )

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "observatory:runs",
        {:run_completed, wrapper.id}
      )

      refute has_element?(view, "[data-row-id='#{wrapper.id}']")
    end

    test "a RUNNING load wrapper stays hidden — its children carry the detail", %{conn: conn} do
      # The parent is started for the batch's duration (that is what an abort
      # resolves to), and while running its per-protocol children carry the
      # detail, so it goes back to being invisible.
      wrapper =
        TestRun.create!(
          %{type: :load, protocol: nil, trigger: :manual, git_sha: "abc", git_branch: "main"},
          actor: @actor
        )

      TestRun.start!(wrapper.id, %{}, actor: @actor)

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      assert render(view) =~ "Showing 0"
    end

    test "a queued load run with no recorded request claims nothing", %{conn: conn} do
      # Older rows (and any path that did not record the request) must not be
      # described by a guess.
      TestRun.create!(
        %{type: :load, protocol: nil, trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=load")

      html = render(view)
      assert html =~ "Queued run"
      refute html =~ "more)"
    end

    test "a system run names the first file it was told to run", %{conn: conn} do
      TestRun.create!(
        %{
          type: :system,
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          config: %{
            "test_files" => [
              "system_test/proxy_flow_test.exs",
              "system_test/http2_inbound_test.exs",
              "system_test/edge_cases_test.exs"
            ]
          }
        },
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=system")

      html = render(view)
      # The basename, not the path: the column is narrow.
      assert html =~ "proxy_flow_test.exs"
      refute html =~ "system_test/proxy_flow_test.exs"
      assert html =~ "(+2 more)"
    end

    test "a whole-suite system run just says System", %{conn: conn} do
      TestRun.create!(
        %{type: :system, trigger: :manual, git_sha: "abc", git_branch: "main"},
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=system")

      html = render(view)
      assert html =~ "System"
      refute html =~ "more)"
    end

    test "a single-file system run names it without a note", %{conn: conn} do
      TestRun.create!(
        %{
          type: :system,
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          config: %{"test_files" => ["system_test/proxy_flow_test.exs"]}
        },
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=system")

      html = render(view)
      assert html =~ "proxy_flow_test.exs"
      refute html =~ "more)"
    end

    test "a queued conformance batch says how many suites follow", %{conn: conn} do
      # The batch creates each follow-on run only when the previous finishes,
      # so the row shows the FIRST suite; without the note it reads as a
      # single-suite run.
      TestRun.create!(
        %{
          type: :conformance,
          protocol: "h2spec-reverse",
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          config: %{"suites" => ["h2spec-reverse", "testssl-reverse", "autobahn-server"]}
        },
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

      html = render(view)
      assert html =~ "h2spec-reverse"
      assert html =~ "(+2 more)"
    end

    test "a single-suite conformance run gets no batch note", %{conn: conn} do
      TestRun.create!(
        %{
          type: :conformance,
          protocol: "h2spec-reverse",
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          config: %{"suites" => ["h2spec-reverse"]}
        },
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

      refute render(view) =~ "more)"
    end

    test "a download run asked for BOTH protocols says one more follows", %{conn: conn} do
      # "Both" runs http1 and chains http2 when it finishes, so the row stands
      # for two runs while it is the only one.
      r =
        TestRun.create!(
          %{
            type: :download,
            protocol: "http1",
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            config: %{"protocol" => "both"}
          },
          actor: @actor
        )

      TestRun.start!(r.id, %{}, actor: @actor)

      {:ok, view, _html} = live(conn, "/observatory?tab=download")

      html = render(view)
      assert html =~ "http1"
      assert html =~ "(+1 more)"
    end

    test "the follow-on leg carries no note of its own", %{conn: conn} do
      # Its config records its own single protocol, not the request.
      TestRun.create!(
        %{
          type: :download,
          protocol: "http2",
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main",
          config: %{"protocol" => "http2"}
        },
        actor: @actor
      )

      {:ok, view, _html} = live(conn, "/observatory?tab=download")

      refute render(view) =~ "more)"
    end

    test "a finished both-protocol run drops the note — its sibling has a row", %{conn: conn} do
      r =
        TestRun.create!(
          %{
            type: :download,
            protocol: "http1",
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            config: %{"protocol" => "both"}
          },
          actor: @actor
        )

      TestRun.complete!(r.id, %{status: :passed, finished_at: DateTime.utc_now()}, actor: @actor)

      {:ok, view, _html} = live(conn, "/observatory?tab=download")

      refute render(view) =~ "more)"
    end

    test "a RUNNING conformance batch keeps its note too", %{conn: conn} do
      # Its later suites do not exist until this one finishes, same as above.
      r =
        TestRun.create!(
          %{
            type: :conformance,
            protocol: "h2spec-reverse",
            trigger: :manual,
            git_sha: "abc",
            git_branch: "main",
            config: %{"suites" => ["h2spec-reverse", "testssl-reverse"]}
          },
          actor: @actor
        )

      TestRun.start!(r.id, %{}, actor: @actor)

      {:ok, view, _html} = live(conn, "/observatory?tab=conformance")

      assert render(view) =~ "(+1 more)"
    end

    test "the abort buttons cannot submit the filter form they sit beside", %{conn: conn} do
      # They render in the filter panel's <:action> slot, which is INSIDE its
      # <form>; a <button> with no type is a submit button.
      run(:download, :running)
      run(:download, :pending)

      {:ok, view, _} = live(conn, "/observatory?tab=download")
      html = render(view)

      for event <- ["abort_current", "abort_queued"] do
        [button] = Regex.run(~r/<button[^>]*phx-click="#{event}"[^>]*>/, html)
        assert button =~ ~s(type="button"), "#{event} would submit the filter form"
        assert button =~ "data-confirm"
      end
    end
  end

  describe "the run detail page" do
    test "offers Abort for a running run and cancels it", %{conn: conn} do
      r = run(:conformance, :running)

      {:ok, view, _} = live(conn, "/observatory/runs/#{r.id}")
      assert has_element?(view, "button[phx-click=abort_run]")
      assert has_element?(view, "#sidebar-menu-back[href^='/observatory']", "Back to Observatory")

      view |> element("button[phx-click=abort_run]") |> render_click()

      assert Ash.get!(TestRun, r.id, actor: @actor).status == :cancelled
      # The page reflects it without a reload.
      assert render(view) =~ "cancelled"
    end

    test "offers no Abort once the run has finished", %{conn: conn} do
      r = run(:load, :failed)

      {:ok, view, _} = live(conn, "/observatory/runs/#{r.id}")

      refute has_element?(view, "button[phx-click=abort_run]")
    end
  end
end
