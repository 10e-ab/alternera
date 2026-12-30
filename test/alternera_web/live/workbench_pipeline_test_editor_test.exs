defmodule AlterneraWeb.WorkbenchPipelineTestEditorTest do
  @moduledoc """
  The pipeline test editor as a Workbench item
  (`Workbench.PipelineTestEditorItem`): a new test of a pipeline refused
  without expectations, run, its result taken and saved (the tab re-keyed);
  a saved test edited, run against its new answer, its result taken and
  saved; read-only for a log viewer;
  and two of these tabs side by side without a duplicate id.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.Workbench.PipelineTestEditorItem
  alias AlterneraWeb.Workbench.Saved
  alias AlterneraWeb.WorkbenchLive

  setup do
    raise_module_level(WorkbenchLive, :info)

    for module <- [PipelineTestEditorItem, AlterneraWeb.PipelinesLive.TestsPanel] do
      raise_module_level(module, :error)
    end

    tenant = create_tenant(%{name: "WB ptest #{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Parts #{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]
            }
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp saved_test(%{tenant: tenant, admin: admin, pipeline: pipeline}) do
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
    test
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp tab_keys(view, strip \\ "#workbench-tabs") do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{strip} [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp select_tab(view, tab, prefix \\ "p0-"),
    do: click(view, "##{prefix}pte-tabs [data-tab-item][phx-value-tab='#{tab}']")

  defp outcome(view, prefix \\ "p0-") do
    render_async(view, 10_000)

    view
    |> element("##{prefix}pte-outcome")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-outcome")
    |> List.first()
  end

  defp counts_text(view),
    do:
      view |> element("#p0-pte-counts") |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  defp tests_of(ctx) do
    {:ok, tests} =
      PipelineTest.list_for_pipeline(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    tests
  end

  defp assert_unique_ids(view) do
    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id]")
      |> LazyHTML.attribute("id")

    twice = for {id, count} <- Enum.frequencies(ids), count > 1, do: id
    assert twice == [], "ids drawn more than once: #{inspect(twice)}"
    ids
  end

  test "a new test is refused without expectations, then run, taken and saved", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:new?pipeline=#{ctx.pipeline.id}")

    assert [new_key] = tab_keys(view)
    assert "pipeline-test:new:" <> _uuid = new_key
    assert has_element?(view, "#p0-pte-owner", ctx.pipeline.name)
    # The request body is a textarea with a find box over it.
    assert has_element?(
             view,
             "#p0-pte-input-body-find[data-mode='textarea'][data-target-id='p0-pte-input-body']"
           )

    assert has_element?(view, "#p0-pte-input-body-find-mirror")
    assert has_element?(view, "#p0-pte-save-note")

    # Asked again for the same pipeline: the tab already open.
    open(view, "pipeline-test:new?pipeline=#{ctx.pipeline.id}")
    assert tab_keys(view) == [new_key]

    click(view, "#p0-pte-save")
    assert has_element?(view, "#p0-pte-error", "take its result as expectations")
    assert tests_of(ctx) == []

    view |> form("#p0-pte-heading-form", %{"name" => "Parts by hand"}) |> render_change()
    assert has_element?(view, "#p0-pte-dirty")

    click(view, "#p0-pte-run")
    assert outcome(view) == "passed"
    assert has_element?(view, "#p0-pte-against", "saved pipeline")

    click(view, "#p0-pte-take")
    refute has_element?(view, "#p0-pte-save-note")
    assert has_element?(view, "#p0-pte-tabs", "Expectations")

    click(view, "#p0-pte-save")

    assert [%PipelineTest{name: "Parts by hand"} = saved] = tests_of(ctx)
    assert tab_keys(view) == ["pipeline-test:#{saved.id}"]
    refute has_element?(view, "#p0-pte-dirty")

    saved = Ash.load!(saved, :stubs, authorize?: false, tenant: ctx.tenant.id)
    assert [%{kind: :upstream, status_code: 200}] = saved.stubs
    assert PipelineTests.run(saved, ctx.tenant.id).outcome == :passed
  end

  # LiveView sends a select's phx-change only from inside a form; outside
  # one the browser throws and the row never changes (a test cannot see
  # that, so it checks the select sits in the form).
  test "an assertion's type and operator change from inside a form", ctx do
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:new?pipeline=#{ctx.pipeline.id}")
    select_tab(view, "expectations")

    view |> element("#p0-pte-expectations-form button", "+ Add Assertion") |> render_click()
    type = "#p0-pte-expectations-form select[name='assertion_type__0']"
    assert has_element?(view, type)

    view |> element(type) |> render_change(%{"assertion_type__0" => "response_body"})

    assert has_element?(
             view,
             "#p0-pte-expectations-form select[name='assertion_operator__0'] " <>
               "option[value='not_contains']",
             "Does Not Contain"
           )
  end

  test "a saved test edited: a new answer fails, its result taken passes, and it saves", ctx do
    test = saved_test(ctx)
    [upstream] = Enum.filter(test.stubs, &(&1.kind == :upstream))
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    key = "pipeline-test:#{test.id}"
    open(view, key)

    assert has_element?(view, "#p0-pte-name[value='#{test.name}']")
    refute has_element?(view, "#p0-pte-save-note")

    view |> form("#p0-pte-heading-form", %{"name" => "Parts, edited"}) |> render_change()

    select_tab(view, "answers")

    view
    |> form("#p0-pte-answers-form", %{"stubs" => %{upstream.id => %{"status_code" => "201"}}})
    |> render_change()

    assert has_element?(view, "#p0-pte-stub-#{upstream.id}-status[value='201']")

    click(view, "#p0-pte-run")
    assert outcome(view) == "failed"
    assert has_element?(view, "#p0-pte-result-failures", "status code")
    assert has_element?(view, "#p0-pte-result-failure-0-why.text-orange-700")
    assert has_element?(view, "details#p0-pte-result-failure-0-values:not([open])", "Actual")
    [_, held, total] = Regex.run(~r/(\d+) of (\d+) assertions held/, counts_text(view))
    assert String.to_integer(held) < String.to_integer(total)

    click(view, "#p0-pte-take")
    click(view, "#p0-pte-run")
    assert outcome(view) == "passed"
    assert [_, same, same] = Regex.run(~r/(\d+) of (\d+) assertions held/, counts_text(view))

    click(view, "#p0-pte-save")
    assert_push_event(view, "notification", %{type: "success"})
    assert tab_keys(view) == [key]

    stored =
      Ash.get!(PipelineTest, test.id, authorize?: false, tenant: ctx.tenant.id, load: [:stubs])

    assert stored.name == "Parts, edited"
    assert [%{status_code: 201}] = Enum.filter(stored.stubs, &(&1.kind == :upstream))

    # Read again: the saved values.
    click(view, "#workbench-close")
    assert tab_keys(view) == []
    open(view, key)
    assert has_element?(view, "#p0-pte-name[value='Parts, edited']")
    select_tab(view, "answers")
    [upstream] = Enum.filter(stored.stubs, &(&1.kind == :upstream))
    assert has_element?(view, "#p0-pte-stub-#{upstream.id}-status[value='201']")
  end

  test "unsaved changes ask before the tab closes", ctx do
    test = saved_test(ctx)
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:#{test.id}")

    view |> form("#p0-pte-heading-form", %{"name" => "Changed"}) |> render_change()
    click(view, "#workbench-close")
    assert has_element?(view, "#wb-pipeline-test-editor-close-warning")

    click(view, "#wb-pipeline-test-editor-close-stay")
    refute has_element?(view, "#wb-pipeline-test-editor-close-warning")
    assert has_element?(view, "#p0-pte-name[value='Changed']")

    click(view, "#workbench-close")
    click(view, "#wb-pipeline-test-editor-close-discard")
    assert tab_keys(view) == []
  end

  test "unsaved changes ask before a switch to another Workbench", ctx do
    test = saved_test(ctx)
    {:ok, erp} = Saved.create(ctx.admin, ctx.tenant.id, "erp", %{})
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:#{test.id}")
    # The latest named Workbench came back on `init`: the tab is in it.
    assert has_element?(view, "#workbench-state[data-name='#{erp.name}']")
    view |> form("#p0-pte-heading-form", %{"name" => "Changed"}) |> render_change()

    render_hook(view, "switch", %{"id" => "scratch"})

    assert has_element?(view, "#workbench-state[data-name='erp']")
    assert has_element?(view, "#wb-pipeline-test-editor-close-warning")
    assert has_element?(view, "#p0-pte-name[value='Changed']")
  end

  test "a one-sided header rule says its side, and Both sides widens it", ctx do
    test =
      ctx
      |> saved_test()
      |> Ash.Changeset.for_update(:update, %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "type" => "response_header", "reason" => "every run"}
            ]
          }
        }
      })
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:#{test.id}")
    select_tab(view, "ignore")

    assert view |> element("#p0-pte-ignored-headers-0-side") |> render() =~ "response only"
    click(view, "#p0-pte-ignored-headers-0-both-sides")
    refute has_element?(view, "#p0-pte-ignored-headers-0-side")
    assert has_element?(view, "#p0-pte-ignored-headers input[value='x-request-id']")
  end

  test "a failing header offers Ignore this header", ctx do
    test = saved_test(ctx)
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:#{test.id}")

    # The pipeline no longer sets X-Part.
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: []})
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

    click(view, "#p0-pte-run")
    assert outcome(view) == "failed"

    view |> element("#p0-pte-result-failures button", "Ignore this header") |> render_click()
    select_tab(view, "ignore")
    assert has_element?(view, "#p0-pte-ignored-headers input[value='x-part']")

    click(view, "#p0-pte-run")
    assert outcome(view) == "passed"
  end

  test "a log viewer sees the test read-only", ctx do
    test = saved_test(ctx)
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = ctx.conn |> log_in_user(viewer) |> mount_workbench()
    open(view, "pipeline-test:#{test.id}")

    assert has_element?(view, "#p0-pte-read-only")
    assert has_element?(view, "h3#p0-pte-name", test.name)
    assert has_element?(view, "#p0-pte-request-fields[disabled]")
    refute has_element?(view, "#p0-pte-save")
    refute has_element?(view, "#p0-pte-run")
    refute has_element?(view, "#p0-pte-label-new")

    # A new test does not open for them.
    open(view, "pipeline-test:new?pipeline=#{ctx.pipeline.id}")
    assert tab_keys(view) == ["pipeline-test:#{test.id}"]
  end

  test "two tabs side by side draw no id twice", ctx do
    one = saved_test(ctx)
    two = saved_test(ctx)
    view = ctx.conn |> log_in_user(ctx.admin) |> mount_workbench()
    open(view, "pipeline-test:#{one.id}")
    open(view, "pipeline-test:#{two.id}")
    click(view, "#workbench-split-right")

    assert has_element?(view, "#workbench-pane-0 #p0-pte-heading")
    assert has_element?(view, "#workbench-pane-1 #p1-pte-heading")
    assert_unique_ids(view)

    for {tab, prefix} <- [{"answers", "p0-"}, {"answers", "p1-"}],
        do: select_tab(view, tab, prefix)

    assert_unique_ids(view)

    for {tab, prefix} <- [{"expectations", "p0-"}, {"expectations", "p1-"}],
        do: select_tab(view, tab, prefix)

    assert has_element?(view, "#p1-pte-assertion-group-")
    assert_unique_ids(view)

    click(view, "#p1-pte-run")
    assert outcome(view, "p1-") == "passed"
    refute has_element?(view, "#p0-pte-outcome")
    assert_unique_ids(view)
  end
end
