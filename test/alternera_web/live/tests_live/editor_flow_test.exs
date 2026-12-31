defmodule AlterneraWeb.TestsLive.EditorFlowTest do
  @moduledoc """
  The test editor's Horizontal and Vertical layouts
  (`TestsLive.Editor.FlowMode`): one mock or spy on a canvas, each node's
  contents in the panel beside it, the last run's outcomes on the nodes.
  """

  # Each test's session is keyed by its own tenant and test, and the
  # PubSub topic it hears test writes on is the tenant's, so the
  # application's supervisor and registry are shared without one test
  # seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.TestsLive.Editor.FlowMode

  @request_id "6b2b1a3e-0000-4000-8000-000000000001"
  @answer_id "6b2b1a3e-0000-4000-8000-000000000002"
  @failing_id "6b2b1a3e-0000-4000-8000-000000000003"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test flow #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    {:ok, conn: log_in_user(conn, ada), tenant: tenant}
  end

  defp stored(ctx, attrs) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            name: "Flow test #{System.unique_integer([:positive])}",
            enabled: true,
            priority: 50,
            host_pattern: "flow.example.com",
            conditions: %{
              "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
              "1" => %{"type" => "url", "operator" => "starts_with", "pattern" => "https://flow"},
              "2" => %{
                "type" => "header",
                "field" => "x-env",
                "operator" => "equals",
                "value" => "off",
                "enabled" => false
              }
            }
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    key = Sessions.key(ctx.tenant.id, :test, test.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    test
  end

  defp mock(ctx) do
    stored(ctx, %{
      type: :mock,
      status_code: 201,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      assertions: %{
        "request" => %{
          "combinator" => "and",
          "assertions" => [
            %{
              "id" => @request_id,
              "type" => "request_method",
              "operator" => "equals",
              "value" => "GET"
            }
          ],
          "groups" => []
        }
      }
    })
  end

  defp spy(ctx) do
    stored(ctx, %{
      type: :spy,
      status_code: 200,
      assertions: %{
        "combinator" => "and",
        "assertions" => [
          %{"id" => @answer_id, "type" => "status_code", "operator" => "equals", "value" => 200}
        ],
        "groups" => [
          %{
            "combinator" => "or",
            "assertions" => [
              %{
                "id" => @failing_id,
                "type" => "response_body",
                "operator" => "contains",
                "value" => "CET"
              }
            ],
            "groups" => []
          }
        ]
      }
    })
  end

  defp run(ctx, test, result, results) do
    TestExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      test_id: test.id,
      match_type: :conditions,
      execution_type: test.type,
      execution_result: result,
      assertion_results: results
    })
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp open(ctx, test, layout) do
    {:ok, view, _html} =
      live_test_editor(ctx.conn, "/tests/#{test.id}/edit?test_layout=#{layout}")

    view
  end

  defp reader(ctx, test, layout) do
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer", %{name: "Lee"})

    {:ok, view, _html} =
      live_test_editor(
        log_in_user(build_conn(), viewer),
        "/tests/#{test.id}/edit?test_layout=#{layout}"
      )

    view
  end

  test "a mock runs from the request through its answer, which opens beside it", ctx do
    view = reader(ctx, mock(ctx), "horizontal")

    assert has_element?(view, "#p0-test-layout-horizontal[aria-checked='true']")
    assert has_element?(view, "#p0-test-flow-horizontal[data-url-orientation='horizontal']")
    refute has_element?(view, "#p0-test-editor-fields")

    for node <- ~w(test request match request_assertions answer response) do
      assert has_element?(view, "#p0-test-flow-horizontal-node-#{node}")
    end

    refute has_element?(view, "#p0-test-flow-horizontal-node-upstream")
    assert has_element?(view, "#p0-test-flow-horizontal-node-answer[data-selected]")
    assert has_element?(view, "#p0-test-flow-horizontal-panel", ~s({"ok":true}))
    # The answer's body can be searched.
    assert has_element?(
             view,
             "#p0-test-flow-horizontal-panel-answer-body-find[data-mode='textarea'][data-target-id='p0-test-flow-horizontal-panel-answer-body']"
           )

    assert has_element?(view, "textarea#p0-test-flow-horizontal-panel-answer-body")
    assert has_element?(view, "#p0-test-flow-horizontal-panel-answer-body-find-mirror")
    assert has_element?(view, "#p0-test-flow-horizontal-node-request", "GET")
    assert has_element?(view, "#p0-test-flow-horizontal-node-match", "flow.example.com")
    assert has_element?(view, "#p0-test-flow-horizontal-last-run", "None yet")
  end

  test "a spy shows who answers and asserts on the answer, groups included", ctx do
    test = spy(ctx)

    run(ctx, test, :failure, %{
      "assertions" => [
        %{"assertion_id" => @answer_id, "passed" => true},
        %{"assertion_id" => @failing_id, "passed" => false}
      ]
    })

    view = reader(ctx, test, "vertical")

    assert has_element?(view, "#p0-test-flow-vertical-node-upstream", "Whoever answers")
    refute has_element?(view, "#p0-test-flow-vertical-node-answer")
    assert has_element?(view, "#p0-test-flow-vertical-node-response_assertions", "1 failed of 2")
    assert has_element?(view, "#p0-test-flow-vertical-node-response", "Failed")
    assert has_element?(view, "#p0-test-flow-vertical-panel details", "Status code")
    assert has_element?(view, "#p0-test-flow-vertical-panel details", "contains CET")
  end

  test "a click picks a node, the panel closes, and a change of layout draws it", ctx do
    test = mock(ctx)
    view = reader(ctx, test, "parallel")
    assert has_element?(view, "#p0-test-editor-fields")
    refute has_element?(view, "#p0-test-flow-horizontal")

    view |> element("#p0-test-layout-horizontal") |> render_click()
    assert has_element?(view, "#p0-test-flow-horizontal")
    refute has_element?(view, "#p0-test-editor-fields")

    editor = with_target(view, "#p0-test-editor-component-#{test.id}")
    render_click(editor, "select_node", %{"path" => "match"})
    assert has_element?(view, "#p0-test-flow-horizontal-node-match", "2 conditions")
    assert has_element?(view, "#p0-test-flow-horizontal-panel", "starts_with https://flow")
    assert has_element?(view, "#p0-test-flow-horizontal-panel", "x-env equals off (off)")

    view |> element("#p0-test-flow-horizontal-panel-close") |> render_click()
    refute has_element?(view, "#p0-test-flow-horizontal-panel")

    view |> element("#p0-test-layout-vertical") |> render_click()
    assert has_element?(view, "#p0-test-flow-vertical")
    refute has_element?(view, "#p0-test-flow-horizontal")
  end

  test "Configuration always edits: a node's form stands beside the canvas", ctx do
    test = mock(ctx)
    view = open(ctx, test, "horizontal")
    assert has_element?(view, "#wb-test-editor-save")
    refute has_element?(view, "#p0-test-editor-edit")

    editor = with_target(view, "#p0-test-editor-component-#{test.id}")
    assert has_element?(view, "#p0-test-flow-edit.alternera-test-flow-edit[data-column='answer']")
    assert has_element?(view, "#p0-test-flow-edit #p0-test-editor-fields")
    assert has_element?(view, "#p0-test-flow-horizontal")
    refute has_element?(view, "#p0-test-flow-horizontal-panel")

    render_click(editor, "select_node", %{"path" => "request"})
    assert has_element?(view, "#p0-test-flow-edit[data-column='request']")

    render_click(editor, "select_node", %{"path" => "request_assertions"})
    assert has_element?(view, "#p0-test-flow-edit[data-column='request']")

    render_click(editor, "select_node", %{"path" => "match"})
    assert has_element?(view, "#p0-test-flow-edit[data-column='match']")
    assert has_element?(view, "[data-test-column='test'] > [data-test-column='match']")

    # Nothing to edit there: its panel, on the canvas.
    render_click(editor, "select_node", %{"path" => "response"})
    assert has_element?(view, "#p0-test-flow-edit[data-column='none']")
    assert has_element?(view, "#p0-test-flow-horizontal-panel")
  end

  test "Save is enabled only with something to save", ctx do
    test = mock(ctx)
    view = open(ctx, test, "parallel")
    _ = render(view)
    assert has_element?(view, "#wb-test-editor-save[disabled]")

    view
    |> form("#p0-test-editor-form", %{"test" => %{"priority" => "77"}})
    |> render_change()

    _ = render(view)
    refute has_element?(view, "#wb-test-editor-save[disabled]")

    other = mock(ctx)
    view = open(ctx, other, "parallel")
    _ = render(view)

    assert has_element?(view, "#p0-test-flow-edit[data-event='test_touched'][data-dirty='false']")
    render_click(with_target(view, "#p0-test-editor-component-#{other.id}"), "test_touched", %{})
    _ = render(view)
    refute has_element?(view, "#wb-test-editor-save[disabled]")

    {:ok, new, _html} = live_test_editor(ctx.conn, "/tests/new?type=mock")
    refute has_element?(new, "#wb-test-editor-save[disabled]")
  end

  test "someone who only reads gets the panels, and no form or Save", ctx do
    test = mock(ctx)
    view = reader(ctx, test, "horizontal")

    assert has_element?(view, "#p0-test-flow-horizontal-panel input[value='201']")
    refute has_element?(view, "#p0-test-flow-edit.alternera-test-flow-edit")
    refute has_element?(view, "#p0-test-editor-fields")
    refute has_element?(view, "#wb-test-editor-save")
  end

  test "a change put back as it was saved has nothing to save or discard", ctx do
    test = mock(ctx)
    view = open(ctx, test, "parallel")

    name = fn value ->
      view
      |> form("#p0-test-editor-form", %{"test" => %{"name" => value}})
      |> render_change(%{"_target" => ["test", "name"]})

      render(view)
    end

    name.("Changed")
    refute has_element?(view, "#wb-test-editor-save[disabled]")
    assert has_element?(view, "#p0-test-editing-discard")

    name.(test.name)
    assert has_element?(view, "#wb-test-editor-save[disabled]")
    refute has_element?(view, "#p0-test-editing-discard")
  end

  test "Executions and History only show, so their footer has no Save" do
    assert FlowMode.viewing?(%{editor_tab: :executions})
    assert FlowMode.viewing?(%{editor_tab: :history})
    refute FlowMode.viewing?(%{editor_tab: :configuration})
  end

  test "Text has the sidebar right of the text, on what the text holds", ctx do
    test = mock(ctx)
    view = open(ctx, test, "text")
    editor = with_target(view, "#p0-test-editor-component-#{test.id}")

    assert has_element?(view, ".alternera-test-text-side #p0-test-text")
    assert has_element?(view, "#p0-test-text-sidebar-output", ~s({"ok":true}))
    assert has_element?(view, "#p0-test-text-sidebar-assertions details")
    assert has_element?(view, "#wb-test-editor-save")

    render_click(editor, "test_text_change", %{
      "text" => "name: Renamed\ntype: mock\nstatus_code: 418\n"
    })

    assert has_element?(view, "#p0-test-text-sidebar-output input[value='418']")
  end

  test "values redacted before they were stored are not called identical", ctx do
    test = spy(ctx)

    run(ctx, test, :failure, %{
      "assertions" => [
        %{
          "assertion_id" => @answer_id,
          "assertion_type" => "status_code",
          "passed" => false,
          "expected" => "[REDACTED]",
          "actual" => "[REDACTED]"
        }
      ]
    })

    view = open(ctx, test, "horizontal")
    view |> element("#p0-test-tab-executions") |> render_click()
    html = render(view)

    assert html =~ "The compared values were redacted before they were stored."
    refute html =~ "Content is identical"
  end

  test "values that differ only in what is masked are not called identical", ctx do
    test = spy(ctx)

    header_result = fn expected, actual ->
      %{
        "assertions" => [
          %{
            "assertion_id" => @answer_id,
            "assertion_type" => "response_header",
            "passed" => false,
            "expected" => expected,
            "actual" => actual,
            "reason" => "Header 'authorization' has value '#{actual}' but expected '#{expected}'"
          }
        ]
      }
    end

    run(ctx, test, :failure, header_result.("want-SEKRIT", "seen-SEKRIT"))

    view = reader(ctx, test, "horizontal")
    view |> element("#p0-test-tab-executions") |> render_click()
    html = render(view)

    assert html =~ "The compared values look the same once they are masked for you."
    refute html =~ "Content is identical"
    refute html =~ "SEKRIT"

    # Whitespace alone, for a viewer who sees the values.
    other = spy(ctx)
    run(ctx, other, :failure, header_result.(~s({"a":1}), ~s({"a": 1})))

    view = open(ctx, other, "horizontal")
    view |> element("#p0-test-tab-executions") |> render_click()
    html = render(view)

    assert html =~ "Content is identical"
    refute html =~ "masked for you"
  end

  test "an edit in Text is on the canvas when the layout comes back", ctx do
    test = mock(ctx)
    view = open(ctx, test, "text")
    editor = with_target(view, "#p0-test-editor-component-#{test.id}")

    render_click(editor, "test_text_change", %{
      "text" => "name: Renamed\ntype: mock\nstatus_code: 418\n"
    })

    view |> element("#p0-test-layout-horizontal") |> render_click()
    assert has_element?(view, "#p0-test-flow-horizontal-node-answer", "418")
  end

  describe "Executions in every layout" do
    setup ctx do
      test = mock(ctx)

      older =
        run(ctx, test, :failure, %{
          "assertions" => [%{"assertion_id" => @request_id, "passed" => false}]
        })

      newer =
        run(ctx, test, :success, %{
          "assertions" => [%{"assertion_id" => @request_id, "passed" => true}]
        })

      {:ok, subject: test, older: older, newer: newer}
    end

    defp executions(ctx, layout) do
      view = open(ctx, ctx.subject, layout)
      view |> element("#p0-test-tab-executions") |> render_click()
      view
    end

    test "the canvas draws the newest run, and a row picks another", ctx do
      view = executions(ctx, "horizontal")

      assert has_element?(view, "#p0-test-layout-horizontal[aria-checked='true']")
      assert has_element?(view, "#p0-test-execution-#{ctx.newer.id}[aria-current]")
      refute has_element?(view, "#wb-test-editor-save")
      assert has_element?(view, "#p0-test-flow-executions-horizontal-last-run", "Passed")
      assert has_element?(view, "#p0-test-execution-#{ctx.newer.id}", " UTC")

      view |> element("#p0-test-execution-#{ctx.older.id}") |> render_click()

      assert has_element?(view, "#p0-test-execution-#{ctx.older.id}[aria-current]")
      assert has_element?(view, "#p0-test-flow-executions-horizontal-last-run", "Failed")
    end

    test "a row says the delay it slept and a refusal of the concurrency limit", ctx do
      [slept, refused] =
        for matched <- [%{"response_delay_us" => 1_500_000}, %{"over_limit" => "queue_full"}] do
          TestExecution
          |> Ash.Changeset.for_create(:create, %{
            tenant_id: ctx.tenant.id,
            test_id: ctx.subject.id,
            match_type: :conditions,
            execution_type: :mock,
            execution_result: :success,
            matched_conditions: matched
          })
          |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
        end

      view = executions(ctx, "horizontal")

      assert has_element?(view, "#p0-test-execution-#{slept.id}", "delay")
      refute has_element?(view, "#p0-test-execution-#{slept.id}", "Refused")
      assert has_element?(view, "#p0-test-execution-#{refused.id}", "Refused: queue full")
    end

    test "an execution's Show in Test draws that run, on any range", ctx do
      {:ok, view, _html} =
        live_test_editor(
          ctx.conn,
          "/tests/#{ctx.subject.id}/edit?test_layout=horizontal&test_run=#{ctx.older.id}&time_range=1"
        )

      assert has_element?(view, "#p0-test-tab-executions[aria-checked='true']")
      assert has_element?(view, "#p0-test-mode[data-read='false']")
      assert has_element?(view, "#p0-test-flow-executions-horizontal-last-run", "Failed")
    end

    test "a failure shows its diff and reason in the panel", ctx do
      run(ctx, ctx.subject, :failure, %{
        "assertions" => [
          %{
            "assertion_id" => @request_id,
            "passed" => false,
            "expected" => "GET",
            "actual" => "POST",
            "reason" => "Method differs"
          }
        ]
      })

      view = executions(ctx, "horizontal")
      editor = with_target(view, "#p0-test-editor-component-#{ctx.subject.id}")
      render_click(editor, "select_node", %{"path" => "request_assertions"})

      panel = "#p0-test-flow-executions-horizontal-panel"
      assert has_element?(view, "#{panel} [id$='-assertion-0-diff']", "POST")
      assert has_element?(view, "#{panel} [id$='-assertion-0-reason']", "Method differs")
      assert has_element?(view, "#{panel} details[open]")
    end

    test "the address's tab is drawn from the first render", ctx do
      {:ok, _view, html} =
        live_test_editor(ctx.conn, "/tests/#{ctx.subject.id}/edit?test_tab=executions")

      assert html =~ ~s(id="p0-test-executions")
    end

    test "a run of another test is not drawn", ctx do
      other = run(ctx, mock(ctx), :failure, %{"assertions" => []})
      view = open(ctx, ctx.subject, "horizontal&test_run=#{other.id}")

      assert has_element?(view, "#p0-test-tab-configuration[aria-checked='true']")
    end

    test "the address hooks are told which test they draw", ctx do
      view = executions(ctx, "horizontal")
      id = ctx.subject.id

      assert has_element?(view, "#p0-test-mode[data-for='#{id}']")
      assert has_element?(view, "#p0-test-layout[data-for='#{id}']")
      assert has_element?(view, "#p0-test-executions[data-for='#{id}']")
    end

    test "the time range is the address's, read and written", ctx do
      view = executions(ctx, "horizontal")
      editor = with_target(view, "#p0-test-editor-component-#{ctx.subject.id}")

      render_click(editor, "test_executions_address", %{"time_range" => "week"})
      assert has_element?(view, "#p0-test-executions-filter option[selected][value='week']")

      render_change(editor, "test_executions_range", %{"time_range" => "month"})

      assert_push_event(view, "test-time-address", %{"time_range" => "month"})
    end

    test "Parallel holds the columns, Text the text and the sidebar", ctx do
      view = executions(ctx, "parallel")
      assert has_element?(view, "#p0-test-executions-columns-answer")
      assert has_element?(view, "#p0-test-executions.alternera-test-run-canvas")
      refute has_element?(view, "#p0-test-executions-columns-match")

      view |> element("#p0-test-layout-text") |> render_click()
      refute has_element?(view, "#p0-test-executions-columns")
      assert has_element?(view, "#p0-test-executions-text-code", "host_pattern")
      assert has_element?(view, "#p0-test-text-sidebar")
    end
  end

  describe "History in every layout" do
    setup ctx do
      test = mock(ctx)

      {:ok, _changed} =
        test
        |> Ash.Changeset.for_update(:update, %{host_pattern: "other.example.com"},
          tenant: ctx.tenant.id,
          authorize?: false
        )
        |> Ash.update()

      {:ok, subject: test}
    end

    defp history(ctx, layout) do
      view = open(ctx, ctx.subject, layout)
      view |> element("#p0-test-tab-history") |> render_click()
      view
    end

    test "the canvas draws a version, and a comparison marks what changed", ctx do
      view = history(ctx, "horizontal")

      assert has_element?(
               view,
               "#p0-test-flow-history-horizontal-node-match",
               "other.example.com"
             )

      refute has_element?(view, "#wb-test-editor-save")
      refute has_element?(view, "#p0-test-flow-history-horizontal-last-run")

      for revision <- [1, 2] do
        view |> element("#p0-test-history-compare-#{revision}") |> render_click()
      end

      assert has_element?(
               view,
               "#p0-test-flow-history-horizontal-node-match[data-diff='changed']"
             )

      refute has_element?(view, "#p0-test-flow-history-horizontal-node-answer[data-diff]")
    end

    test "Parallel holds the columns, Text the text", ctx do
      view = history(ctx, "parallel")
      assert has_element?(view, "#p0-test-history-columns-match", "other.example.com")

      view |> element("#p0-test-layout-text") |> render_click()
      refute has_element?(view, "#p0-test-history-columns")
      assert has_element?(view, "#p0-test-history-text-code", "other.example.com")
    end
  end

  test "changed_nodes/2 tells versions apart by what each node shows, not editing ids" do
    older = %{"type" => "mock", "conditions" => [%{"_eid" => "a", "type" => "method"}]}
    same = %{"type" => "mock", "conditions" => [%{"_eid" => "b", "type" => "method"}]}
    assert FlowMode.changed_nodes(older, same) == []
    assert FlowMode.changed_nodes(older, Map.put(same, "status_code", 500)) == ["answer"]
  end

  test "a probe keeps the form's layouts" do
    refute FlowMode.offered?(%{type: :probe})
    assert FlowMode.offered?(%{type: "mock"})
    assert FlowMode.offered?(%{type: :spy})
  end

  describe "assertions/2" do
    test "a request group or a plain list, and none on a mock's own answer" do
      one = %{"id" => "a"}
      nested = %{"id" => "b"}

      group = %{"assertions" => [one], "groups" => [%{"assertions" => [nested]}]}

      assert FlowMode.assertions(%{"assertions" => %{"request" => group}}, :request) ==
               [one, nested]

      assert FlowMode.assertions(%{"assertions" => %{"request" => [one]}}, :request) == [one]
      assert FlowMode.assertions(%{"assertions" => nil}, :request) == []

      assert FlowMode.assertions(%{"type" => "mock", "assertions" => group}, :response) == []

      assert FlowMode.assertions(%{"type" => :spy, "assertions" => group}, :response) ==
               [one, nested]
    end
  end
end
