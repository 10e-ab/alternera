defmodule AlterneraWeb.PipelinesLive.FlowTestsTest do
  @moduledoc """
  The flow's Tests mode (`PipelinesLive.FlowTests`, `FlowTestsPanel`):
  Tests lists the pipeline's tests and runs them, against the user's draft
  when there is one; a test picked draws its run on the canvas (the steps'
  outcomes, the test's on the Response end); a draft change while Tests
  is shown runs them again; the run's steps are kept by pipeline
  (`Pipelines.TestRun`'s `pipeline_steps`) and not stored.

  Each test's editing session is keyed by its own tenant and pipeline, and
  it carries its opener's `$callers` (sandbox connection, gate override,
  settings-cache instance), so the application's supervisor and registry
  are shared without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Specs.Library
  alias Alternera.SystemActor
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTests

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "parts.example",
          priority: 100,
          implementation: [%{"id" => "up", "type" => "upstream"}],
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
            }
          ]
        }
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json", "x-part" => "1"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"100000001D"}),
        response_body_size: 23
      })

    {:ok, test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok,
     conn: log_in_user(conn, admin),
     tenant: tenant,
     pipeline: pipeline,
     saved: test,
     admin: admin,
     exchange: exchange}
  end

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")
    render_async(view, 10_000)
    view
  end

  defp outcome(view, test) do
    render_async(view, 10_000)

    view
    |> element("#pipeline-flow-test-#{test.id}-result")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-outcome")
    |> List.first()
  end

  test "Tests lists the tests and runs them", %{conn: conn, pipeline: pipeline, saved: saved} do
    view = open_tests(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-test-#{saved.id}", "GET /parts/1")
    assert outcome(view, saved) == "passed"
    assert has_element?(view, "#pipeline-flow-tests-summary", "the saved pipeline")
  end

  describe "Proves" do
    setup ctx do
      {:ok, spec} =
        Library.create(ctx.tenant.id, ctx.admin, %{name: "Parts", features: ["Reading"]})

      [first, second] =
        for text <- ["A part is read", "A part is missing"] do
          attrs = %{text: text, feature: "Reading"}
          {:ok, made} = Library.add_scenario(ctx.tenant.id, ctx.admin, spec.id, attrs)
          made
        end

      {:ok, spec: spec, first: first, second: second}
    end

    test "is not there for a pipeline no spec links to", ctx do
      refute ctx.conn |> open_tests(ctx.pipeline) |> has_element?("#pipeline-flow-test-proves")
    end

    test "links a test to a scenario, then to another", ctx do
      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)

      view = open_tests(ctx.conn, ctx.pipeline)
      assert has_element?(view, "#pipeline-flow-test-proves", "No scenario yet.")
      refute has_element?(view, "#pipeline-flow-test-prove-open")

      view
      |> form("#pipeline-flow-test-prove-form", %{"scenario" => ctx.first.id})
      |> render_submit()

      row = "#pipeline-flow-test-proves-#{ctx.first.id}"
      assert has_element?(view, "#{row} a[href*='scenario=#{ctx.first.id}']", "A part is read")
      assert has_element?(view, row, "Parts · Reading")
      refute has_element?(view, "#pipeline-flow-test-prove-form")

      {:ok, read} = Library.proved_for_pipeline(ctx.tenant.id, ctx.admin, ctx.pipeline.id)
      assert read.by_test == %{ctx.saved.id => [ctx.first.id]}

      view |> element("#pipeline-flow-test-prove-open") |> render_click()
      # The one it proves already is not offered again.
      refute has_element?(view, "#pipeline-flow-test-prove-form option[value='#{ctx.first.id}']")
      assert has_element?(view, "#pipeline-flow-test-prove-form option[value='#{ctx.second.id}']")
    end

    test "a member who may not write tests sees what it proves, and adds nothing", ctx do
      {:ok, _} =
        Library.link(ctx.tenant.id, ctx.admin, ctx.spec.id, :pipeline, ctx.pipeline.id)

      {:ok, _} = Library.link_test(ctx.tenant.id, ctx.admin, ctx.first.id, ctx.saved.id)
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = build_conn() |> log_in_user(viewer) |> open_tests(ctx.pipeline)

      assert has_element?(view, "#pipeline-flow-test-proves-#{ctx.first.id}")
      refute has_element?(view, "#pipeline-flow-test-prove-open")
      refute has_element?(view, "#pipeline-flow-test-prove-form")
    end
  end

  test "a picked test's run is drawn on the canvas", %{
    conn: conn,
    pipeline: pipeline,
    saved: saved
  } do
    view = open_tests(conn, pipeline)
    view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

    assert has_element?(view, "#pipeline-flow-test-outcome", "Passed")
    assert has_element?(view, ~s|[data-flow-node="after/0"] .alternera-pill|)

    # Picked again, it stays.
    view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()
    assert has_element?(view, "#pipeline-flow-test-outcome", "Passed")
  end

  test "a draft change while Tests is shown runs them again, on the draft",
       %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
    view = open_tests(conn, pipeline)
    assert outcome(view, saved) == "passed"

    # Tests edits no pipeline: the change is made in Configuration.
    view |> element("#pipeline-flow-mode button[phx-value-tab='configuration']") |> render_click()
    view |> element("#pipeline-flow-mode-tests") |> render_click()
    render_async(view, 10_000)
    assert outcome(view, saved) == "passed"

    # Someone else's change arrives, with Tests shown.
    other = MaskingFixtures.member(tenant, "tenant_admin")
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {:ok, session} = Sessions.open(Sessions.key(tenant.id, :pipeline, pipeline.id), seed: %{})
    {:ok, participant, _snapshot} = Session.join(session, other, mode: :edit, pid: holder)
    {:ok, _rev} = Session.apply(session, participant, %{"type" => "remove_node", "id" => "tag"})
    send(view.pid, {:editing_observed, Sessions.key(tenant.id, :pipeline, pipeline.id)})
    send(view.pid, {:flow_follow_draft, Sessions.key(tenant.id, :pipeline, pipeline.id)})
    _ = render(view)
    render_async(view, 10_000)

    # The tests run again, on the draft.
    assert outcome(view, saved) == "failed"
    assert has_element?(view, "#pipeline-flow-tests-summary", "your draft")
    assert has_element?(view, "#pipeline-flow-mode-tests-failing", "1 failing")

    # Nothing of it is stored, and the pipeline is unchanged.
    assert Ash.read!(PipelineTestResult, tenant: tenant.id, authorize?: false) == []

    assert [%{"id" => "tag"}] =
             Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).after
  end

  test "a draft change on Configuration runs them too, and the tab counts the failure",
       %{conn: conn, pipeline: pipeline, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_async(view, 10_000)
    refute has_element?(view, "#pipeline-flow-mode-tests-failing")

    # An agent's change arrives while Configuration is shown.
    other = MaskingFixtures.member(tenant, "tenant_admin")
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    key = Sessions.key(tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key, seed: %{})
    {:ok, participant, _snapshot} = Session.join(session, other, mode: :edit, pid: holder)
    {:ok, _rev} = Session.apply(session, participant, %{"type" => "remove_node", "id" => "tag"})
    send(view.pid, {:editing_observed, key})
    send(view.pid, {:flow_follow_draft, key})
    _ = render(view)
    render_async(view, 10_000)

    assert has_element?(view, "#pipeline-flow-mode-tests-failing", "1 failing")

    # Put back as it was, the tests run again and pass.
    {:ok, _rev} =
      Session.apply(session, participant, %{
        "type" => "insert_node",
        "list" => "after",
        "index" => 0,
        "node" => %{
          "id" => "tag",
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
        }
      })

    send(view.pid, {:editing_observed, key})
    send(view.pid, {:flow_follow_draft, key})
    _ = render(view)
    render_async(view, 10_000)

    refute has_element?(view, "#pipeline-flow-mode-tests-failing")
  end

  test "a draft the flow does not draw is named, and Configuration draws it",
       %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
    # Someone else's change, in the pipeline's draft.
    other = MaskingFixtures.member(tenant, "tenant_admin")
    holder = spawn_link(fn -> Process.sleep(:infinity) end)
    {:ok, session} = Sessions.open(Sessions.key(tenant.id, :pipeline, pipeline.id), seed: %{})
    {:ok, participant, _snapshot} = Session.join(session, other, mode: :edit, pid: holder)
    {:ok, _rev} = Session.apply(session, participant, %{"type" => "remove_node", "id" => "tag"})

    view = open_tests(conn, pipeline)
    assert has_element?(view, "#pipeline-flow-unseen-draft")
    assert outcome(view, saved) == "passed"

    # Tests edits no pipeline.
    refute has_element?(view, "#pipeline-flow-unseen-draft-edit")

    view |> element("#pipeline-flow-mode button[phx-value-tab='configuration']") |> render_click()
    refute has_element?(view, "#pipeline-flow-unseen-draft")

    view |> element("#pipeline-flow-mode-tests") |> render_click()
    render_async(view, 10_000)
    assert outcome(view, saved) == "failed"
  end

  test "a run's steps are kept by pipeline", %{tenant: tenant, pipeline: pipeline, saved: saved} do
    %{observed: observed} = PipelineTests.run(saved, tenant.id)

    assert %{} =
             steps =
             observed.pipeline_steps[to_string(pipeline.id)]
             |> then(&Map.new(&1, fn step -> {step.path, step} end))

    assert Map.has_key?(steps, "after/0")
  end

  describe "the tests' actions" do
    test "Run and save stores a run, which the test's History lists",
         %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
      view = open_tests(conn, pipeline)

      view |> element("#pipeline-flow-tests-run-saved") |> render_click()
      render_async(view, 10_000)

      assert has_element?(view, "#pipeline-flow-tests-notice", "Ran and stored the tests")
      assert [%{duration_us: duration}] = PipelineTests.history(saved, tenant.id)
      assert is_integer(duration)

      assert %{"setup_us" => _, "assert_us" => _} =
               PipelineTests.latest_results([to_string(pipeline.id)], tenant.id)[saved.id].timings

      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()
      view |> element("#pipeline-flow-test-#{saved.id}-history-toggle") |> render_click()
      assert has_element?(view, "#pipeline-flow-test-#{saved.id}-history", "Passed")
    end

    test "a failure is fixed on its own: Accept in the summary, Ignore in Response",
         %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "2"}}]}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = open_tests(conn, pipeline)
      assert outcome(view, saved) == "failed"
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

      # The summary's table: Accept on the failed row.
      accept = "pipeline-flow-test-#{saved.id}-fix-"
      assert has_element?(view, "[id^='#{accept}'][id$='-accept']", "Accept")

      # The Response section, looked at (not edited): the same, under the diff.
      render_hook(view, "select_node", %{"path" => "response"})
      assert has_element?(view, "[id$='-fix-accept']", "Accept")
      assert has_element?(view, "[id*='-fix-ignore-']", "x-part")

      view |> element("[id*='-fix-ignore-']", "x-part") |> render_click()
      assert has_element?(view, "#pipeline-flow-tests-notice", "ignores header")
      assert outcome(view, saved) == "passed"
    end

    test "Accept in the summary takes the actual value, and the test passes",
         %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "2"}}]}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = open_tests(conn, pipeline)
      assert outcome(view, saved) == "failed"
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

      view
      |> element("[id^='pipeline-flow-test-#{saved.id}-fix-'][id$='-accept']")
      |> render_click()

      assert has_element?(view, "#pipeline-flow-tests-notice", "Updated the expected value")
      assert outcome(view, saved) == "passed"
    end

    test "a failed run's result is accepted, and the test passes again",
         %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          after: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "2"}}]}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = open_tests(conn, pipeline)
      assert outcome(view, saved) == "failed"

      view |> element("#pipeline-flow-test-#{saved.id}-accept") |> render_click()
      assert has_element?(view, "#pipeline-flow-tests-notice", "Accepted the new result")
      assert outcome(view, saved) == "passed"
    end

    test "Delete removes a test with stored runs", %{
      conn: conn,
      pipeline: pipeline,
      saved: saved,
      tenant: tenant
    } do
      {:ok, _run, _} = PipelineTests.run_scope({:pipeline, pipeline.id}, tenant.id)
      view = open_tests(conn, pipeline)
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

      view |> element("#pipeline-flow-test-#{saved.id}-delete") |> render_click()

      assert has_element?(view, "#pipeline-flow-tests-notice", "Deleted test")
      refute has_element?(view, "#pipeline-flow-test-#{saved.id}")
    end

    test "Delete removes a test", %{conn: conn, pipeline: pipeline, saved: saved} do
      view = open_tests(conn, pipeline)

      view |> element("#pipeline-flow-test-#{saved.id}-delete") |> render_click()

      refute has_element?(view, "#pipeline-flow-test-#{saved.id}")
      assert has_element?(view, "#pipeline-flow-tests-none")

      # No test to show is no reason to show the pipeline's steps.
      render_hook(view, "select_node", %{"path" => "after/0"})
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "Save as test makes one from the preview's exchange",
         %{conn: conn, pipeline: pipeline, tenant: tenant} do
      exchange =
        ListFixtures.create_http_exchange(tenant, %{
          url: "http://parts.example/parts/2",
          direction: :reverse,
          status_code: 200,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id],
          response_headers: %{"content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: ~s({"partNo":"2"}),
          response_body_size: 13
        })

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      view |> element("#pipeline-flow-mode-tests") |> render_click()
      render_async(view, 10_000)

      view |> element("#pipeline-flow-tests-save-preview") |> render_click()

      assert has_element?(view, "#pipeline-flow-tests-notice", "Saved test")
      assert has_element?(view, "#pipeline-flow-tests", "GET /parts/2")
    end

    test "the schedule is set, shown and removed", %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)

      view |> element("#pipeline-flow-tests-schedule-edit", "Set schedule") |> render_click()

      view
      |> element("#pipeline-flow-tests-schedule-form")
      |> render_submit(%{"schedule" => %{"cron_schedule" => "0 6 * * *", "enabled" => "true"}})

      assert has_element?(view, "#pipeline-flow-tests-notice", "Saved the test schedule")
      assert has_element?(view, "#pipeline-flow-tests-schedule-edit", "Edit schedule")

      view |> element("#pipeline-flow-tests-schedule-remove") |> render_click()
      assert has_element?(view, "#pipeline-flow-tests-schedule-edit", "Set schedule")
    end

    test "the schedule form's Cancel closes it, and its switch pauses the schedule", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open_tests(conn, pipeline)

      view |> element("#pipeline-flow-tests-schedule-edit", "Set schedule") |> render_click()
      assert has_element?(view, "#pipeline-flow-tests-schedule-form-enabled + label", "Enabled")

      view |> element("#pipeline-flow-tests-schedule-form-enabled") |> render_click()
      assert has_element?(view, "#pipeline-flow-tests-schedule-form-enabled + label", "Paused")

      view |> element("#pipeline-flow-tests-schedule-form-cancel") |> render_click()
      refute has_element?(view, "#pipeline-flow-tests-schedule-form")
      assert has_element?(view, "#pipeline-flow-tests-schedule-edit", "Set schedule")
    end

    test "with no tests there is nothing to schedule", %{
      conn: conn,
      pipeline: pipeline,
      saved: saved,
      tenant: tenant
    } do
      :ok =
        PipelineTest.destroy(saved,
          actor: SystemActor.new(),
          tenant: tenant.id
        )

      view = open_tests(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-tests-none")
      assert has_element?(view, "#pipeline-flow-tests-schedule-edit[disabled]", "Set schedule")
    end

    test "a member who may not write tests runs them but changes nothing",
         %{conn: conn, pipeline: pipeline, saved: saved, tenant: tenant} do
      viewer = MaskingFixtures.member(tenant, "log_viewer")
      view = open_tests(log_in_user(conn, viewer), pipeline)

      assert has_element?(view, "#pipeline-flow-tests-run-saved")
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()
      assert has_element?(view, "#pipeline-flow-test-#{saved.id}-history-toggle")
      refute has_element?(view, "#pipeline-flow-test-#{saved.id}-delete")
      refute has_element?(view, "#pipeline-flow-tests-schedule-edit")

      render_click(view, "flow_test_delete", %{"id" => saved.id})
      assert has_element?(view, "#pipeline-flow-tests-notice")
      assert has_element?(view, "#pipeline-flow-test-#{saved.id}")
    end
  end

  test "a Workbench tab opening on the address's tab runs the tests",
       %{conn: conn, pipeline: pipeline, saved: saved} do
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/pipelines?pipeline_tab=tests",
      "stored" => nil
    })

    render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
    render_async(view, 10_000)

    assert has_element?(view, "[id$='-test-#{saved.id}-result'][data-outcome='passed']")
  end

  describe "the test's panel" do
    defp click_step(view), do: render_hook(view, "select_node", %{"path" => "after/0"})

    test "entering Tests picks the first test; its sidebar shows the summary",
         %{conn: conn, pipeline: pipeline, saved: saved} do
      view = open_tests(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-test-#{saved.id}-pick[aria-pressed='true']")
      assert has_element?(view, "#pipeline-flow-pte-name", saved.name)

      assert has_element?(
               view,
               "#pipeline-flow-test-panel-result[data-outcome='passed']",
               "Passed"
             )

      refute has_element?(view, "#pipeline-flow-test-panel-close")

      # The run's total on its row, where the time went in the sidebar.
      assert has_element?(view, "#pipeline-flow-test-#{saved.id}-duration")
      assert has_element?(view, "#pipeline-flow-test-panel-timings", "Total")

      for phase <-
            ~w(setup_us match_us prepare_us request_us request_body_us response_us collect_us assert_us other_us) do
        assert has_element?(view, "#pipeline-flow-test-panel-timings-#{phase}")
      end
    end

    test "a reload restores Tests with a test picked", %{
      conn: conn,
      pipeline: pipeline,
      saved: saved
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")
      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-test-#{saved.id}-pick[aria-pressed='true']")
    end

    test "?pipeline_test= opens Tests with that test picked, and leaves the address",
         %{
           conn: conn,
           pipeline: pipeline,
           saved: saved,
           admin: admin,
           tenant: tenant,
           exchange: ex
         } do
      {:ok, second} = PipelineTests.save_from_exchange(ex.id, pipeline.id, admin, tenant.id)
      refute second.id == saved.id

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests&pipeline_test=#{second.id}")

      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-test-#{second.id}-pick[aria-pressed='true']")
      refute has_element?(view, "#pipeline-flow-test-#{saved.id}-pick[aria-pressed='true']")

      # On an open flow, a patch to it picks the test and the parameter goes.
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

      render_patch(
        view,
        ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests&pipeline_test=#{second.id}"
      )

      assert has_element?(view, "#pipeline-flow-test-#{second.id}-pick[aria-pressed='true']")
      assert_patch(view, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")
    end

    test "History and Delete are in the sidebar, not on the row",
         %{conn: conn, pipeline: pipeline, saved: saved} do
      view = open_tests(conn, pipeline)
      row = "#pipeline-flow-test-#{saved.id}"

      refute has_element?(view, "#{row} #{row}-history-toggle")
      refute has_element?(view, "#{row} #{row}-delete")
      assert has_element?(view, "#pipeline-flow-test-panel #{row}-delete")
      assert has_element?(view, "#pipeline-flow-test-panel #{row}-history-toggle")
      refute has_element?(view, "#{row}-edit")

      view |> element("#{row}-history-toggle") |> render_click()
      assert has_element?(view, "#pipeline-flow-test-panel #{row}-history")
    end

    test "a step shows the test's part of it, its close the summary",
         %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)
      click_step(view)

      refute has_element?(view, "#pipeline-flow-details")
      refute has_element?(view, "#pipeline-flow-test-panel")
      assert has_element?(view, "#pipeline-flow-pte-section-close")

      render_hook(view, "close_node", %{})
      assert has_element?(view, "#pipeline-flow-test-panel")
      refute has_element?(view, "#pipeline-flow-test-tabs")
    end

    test "a step has a Test tab beside it, with the run's timings",
         %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)
      click_step(view)

      assert has_element?(view, "#pipeline-flow-test-tabs", "Test")
      refute has_element?(view, "#pipeline-flow-test-panel-timings")

      render_click(view, "flow_test_panel", %{"tab" => "test"})
      assert has_element?(view, "#pipeline-flow-test-panel-timings", "Total")
      refute has_element?(view, "#pipeline-flow-pte-section-close")

      # Picking a step again shows its part.
      click_step(view)
      refute has_element?(view, "#pipeline-flow-test-panel-timings")
      assert has_element?(view, "#pipeline-flow-pte-section-close")
    end

    test "Tests has no pipeline Edit, and entering it stops the pipeline's editing",
         %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)
      assert has_element?(view, "#pipeline-flow-test-edit", "Edit")
      refute has_element?(view, "#pipeline-flow-edit")

      # Stale, from a page drawn before the tab changed.
      render_click(view, "flow_edit", %{})
      refute has_element?(view, "#pipeline-flow-edit-save")

      view
      |> element("#pipeline-flow-mode button[phx-value-tab='configuration']")
      |> render_click()

      assert has_element?(view, "#pipeline-flow-edit-save")

      view |> element("#pipeline-flow-mode-tests") |> render_click()
      refute has_element?(view, "#pipeline-flow-edit-save")
      click_step(view)
      assert has_element?(view, "#pipeline-flow-test-editor")
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "an address naming Parallel shows the test's columns, not the pipeline",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel&pipeline_tab=tests")

      render_async(view, 10_000)

      assert has_element?(view, "[id$=pte-column-request]")
      assert has_element?(view, "#pipeline-flow-test-edit")
      refute has_element?(view, "#pipeline-flow-parallel-save")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "Parallel draws the test in columns, a step's part opening in the list",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "flow_layout", %{"layout" => "parallel"})
      assert has_element?(view, "#pipeline-editor-form")

      view |> element("#pipeline-flow-mode-tests") |> render_click()
      render_async(view, 10_000)

      refute has_element?(view, "#pipeline-editor-form")
      assert has_element?(view, "#pipeline-flow[data-layout=parallel]")
      assert has_element?(view, "#pipeline-flow-tests-panel")
      assert has_element?(view, "[id$=pte-column-test]")
      assert has_element?(view, "[id$=pte-column-expectations]")

      row = "[id$=pte-step-row-0]"
      assert has_element?(view, "#{row}[aria-expanded=false]")
      view |> element(row) |> render_click()
      assert has_element?(view, "#{row}[aria-expanded=true]")
      assert has_element?(view, "[id$=pte-step-fields]")

      view |> element(row) |> render_click()
      refute has_element?(view, "[id$=pte-step-fields]")

      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, "#pipeline-flow[data-layout=canvas]")
      assert has_element?(view, "#pipeline-flow-test-panel")
    end

    test "Edit from Parallel edits the test there", %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)
      render_hook(view, "flow_layout", %{"layout" => "parallel"})

      view |> element("#pipeline-flow-test-edit") |> render_click()

      assert has_element?(view, "#pipeline-flow-test-bar")
      assert has_element?(view, "#pipeline-flow[data-layout=parallel]")
      assert has_element?(view, "[id$=pte-column-request]")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "Text shows the picked test, read-only, never the pipeline",
         %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)

      render_hook(view, "flow_layout", %{"layout" => "text"})

      assert has_element?(view, "#pipeline-flow[data-layout=text]")
      assert has_element?(view, "#pipeline-flow-tests-panel")
      assert view |> element("[id$=pipeline-test-text-source]") |> render() =~ "expectations:"
      refute has_element?(view, "#pipeline-flow-parallel")
      refute has_element?(view, "#pipeline-flow-test-bar")

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: Changed\n"})

      refute view |> element("[id$=pipeline-test-text-source]") |> render() =~ "Changed"

      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, "#pipeline-flow[data-layout=canvas]")
    end

    test "Text from Configuration goes on as the test's in Tests",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")

      view |> element("#pipeline-flow-mode-tests") |> render_click()
      render_async(view, 10_000)

      assert has_element?(view, "[id$=pipeline-test-text-source]")
      refute has_element?(view, "#pipeline-flow-parallel")
    end

    test "a read-only member has the sidebar with History, and no Edit test",
         %{conn: conn, tenant: tenant, pipeline: pipeline, saved: saved} do
      member = MaskingFixtures.member(tenant, "log_viewer")
      view = open_tests(log_in_user(conn, member), pipeline)

      row = "#pipeline-flow-test-#{saved.id}"
      assert has_element?(view, "#pipeline-flow-test-panel #{row}-history-toggle")
      refute has_element?(view, "#pipeline-flow-test-edit")
      refute has_element?(view, "#{row}-delete")
    end
  end

  describe "the pages" do
    setup %{tenant: tenant, pipeline: pipeline, admin: admin, exchange: exchange} do
      # 22 tests.
      tests =
        for _n <- 1..21 do
          {:ok, test} =
            PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

          test
        end

      {:ok, tests: tests}
    end

    defp test_rows(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pipeline-flow-tests button[id$='-pick']")
      |> Enum.count()
    end

    defp tests_page(view, number) do
      view
      |> element("#pipeline-flow-tests-pager button[phx-value-page='#{number}']")
      |> render_click()
    end

    defp tests_address(view), do: :sys.get_state(view.pid).socket.assigns.current_uri

    test "20 a page in the address; the counts and the run cover every test",
         %{conn: conn, pipeline: pipeline} do
      view = open_tests(conn, pipeline)

      assert test_rows(view) == 20
      assert has_element?(view, "#pipeline-flow-tests-summary", "22 passing")

      tests_page(view, 2)
      assert test_rows(view) == 2
      assert tests_address(view) =~ "pipelines_tests_page=2"
      assert has_element?(view, "#pipeline-flow-tests-summary", "22 passing")
      assert map_size(:sys.get_state(view.pid).socket.assigns.flow.tests.results) == 22
    end

    test "a test picked stays shown on another page", %{
      conn: conn,
      pipeline: pipeline,
      saved: saved
    } do
      view = open_tests(conn, pipeline)
      view |> element("#pipeline-flow-test-#{saved.id}-pick") |> render_click()

      tests_page(view, 2)

      refute has_element?(view, "#pipeline-flow-test-#{saved.id}-pick")
      assert has_element?(view, "#pipeline-flow-pte-name", saved.name)
      assert test_rows(view) == 2
    end

    test "a test saved from the preview shows its page",
         %{conn: conn, pipeline: pipeline, exchange: exchange} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      view |> element("#pipeline-flow-mode-tests") |> render_click()
      render_async(view, 10_000)

      view |> element("#pipeline-flow-tests-save-preview") |> render_click()

      assert test_rows(view) == 3
      assert tests_address(view) =~ "pipelines_tests_page=2"
    end

    test "a page past the end shows the last, garbage the first",
         %{conn: conn, pipeline: pipeline} do
      path = ~p"/pipelines/#{pipeline}/flow"

      {:ok, view, _html} = live(conn, path <> "?pipeline_tab=tests&pipelines_tests_page=9")
      assert test_rows(view) == 2
      assert tests_address(view) =~ "pipelines_tests_page=2"

      {:ok, view, _html} = live(conn, path <> "?pipeline_tab=tests&pipelines_tests_page=x")
      assert test_rows(view) == 20
      refute tests_address(view) =~ "pipelines_tests_page"
    end
  end
end
