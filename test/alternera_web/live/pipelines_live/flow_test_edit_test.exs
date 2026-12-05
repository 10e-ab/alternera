defmodule AlterneraWeb.PipelinesLive.FlowTestEditTest do
  @moduledoc """
  A test on the flow (`FlowTestFacts`, `FlowTestEditing`, `FlowTestSidebar`):
  the normal diagram carries the picked test's facts at its nodes' bottoms;
  the footer's Edit enters test edit mode; without editing, the sidebar
  shows the test read-only; a read-only member sees it all disabled; and a
  run result taken or stored keeps and reports a step's assertions.

  The rest of a test on the flow is in
  `AlterneraWeb.PipelinesLive.FlowTestEditSidebarTest` (the sidebar, node by
  node) and `AlterneraWeb.PipelinesLive.FlowTestEditDraftsTest` (unsaved
  changes, New test, the Workbench); the three share
  `AlterneraWeb.FlowTestEditHelpers` and run side by side.

  Each test's editing session is keyed by its own pipeline, and it carries
  its opener's `$callers` (sandbox connection, gate override, settings-cache
  instance), so the application's supervisor and registry are shared
  without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.FlowTestEditHelpers

  alias Alternera.ExportImport.Exporter
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTests

  @p "#pipeline-flow-pte"
  @bar "#pipeline-flow-test-bar"
  @sidebar "#pipeline-flow-test-editor"
  @step_path "implementation/0"
  @call_path "before/0"

  setup :setup_flow_test_edit

  describe "the facts" do
    test "each node shows the test's, the normal diagram around them", ctx do
      view = open_tests(ctx.conn, ctx.pipeline)
      pick(view, ctx.saved)

      assert has_element?(view, "[id='pipeline-flow-node-#{@step_path}']")
      assert has_element?(view, "#pipeline-flow-test-method", "GET")
      assert facts(view, @step_path) =~ "Mocked 200"
      refute has_element?(view, "#{@bar}")

      render_async(view, 10_000)
      assert has_element?(view, "#pipeline-flow-test-outcome", "Passed")
      # The test's own assertions sit under the Response end, outlined.
      assert facts(view, "response") =~ "passed"
      assert has_element?(view, "#pipeline-flow-node-response.alternera-flow-terminal-tested")

      assert has_element?(
               view,
               "[id='pipeline-flow-node-#{@step_path}'].alternera-flow-node-tested"
             )
    end

    test "the request sent is counted on the Upstream; a switched-off one nowhere", ctx do
      row = fn type, fields ->
        Map.merge(%{"id" => Ecto.UUID.generate(), "type" => type, "enabled" => true}, fields)
      end

      status = row.("status_code", %{"operator" => "equals", "value" => "200"})
      off = row.("status_code", %{"operator" => "equals", "value" => "500", "enabled" => false})
      sent = row.("request_method", %{"operator" => "equals", "value" => "GET"})

      expectations = %{
        "combinator" => "and",
        "enabled" => true,
        "assertions" => [status, off, sent],
        "groups" => [
          %{
            "combinator" => "and",
            "enabled" => false,
            "assertions" => [row.("status_code", %{"operator" => "equals", "value" => "404"})],
            "groups" => []
          }
        ]
      }

      ctx.saved
      |> Ash.Changeset.for_update(:update, %{expectations: expectations})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      view = open_tests(ctx.conn, ctx.pipeline)
      pick(view, ctx.saved)

      # One on each, the switched-off two not counted, not even as waiting.
      assert fact_texts(view, "response") == ["1 assertion passed"]
      assert fact_texts(view, @step_path) == ["Mocked 200", "1 assertion passed"]
    end

    test "Request shows one method, the test's, over a previewed exchange", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}")

      assert request_methods(view) == ["GET"]

      click(view, "#pipeline-flow-mode-tests")
      render_async(view, 10_000)
      pick(view, ctx.saved)
      click(view, "#pipeline-flow-mode [phx-value-tab='configuration']")

      # The exchange is previewed again: its method is what would double.
      assert has_element?(view, "#pipeline-flow-request-facts")
      assert has_element?(view, "#pipeline-flow-test-method", "GET")
      assert request_methods(view) == ["GET"]
    end

    test "a Called assertion says what it counted, and a miss says so", ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      node_at(view, @call_path)
      click(view, "#{@p}-step-add-called")
      assert facts(view, @call_path) =~ "Spy: 1 assertion"

      click(view, "#{@p}-run")
      render_async(view, 10_000)
      assert facts(view, @call_path) =~ "Spy: 1 passed"
      assert has_element?(view, "[id='pipeline-flow-facts-#{@call_path}'] [data-tone='pass']")

      [%{"id" => id}] =
        view |> called_draft()

      view
      |> form("#{@p}-step-form", %{"assertions" => %{id => %{"value" => "2"}}})
      |> render_change()

      click(view, "#{@p}-run")
      render_async(view, 10_000)
      assert facts(view, @call_path) =~ "Spy: 1 failed"
      assert has_element?(view, "[id='pipeline-flow-facts-#{@call_path}'] [data-tone='fail']")

      assert has_element?(
               view,
               "[id^='pipeline-flow-pte-assertion-'][id$='-reason']",
               "called 1 time"
             )
    end
  end

  test "the footer's Edit enters edit mode, keeps the node, and Done goes back", ctx do
    view = open_tests(ctx.conn, ctx.pipeline)

    # One test is always picked.
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")
    refute has_element?(view, "#pipeline-flow-edit")
    refute has_element?(view, "#pipeline-flow-test-panel-close")
    refute has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-edit")
    assert has_element?(view, "#{@sidebar}[data-test-view]")

    node_at(view, @call_path)
    assert has_element?(view, "#{@p}-step-fields[disabled]")
    click(view, "#pipeline-flow-test-edit")

    assert has_element?(view, "#{@bar}-name", ctx.saved.name)
    refute has_element?(view, "#pipeline-flow-test-edit")
    refute has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "#{@p}-step-add-called")

    click(view, "#{@bar}-done")
    refute has_element?(view, @bar)
    assert has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "#{@p}-step-fields[disabled]")
  end

  describe "without editing, the sidebar shows it all, read-only" do
    setup ctx, do: {:ok, view: open_tests(ctx.conn, ctx.pipeline)}

    test "no node: the test, Store seed, Ignore, Last run and History", %{view: view} = ctx do
      render_async(view, 10_000)
      assert has_element?(view, "h3#{@p}-name")
      assert has_element?(view, "#{@sidebar} [data-tab-item][phx-value-tab='ignore']")
      assert has_element?(view, "#pipeline-flow-test-panel-result", "Passed")
      assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-history-toggle")
      refute has_element?(view, "#{@p}-section-close")
    end

    test "each node, disabled, with nothing to add", %{view: view} do
      node_at(view, "request")
      assert has_element?(view, "#{@p}-section-title", "Request")
      assert has_element?(view, "#{@p}-request-form")

      node_at(view, @step_path)
      assert has_element?(view, "#{@p}-section-title", "Upstream")
      assert has_element?(view, "#{@p}-step-fields[disabled]")
      refute has_element?(view, "#{@p}-step-add-called")

      node_at(view, "response")
      assert has_element?(view, "#{@p}-section-title", "Response")
      refute has_element?(view, "#pipeline-flow-node-details")
    end

    test "Response shows each expectation's result", %{view: view} do
      render_async(view, 10_000)
      node_at(view, "response")
      assert has_element?(view, "[id^='pipeline-flow-pte-assertion-'][id$='-result']", "Passed")
    end

    test "an end picked goes when another tab is shown", %{view: view} do
      node_at(view, "response")
      click(view, "#pipeline-flow-mode button[phx-value-tab='configuration']")
      refute has_element?(view, @sidebar)
    end
  end

  test "picking the picked row keeps it; deleting it picks the next", ctx do
    {:ok, other} =
      PipelineTests.save_from_exchange(ctx.exchange.id, ctx.pipeline.id, ctx.admin, ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    pick(view, ctx.saved)
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")
    pick(view, ctx.saved)
    assert has_element?(view, "#pipeline-flow-test-#{ctx.saved.id}-pick[aria-pressed='true']")

    click(view, "#pipeline-flow-test-#{ctx.saved.id}-delete")
    assert has_element?(view, "#pipeline-flow-test-#{other.id}-pick[aria-pressed='true']")
  end

  test "a read-only member has no Edit, and sees the test", ctx do
    member = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = ctx.conn |> log_in_user(member) |> open_tests(ctx.pipeline)

    refute has_element?(view, "#pipeline-flow-test-edit")
    assert has_element?(view, "#{@sidebar}[data-test-view]")
    assert has_element?(view, "h3#{@p}-name")
  end

  test "suggestions add what the run recorded, and a new row is filled", ctx do
    view = ctx.conn |> open_tests(ctx.pipeline)
    render_async(view, 10_000)
    click(view, "#pipeline-flow-test-edit")
    node_at(view, @call_path)

    assert has_element?(view, "#{@p}-suggestions [data-source='run']", "Called exactly 1")
    view |> element("#{@p}-suggestions button", "Called exactly 1") |> render_click()
    refute has_element?(view, "#{@p}-suggestions", "Called exactly 1")

    refute has_element?(view, "#{@p}-step-add-step_outcome")
    click(view, "#{@p}-step-add-step_output")
    click(view, "#{@p}-save")

    assert [
             %{"type" => "step_called", "value" => 1},
             %{"type" => "step_output", "value" => value}
           ] = step_assertions(ctx, ctx.saved)

    assert value != ""
    assert PipelineTests.run(stored(ctx, ctx.saved), ctx.tenant.id).outcome == :passed
  end

  test "a run result taken keeps the step's assertions, and the run passes", ctx do
    upstream = upstream(ctx, ctx.saved)
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    node_at(view, @step_path)

    view
    |> form("#{@p}-answers-form", %{"stubs" => %{upstream.id => %{"status_code" => "201"}}})
    |> render_change()

    click(view, "#{@p}-run")
    render_async(view, 10_000)
    assert has_element?(view, "#pipeline-flow-test-outcome", "Failed")

    click(view, "#{@p}-take")
    click(view, "#{@p}-save")

    assert has_element?(view, "#pipeline-flow-tests-notice", "Saved test")
    render_async(view, 10_000)

    saved = stored(ctx, ctx.saved)
    assert [%{"type" => "step_called"}] = Compare.step_assertions(saved.expectations)
    assert PipelineTests.run(saved, ctx.tenant.id).outcome == :passed
  end

  test "a stored run reports a step's assertion, and an export carries it", ctx do
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    click(view, "#{@p}-save")
    render_async(view, 10_000)
    click(view, "#{@bar}-done")

    click(view, "#pipeline-flow-tests-run-saved")
    render_async(view, 10_000)

    assert [%{outcome: :passed}] = PipelineTests.history(ctx.saved, ctx.tenant.id)
    [stored] = Ash.read!(PipelineTestResult, authorize?: false, tenant: ctx.tenant.id)
    assert inspect(stored.assertion_results) =~ "step_called"

    [exported] =
      Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      |> Exporter.export_pipeline()
      |> Map.fetch!("tests")

    assert [%{"type" => "step_called"}] = Compare.step_assertions(exported["expectations"])
  end

  test "an existing test keeps loading, and saving it changes no expectations", ctx do
    before = stored(ctx, ctx.saved)
    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    rename(view, "Renamed")
    click(view, "#{@p}-save")

    now = stored(ctx, ctx.saved)
    assert now.name == "Renamed"
    assert now.expectations == before.expectations
    assert PipelineTests.run(now, ctx.tenant.id).outcome == :passed
  end
end
