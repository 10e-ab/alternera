defmodule AlterneraProxyWeb.TestsLive.EditorFlowTest do
  @moduledoc """
  The test editor's Horizontal and Vertical layouts
  (`TestsLive.Editor.FlowMode`): one mock or spy on a canvas, each node's
  contents in the panel beside it, the last run's outcomes on the nodes.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and hear test writes on the tenant's PubSub topic.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxyWeb.TestsLive.Editor.FlowMode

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
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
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
    {:ok, view, _html} = live(ctx.conn, "/tests/#{test.id}/edit?test_layout=#{layout}")
    view
  end

  test "a mock runs from the request through its answer, which opens beside it", ctx do
    view = open(ctx, mock(ctx), "horizontal")

    assert has_element?(view, "#test-layout-horizontal[aria-checked='true']")
    assert has_element?(view, "#test-flow-horizontal[data-url-orientation='horizontal']")
    refute has_element?(view, "#test-editor-fields")

    for node <- ~w(test request match request_assertions answer response) do
      assert has_element?(view, "#test-flow-horizontal-node-#{node}")
    end

    refute has_element?(view, "#test-flow-horizontal-node-upstream")
    assert has_element?(view, "#test-flow-horizontal-node-answer[data-selected]")
    assert has_element?(view, "#test-flow-horizontal-panel", ~s({"ok":true}))
    assert has_element?(view, "#test-flow-horizontal-node-request", "GET")
    assert has_element?(view, "#test-flow-horizontal-node-match", "flow.example.com")
    assert has_element?(view, "#test-flow-horizontal-last-run", "None yet")
  end

  test "a spy shows who answers and asserts on the answer, groups included", ctx do
    test = spy(ctx)

    run(ctx, test, :failure, %{
      "assertions" => [
        %{"assertion_id" => @answer_id, "passed" => true},
        %{"assertion_id" => @failing_id, "passed" => false}
      ]
    })

    view = open(ctx, test, "vertical")

    assert has_element?(view, "#test-flow-vertical-node-upstream", "Whoever answers")
    refute has_element?(view, "#test-flow-vertical-node-answer")
    assert has_element?(view, "#test-flow-vertical-node-response_assertions", "1 failed of 2")
    assert has_element?(view, "#test-flow-vertical-node-response", "Failed")
    assert has_element?(view, "#test-flow-vertical-panel li", "Status code equals 200")
    assert has_element?(view, "#test-flow-vertical-panel li", "Response body contains CET")
  end

  test "a click picks a node, the panel closes, and a change of layout draws it", ctx do
    test = mock(ctx)
    view = open(ctx, test, "parallel")
    assert has_element?(view, "#test-editor-fields")
    refute has_element?(view, "#test-flow-horizontal")

    view |> element("#test-layout-horizontal") |> render_click()
    assert has_element?(view, "#test-flow-horizontal")
    refute has_element?(view, "#test-editor-fields")

    editor = with_target(view, "#test-editor-component-#{test.id}")
    render_click(editor, "select_node", %{"path" => "match"})
    assert has_element?(view, "#test-flow-horizontal-node-match", "2 conditions")
    assert has_element?(view, "#test-flow-horizontal-panel", "starts_with https://flow")
    assert has_element?(view, "#test-flow-horizontal-panel", "x-env equals off (off)")

    view |> element("#test-flow-horizontal-panel-close") |> render_click()
    refute has_element?(view, "#test-flow-horizontal-panel")

    view |> element("#test-layout-vertical") |> render_click()
    assert has_element?(view, "#test-flow-vertical")
    refute has_element?(view, "#test-flow-horizontal")
  end

  test "the footer's Edit puts the form beside the canvas, on the node's column", ctx do
    test = mock(ctx)
    view = open(ctx, test, "horizontal")
    assert has_element?(view, "#test-editor-edit")
    refute has_element?(view, "#test-editor-save")

    editor = with_target(view, "#test-editor-component-#{test.id}")
    view |> element("#test-editor-edit") |> render_click()

    assert has_element?(view, "#test-editor-save")
    refute has_element?(view, "#test-editor-edit")
    assert has_element?(view, "#test-flow-edit.ap-test-flow-edit[data-column='answer']")
    assert has_element?(view, "#test-flow-edit #test-editor-fields")
    assert has_element?(view, "#test-flow-horizontal")
    refute has_element?(view, "#test-flow-horizontal-panel")

    render_click(editor, "select_node", %{"path" => "request_assertions"})
    assert has_element?(view, "#test-flow-edit[data-column='request']")

    view |> element("#test-layout-vertical") |> render_click()
    assert has_element?(view, "#test-editor-edit")
    refute has_element?(view, "#test-editor-fields")
  end

  test "Edit shows only while the canvas shows" do
    assert FlowMode.viewing?(%{
             editor_tab: :configuration,
             editor_layout: :horizontal,
             test: %{type: :mock}
           })

    refute FlowMode.viewing?(%{
             editor_tab: :configuration,
             editor_layout: :parallel,
             test: %{type: :mock}
           })

    refute FlowMode.viewing?(%{
             editor_tab: :configuration,
             editor_layout: :horizontal,
             test: %{type: :mock},
             flow_editing: true
           })
  end

  test "Text has the sidebar right of the text, on what the text holds", ctx do
    test = mock(ctx)
    view = open(ctx, test, "text")
    editor = with_target(view, "#test-editor-component-#{test.id}")

    assert has_element?(view, ".ap-test-text-side #test-text")
    assert has_element?(view, "#test-text-sidebar-panel", ~s({"ok":true}))
    assert has_element?(view, "#test-editor-save")

    render_click(editor, "test_text_change", %{
      "text" => "name: Renamed\ntype: mock\nstatus_code: 418\n"
    })

    assert has_element?(view, "#test-text-sidebar-panel", "418")

    view |> element("#test-text-sidebar-pick-match") |> render_click()
    assert has_element?(view, "#test-text-sidebar-panel", "Match")
  end

  test "an edit in Text is on the canvas when the layout comes back", ctx do
    test = mock(ctx)
    view = open(ctx, test, "text")
    editor = with_target(view, "#test-editor-component-#{test.id}")

    render_click(editor, "test_text_change", %{
      "text" => "name: Renamed\ntype: mock\nstatus_code: 418\n"
    })

    view |> element("#test-layout-horizontal") |> render_click()
    assert has_element?(view, "#test-flow-horizontal-node-answer", "418")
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
