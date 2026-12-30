defmodule AlterneraWeb.PipelinesLive.FlowExecutionsTest do
  @moduledoc """
  The flow's Executions mode (`FlowExecutions`, `FlowExecutionsPanel`): the
  pipeline's newest executions left of the diagram, a click previews one,
  the details column of a selection, and the mode's read-only editor.

  The time range, the pages, `?pipeline_tab=`, Save as test and Connect are
  in `FlowExecutionsRangeTest`; the two files share
  `AlterneraWeb.FlowExecutionsHelpers` and run side by side.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraWeb.FlowExecutionsHelpers

  alias Alternera.Accounts.MemberName
  alias Alternera.Repo
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowState

  @step step()

  setup :setup_flow_executions

  test "lists the executions newest first, at most 20, with the footer",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    shared = exchange(tenant)
    ids = for _ <- 1..21, do: record(tenant, pipeline, shared).id

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-mode-executions[aria-checked='true']")

    shown =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pipeline-flow-executions-list li[data-exchange]")
      |> LazyHTML.attribute("id")
      |> Enum.map(&String.replace_prefix(&1, "pipeline-flow-execution-", ""))

    assert shown == ids |> Enum.sort(:desc) |> Enum.take(20)

    assert has_element?(view, "#pipeline-flow-executions-pager", "Page 1")
    assert has_element?(view, "#pipeline-flow-executions-pager button", "Next")
  end

  test "a row says its status in words, without the URL's query",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    ok = record(tenant, pipeline, exchange(tenant, "/ok", 200))

    failed =
      record(tenant, pipeline, exchange(tenant, "/bad", 502), %{
        success: false,
        error_message: "upstream refused"
      })

    gone_exchange = exchange(tenant, "/gone")
    gone = record(tenant, pipeline, gone_exchange)

    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
      Ecto.UUID.dump!(tenant.id),
      Ecto.UUID.dump!(gone_exchange.id)
    ])

    lost = record(tenant, pipeline, nil)

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-#{ok.id}", "200 ok")
    assert has_element?(view, "#pipeline-flow-execution-#{ok.id}", "GET /ok")
    assert has_element?(view, "#pipeline-flow-execution-#{ok.id}", "rev 1")

    assert has_element?(
             view,
             "#pipeline-flow-execution-#{failed.id} .alternera-pill-orange",
             "502 failed"
           )

    assert has_element?(view, "#pipeline-flow-execution-#{gone.id}", "no longer stored")
    refute has_element?(view, "#pipeline-flow-executions-list", "token")

    assert has_element?(view, "#pipeline-flow-execution-pick-#{lost.id}[disabled][title]")
  end

  test "an inline Async scope's run is marked, and names the step and the exchange that started it",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    starting = exchange(tenant, "/orders", 200)
    starter = record(tenant, pipeline, starting)

    run =
      record(tenant, pipeline, exchange(tenant, "/run", 200), %{
        summary: %{
          "steps" => [@step],
          "async_by" => %{
            "pipeline_id" => pipeline.id,
            "step_id" => "audit",
            "path" => "before/0",
            "exchange_id" => starting.id
          }
        }
      })

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-#{run.id}", "async run")
    refute has_element?(view, "#pipeline-flow-execution-#{starter.id}", "async run")

    pick(view, run)
    assert has_element?(view, "#pipeline-flow-execution-async-run", "Async step")
    assert has_element?(view, "#pipeline-flow-execution-async-run", "audit")

    # The starting exchange is in the list, so its link picks it.
    view |> element("#pipeline-flow-execution-async-run button") |> render_click()
    assert flow(view).executions.picked == starting.id
  end

  test "a consumed message's run is marked, with its message and the verdict of its status",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    plain = record(tenant, pipeline, exchange(tenant, "/plain", 200))

    acked =
      record(tenant, pipeline, exchange(tenant, "/acked", 200), %{
        summary: %{
          "steps" => [@step],
          "consumed" => %{"message_id" => "m-acked", "receive_count" => 1}
        }
      })

    rejected =
      record(tenant, pipeline, exchange(tenant, "/rejected", 422), %{
        summary: %{
          "steps" => [@step],
          "consumed" => %{"message_id" => "m-rejected", "receive_count" => 3}
        }
      })

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-#{acked.id}", "message")
    refute has_element?(view, "#pipeline-flow-execution-#{plain.id} .alternera-pill-teal")

    pick(view, acked)
    assert has_element?(view, "#pipeline-flow-execution-consumed", "m-acked")
    assert has_element?(view, "#pipeline-flow-execution-verdict[data-verdict=ack]", "Acked")

    pick(view, rejected)
    assert has_element?(view, "#pipeline-flow-execution-consumed", "delivery 3")
    assert has_element?(view, "#pipeline-flow-execution-verdict[data-verdict=reject]", "Rejected")
  end

  test "a click previews the exchange, which stays the preview in Configuration",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    first = exchange(tenant, "/first")
    second = exchange(tenant, "/second")
    picked = record(tenant, pipeline, first)
    other = record(tenant, pipeline, second)

    view = conn |> executions(pipeline) |> pick(picked)

    # Executions shows the pick As recorded, in place of the exchange selector.
    assert has_element?(view, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
    refute has_element?(view, "#pipeline-flow-pipeline-preview-option-selected")
    assert flow(view).preview.exchange_id == first.id

    assert has_element?(view, "#pipeline-flow-execution-#{picked.id}[aria-current='true']")
    refute has_element?(view, "#pipeline-flow-execution-#{other.id}[aria-current='true']")
    assert has_element?(view, ~s|[data-flow-node="before/0"] .alternera-pill|, "applied")
    assert has_element?(view, "#pipeline-flow-execution-details", "GET /first")
    refute has_element?(view, "#pipeline-flow-executions", "token")
    assert has_element?(view, "#pipeline-flow-results")

    view |> element("button[phx-value-tab='configuration']") |> render_click()

    assert has_element?(
             view,
             ~s|#pipeline-flow-pipeline-preview-option-selected[aria-pressed="true"][data-exchange-id="#{first.id}"]|
           )
  end

  test "As recorded, a step's fields hover what their templates give on a dry run, drawing none",
       %{conn: conn, tenant: tenant} do
    pipeline =
      pipeline(tenant, %{
        before: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Where" => "${method} ${path}"}}]
            }
          }
        ]
      })

    execution = record(tenant, pipeline, exchange(tenant, "/templated"))
    view = conn |> executions(pipeline) |> pick(execution)
    render_hook(view, "select_node", %{"path" => "before/0"})
    # The dry run for the values runs off the page's process.
    render_async(view)

    assert has_element?(view, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
    # Nothing of it is drawn: the canvas and details stay the recording's.
    assert flow(view).preview.dry == nil
    refute has_element?(view, "#pipeline-flow-live-updating")

    form = element(view, "#pipeline-flow-step-editor-form")
    assert has_element?(form) and render(form) =~ ~s(data-template-source="recorded")

    [json] =
      form
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-template-values")

    assert Jason.decode!(json)["${method} ${path}"] == %{"ok" => "GET /templated"}
  end

  describe "As recorded's dry run for the template values" do
    setup %{tenant: tenant} do
      pipeline =
        pipeline(tenant, %{
          before: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [
                  %{"type" => "headers", "set" => %{"X-Where" => "${method} ${path}"}}
                ]
              }
            }
          ]
        })

      {:ok, templated: pipeline, execution: record(tenant, pipeline, exchange(tenant, "/kept"))}
    end

    defp hover_values(view) do
      [json] =
        view
        |> element("#pipeline-flow-step-editor-form")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-template-values")

      Jason.decode!(json)
    end

    test "waits for a step to be selected", %{conn: conn} = ctx do
      view = conn |> executions(ctx.templated) |> pick(ctx.execution)
      render_async(view)

      assert flow(view).preview.dry_due?
      assert flow(view).preview.hover_dry == nil
    end

    test "runs the recorded request, not what Preview's Request end holds",
         %{conn: conn} = ctx do
      view = conn |> executions(ctx.templated) |> pick(ctx.execution)
      view |> element("#pipeline-flow-execution-mode-preview") |> render_click()
      render_hook(view, "select_node", %{"path" => "request"})

      view
      |> form("#pipeline-flow-request-form",
        request: %{url: "https://flow-executions.example.test/typed"}
      )
      |> render_change()

      render_async(view)
      assert has_element?(view, "#pipeline-flow-inputs-edited")

      view |> element("#pipeline-flow-execution-mode-recorded") |> render_click()
      render_hook(view, "select_node", %{"path" => "before/0"})
      render_async(view)

      assert hover_values(view)["${method} ${path}"] == %{"ok" => "GET /kept"}
    end

    test "a run its host lost is due again" do
      state = %{preview: %{hover_running?: true, updating?: false, dry_due?: false}}

      assert %{preview: %{hover_running?: false, dry_due?: true}} =
               FlowState.resume_dry_run(state)
    end
  end

  test "one execution is always picked: the newest, and the next one on another range",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    older = record(tenant, pipeline, exchange(tenant))
    newest = record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-#{newest.id}[aria-current='true']")
    refute has_element?(view, "#pipeline-flow-execution-#{older.id}[aria-current='true']")
    assert flow(view).executions.picked == newest.exchange_id
  end

  test "the exchange a link came from is picked, pinned when the range does not hold it",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    listed = record(tenant, pipeline, exchange(tenant))
    other = record(tenant, pipeline, exchange(tenant))
    outside = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(
        conn,
        ~p"/pipelines/#{pipeline}/flow?exchange=#{listed.exchange_id}&pipeline_tab=executions"
      )

    assert has_element?(view, "#pipeline-flow-execution-#{listed.id}[aria-current='true']")
    refute has_element?(view, "#pipeline-flow-execution-#{other.id}[aria-current='true']")

    {:ok, view, _html} =
      live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{outside}&pipeline_tab=executions")

    assert has_element?(view, "#pipeline-flow-execution-pinned[aria-current='true']")
  end

  test "the bar names the saved revision, and a note says when the exchange ran another",
       %{conn: conn, user: user, tenant: tenant, pipeline: pipeline} do
    saved =
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 90}, actor: user, tenant: tenant.id)
      |> Ash.update!(actor: user, tenant: tenant.id)

    id = to_string(saved.id)

    current =
      exchange(tenant, "/items", 200, %{applied_pipeline_revisions: %{id => saved.revision}})

    older =
      exchange(tenant, "/items", 200, %{applied_pipeline_revisions: %{id => saved.revision - 1}})

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{saved}/flow?exchange=#{current.id}")

    assert has_element?(
             view,
             "#pipeline-flow-saved-revision",
             "Revision #{saved.revision} · saved"
           )

    assert has_element?(view, "#pipeline-flow-saved-revision", "by #{MemberName.shown(user)}")
    refute has_element?(view, "#pipeline-flow-preview-revision-gap")

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{saved}/flow?exchange=#{older.id}")

    assert has_element?(
             view,
             "#pipeline-flow-preview-revision-gap",
             "This exchange went through revision #{saved.revision - 1}; the preview runs revision #{saved.revision}."
           )

    # The preview may run an older revision than the exchange went through
    # (Executions' Preview against), so the note says "differ", not "since".
    assert has_element?(
             view,
             "#pipeline-flow-preview-revision-gap",
             "Steps that differ from revision #{saved.revision - 1} have no recorded calls"
           )
  end

  test "Preview against offers the pick beside the link it came by",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    linked = record(tenant, pipeline, exchange(tenant))
    other = record(tenant, pipeline, exchange(tenant))

    {:ok, view, _html} =
      live(
        conn,
        ~p"/pipelines/#{pipeline}/flow?exchange=#{linked.exchange_id}&pipeline_tab=executions"
      )

    pick(view, other)

    # The connected exchange comes first; the one the flow was opened
    # with is still the one the preview starts on.
    assert [
             %{kind: :source},
             %{kind: :opened, exchange_id: from},
             %{kind: :selected, exchange_id: to} | _
           ] =
             FlowState.preview_options(flow(view))

    assert from == linked.exchange_id
    assert to == other.exchange_id
    assert flow(view).preview_choice == :selected
  end

  test "Refresh picks the first execution of a list that was empty",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    view = executions(conn, pipeline)
    assert has_element?(view, "#pipeline-flow-executions-empty")

    shared = exchange(tenant)
    record(tenant, pipeline, shared)
    refresh(view)

    refute has_element?(view, "#pipeline-flow-executions-empty")
    assert flow(view).executions.picked == shared.id
    assert flow(view).preview.exchange_id == shared.id
  end

  test "with nothing to pick, nothing is picked", %{conn: conn, pipeline: pipeline} do
    assert flow(executions(conn, pipeline)).executions.picked == nil
  end

  describe "the details column with a selection" do
    setup %{tenant: tenant, pipeline: pipeline} do
      {:ok, execution: record(tenant, pipeline, exchange(tenant))}
    end

    defp select(view) do
      render_hook(view, "select_node", %{"path" => "before/0"})
      view
    end

    defp show_execution_tab(view) do
      render_click(view, "flow_execution_panel", %{"tab" => "execution"})
      view
    end

    test "a selection shows both tabs, on its own",
         %{conn: conn, pipeline: pipeline, execution: execution} do
      view = conn |> executions(pipeline) |> pick(execution) |> select()

      assert has_element?(view, "#pipeline-flow-execution-tabs", "Execution")
      assert has_element?(view, "#pipeline-flow-execution-tabs", flow(view).selected.name)
      assert flow(view).executions.panel == :selection
      refute has_element?(view, "#pipeline-flow-executions")
    end

    test "the Execution tab shows Connect",
         %{conn: conn, pipeline: pipeline, execution: execution} do
      view = conn |> executions(pipeline) |> pick(execution) |> select() |> show_execution_tab()

      assert has_element?(view, "#pipeline-flow-execution-connect")
      assert has_element?(view, "#pipeline-flow-execution-tabs")
      assert flow(view).selected.path == "before/0"
    end

    test "a row picked with a step selected stays on the step's tab",
         %{conn: conn, tenant: tenant, pipeline: pipeline, execution: execution} do
      other = record(tenant, pipeline, exchange(tenant, "/other"))
      view = conn |> executions(pipeline) |> pick(execution) |> select() |> pick(other)

      assert flow(view).executions.picked == other.exchange_id
      assert flow(view).executions.panel == :selection
      assert has_element?(view, "#pipeline-flow-execution-tabs")
      refute has_element?(view, "#pipeline-flow-execution-connect")
      assert flow(view).selected.path == "before/0"
    end

    test "a row picked on the Execution tab stays on it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, execution: execution} do
      other = record(tenant, pipeline, exchange(tenant, "/other"))

      view =
        conn |> executions(pipeline) |> pick(execution) |> select() |> show_execution_tab()

      view = pick(view, other)

      assert flow(view).executions.panel == :execution
      assert has_element?(view, "#pipeline-flow-execution-connect")
      assert flow(view).selected.path == "before/0"
    end

    test "Connect's redraw stays on the Execution tab",
         %{conn: conn, pipeline: pipeline, execution: execution} do
      view = conn |> executions(pipeline) |> pick(execution) |> select() |> show_execution_tab()

      connect(view)
      render(view)

      assert has_element?(view, "#pipeline-flow-execution-connected")
    end

    test "the Request and Response ends offer Connect until the exchange is connected",
         %{conn: conn, pipeline: pipeline, execution: execution} do
      view = conn |> executions(pipeline) |> pick(execution)

      button = "#pipeline-flow-preview-connect"

      render_hook(view, "select_node", %{"path" => "request"})
      render_async(view)
      assert has_element?(view, button)

      render_hook(view, "select_node", %{"path" => "response"})
      render_async(view)
      assert has_element?(view, button)

      view |> element(button) |> render_click()
      render_async(view)

      assert FlowState.linked_exchange_id(flow(view)) == execution.exchange_id
      refute has_element?(view, button)
    end

    test "Connect keeps what was typed over the same exchange; another exchange drops it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, execution: execution} do
      other = record(tenant, pipeline, exchange(tenant, "/other"))
      view = conn |> executions(pipeline) |> pick(execution)
      # What is typed runs in a preview; As recorded runs nothing.
      view |> element("#pipeline-flow-execution-mode-preview") |> render_click()

      render_hook(view, "select_node", %{"path" => "request"})

      view
      |> form("#pipeline-flow-request-form", request: %{url: "https://elsewhere.example.com/a"})
      |> render_change()

      render_async(view)
      assert has_element?(view, "#pipeline-flow-inputs-edited")

      view |> show_execution_tab() |> connect()
      render_async(view)

      assert flow(view).preview_choice == :source
      assert has_element?(view, "#pipeline-flow-inputs-edited")

      pick(view, other)
      render_async(view)

      refute has_element?(view, "#pipeline-flow-inputs-edited")
    end

    test "closing the selection drops the tabs",
         %{conn: conn, pipeline: pipeline, execution: execution} do
      view = conn |> executions(pipeline) |> pick(execution) |> select()

      render_hook(view, "close_node", %{})

      refute has_element?(view, "#pipeline-flow-execution-tabs")
      assert has_element?(view, "#pipeline-flow-execution-connect")
    end
  end

  test "edits nothing: no Edit, and flow_edit is ignored",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)

    refute has_element?(view, "#pipeline-flow-edit")
    render_hook(view, "flow_edit", %{})
    refute has_element?(view, "#pipeline-flow-edit-bar")
  end

  test "an execution at an earlier revision says so",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    execution = record(tenant, pipeline, exchange(tenant), %{pipeline_revision: 7})

    view = conn |> executions(pipeline) |> pick(execution)

    assert has_element?(
             view,
             "#pipeline-flow-execution-revision-note",
             "It ran at revision 7; the preview shows revision 1 run on its exchange."
           )
  end

  test "an id that is not offered is ignored",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    execution = record(tenant, pipeline, exchange(tenant))
    view = executions(conn, pipeline)
    foreign = Ecto.UUID.generate()

    render_hook(view, "flow_execution_pick", %{"exchange" => "not-an-id"})
    render_hook(view, "flow_execution_connect", %{"exchange" => foreign})

    assert stored(tenant, pipeline).source_exchange_id == nil
    assert flow(view).executions.picked == execution.exchange_id
  end

  test "in Parallel and Text the editor is read-only, and Configuration opens it again",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    view = executions(conn, pipeline)

    # As recorded draws the revision that ran, on the canvas: the editor
    # draws the pipeline as it is, so it waits for a preview of that.
    render_click(view, "flow_layout", %{"layout" => "parallel"})
    refute FlowParallel.parallel?(flow(view))
    refute has_element?(view, "#pipeline-flow-layout-parallel")

    view |> element("#pipeline-flow-execution-mode-preview") |> render_click()

    for layout <- ["parallel", "text"] do
      render_click(view, "flow_layout", %{"layout" => layout})
      refute has_element?(view, "#pipeline-flow-parallel-save")
      assert FlowParallel.editor_assigns(flow(view), nil, nil, "").read_only
    end

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert has_element?(view, "#pipeline-flow-parallel-save")
    refute FlowParallel.editor_assigns(flow(view), nil, nil, "").read_only
  end

  test "shows in Parallel, over the editor", %{conn: conn, tenant: tenant, pipeline: pipeline} do
    execution = record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)
    render_click(view, "flow_layout", %{"layout" => "parallel"})

    assert has_element?(view, "#pipeline-flow-execution-#{execution.id}")
    assert has_element?(view, "#pipeline-flow-executions")
  end

  test "the tab is off for an earlier revision", %{conn: conn, tenant: tenant, pipeline: pipeline} do
    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 70}, tenant: tenant.id, authorize?: false)
    |> Ash.update!(tenant: tenant.id, authorize?: false)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1")

    assert has_element?(view, "#pipeline-flow-mode-executions[disabled]")
    render_click(view, "details_tab", %{"tab" => "executions"})
    assert flow(view).details_tab == :configuration
  end
end
