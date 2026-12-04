defmodule AlterneraWeb.PipelinesLive.FlowExecutionsTest do
  @moduledoc """
  The flow's Executions mode (`FlowExecutions`, `FlowExecutionsPanel`): the
  pipeline's newest executions left of the diagram, a click previews one,
  and Connect saves the bond with a copy that outlives the traffic.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Licensing
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Repo
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.WorkbenchLive

  @step %{"id" => "tag", "plugin" => "rewrite", "path" => "before/0", "outcome" => "applied"}

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-executions-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline = pipeline(tenant, %{})
    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, key: key}
  end

  defp pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Flow executions #{System.unique_integer([:positive])}",
          host_pattern: "flow-executions.example.test",
          priority: 100,
          enabled: true,
          before: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Copy" => "yes"}}]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp exchange(tenant, path \\ "/items", status \\ 200, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://flow-executions.example.test#{path}?token=secret",
          status_code: status,
          client_ip: "127.0.0.1",
          request_headers: %{"x-trace" => "abc"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"items":[1]}),
          response_body_size: 13,
          response_storage_type: :inline_text,
          response_content_type: "application/json",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record(tenant, pipeline, exchange, attrs \\ %{}) do
    url = exchange && exchange.url

    PipelineExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          pipeline_id: pipeline.id,
          pipeline_revision: pipeline.revision,
          exchange_id: exchange && exchange.id,
          method: "GET",
          original_url: url || "https://flow-executions.example.test/lost",
          transformed_url: url || "https://flow-executions.example.test/lost",
          conditions_matched: true,
          summary: %{"steps" => [@step]},
          execution_time_us: 900,
          success: true
        },
        attrs
      )
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp executions(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions")
    view
  end

  defp pick(view, execution) do
    view |> element("#pipeline-flow-execution-pick-#{execution.id}") |> render_click()
    view
  end

  defp connect(view), do: view |> element("#pipeline-flow-execution-connect") |> render_click()

  defp refresh(view) do
    view |> element("#pipeline-flow-executions-refresh") |> render_click()
    view
  end

  defp stored(tenant, pipeline) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.select([:revision, :source_exchange_id, :linked_exchange_snapshot])
    |> Ash.read_one!(tenant: tenant.id, authorize?: false)
  end

  defp flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  # The traffic retention would delete: the exchange and what ran on it.
  defp delete_traffic(tenant, exchange) do
    args = [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(exchange.id)]
    Repo.query!("DELETE FROM pipeline_executions WHERE tenant_id = $1 AND exchange_id = $2", args)
    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", args)
  end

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

    assert has_element?(view, "#pipeline-flow-saved-revision", "by #{user.email}")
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

  # A row recorded `hours` ago: its id is its time.
  defp backdate(tenant, execution, hours) do
    at = DateTime.add(DateTime.utc_now(), -hours, :hour)

    Repo.query!(
      "UPDATE pipeline_executions SET id = $1 WHERE tenant_id = $2 AND id = $3",
      [
        Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        Ecto.UUID.dump!(tenant.id),
        Ecto.UUID.dump!(execution.id)
      ]
    )

    at
  end

  defp query_of(view), do: view |> assert_patch() |> URI.parse() |> Map.get(:query) |> to_string()

  # A patch from the load itself comes in the join's reply, not as a message.
  defp address(view), do: :sys.get_state(view.pid).socket.assigns.current_uri

  defp pick_range(view, value) do
    view |> element("#pipeline-flow-executions-range") |> render_change(%{"time_range" => value})
    view
  end

  defp listed(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-flow-executions-list li[data-exchange]")
    |> Enum.count()
  end

  describe "the time range" do
    # `older` sits at yesterday's noon (UTC, the test user's zone), the middle
    # of the day the ‹ arrow steps to. A fixed 30 hours back left it in the
    # day before yesterday whenever the suite ran before 06:00 UTC.
    setup %{tenant: tenant, pipeline: pipeline} do
      today = record(tenant, pipeline, exchange(tenant, "/today"))
      older = record(tenant, pipeline, exchange(tenant, "/older"))
      noon = DateTime.new!(Date.add(Date.utc_today(), -1), ~T[12:00:00])
      backdate(tenant, older, DateTime.diff(DateTime.utc_now(), noon, :hour))
      {:ok, today: today, older: older}
    end

    test "Today by default: yesterday's execution is out",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-#{today.id}")
      assert listed(view) == 1
      assert has_element?(view, "#pipeline-flow-executions-range option[selected]", "Today")
    end

    test "a range picked reads the list again and goes in the address, keeping the rest",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert_patch(view)

      pick_range(view, "4320")

      query = query_of(view)
      assert query =~ "time_range=4320"
      assert query =~ "pipeline_layout=vertical"
      assert listed(view) == 2
    end

    test "a load with time_range reads it, on the tab it lands on",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?time_range=4320")

      assert flow(view).details_tab == :configuration
      view |> element("#pipeline-flow-mode-executions") |> render_click()

      assert listed(view) == 2
      assert has_element?(view, "#pipeline-flow-executions-range option[selected]", "Last 3 days")
    end

    test "invalid values fall back to the default", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?time_range=bogus&time_at=nope&pipelines_exec_page=x"
        )

      view |> element("#pipeline-flow-mode-executions") |> render_click()

      assert flow(view).executions_window.range == :today
      assert flow(view).executions_window.anchor == nil
      assert listed(view) == 1
    end

    test "the ‹ arrow steps to the day before and keeps it in time_at",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)

      view
      |> element("#pipeline-flow-executions-filter button[title='Previous period']")
      |> render_click()

      assert query_of(view) =~ "time_at="
      assert %Date{} = flow(view).executions_window.anchor
      refute has_element?(view, "#pipeline-flow-execution-#{today.id}")
    end

    test "custom dates list their window, and wrong ones say so",
         %{conn: conn, pipeline: pipeline, older: older, tenant: tenant} do
      view = executions(conn, pipeline)
      pick_range(view, "custom")

      assert has_element?(view, "#pipeline-flow-executions-date-from")
      assert_patch(view)

      yesterday = Date.add(Date.utc_today(), -1)
      from = "#{yesterday}T00:00"
      to = "#{yesterday}T23:59"

      render_change(view, "flow_execution_dates", %{"date_from" => to, "date_to" => from})
      assert has_element?(view, "#pipeline-flow-executions-filter", "must be before")

      render_change(view, "flow_execution_dates", %{"date_from" => from, "date_to" => to})
      assert has_element?(view, "#pipeline-flow-execution-#{listed_id(tenant, older)}")
      assert listed(view) == 1

      query = query_of(view)
      assert query =~ "time_range=custom"
      assert query =~ "date_from="
    end

    test "a pick the range no longer lists gives way to the first row it does",
         %{conn: conn, pipeline: pipeline, today: today} do
      view = conn |> executions(pipeline) |> pick(today)
      render_click(view, "flow_execution_step", %{"dir" => "-1"})

      refute has_element?(view, "#pipeline-flow-execution-#{today.id}")
      refute flow(view).executions.picked == today.exchange_id
      assert [%{exchange_id: first} | _] = flow(view).executions.rows
      assert flow(view).executions.picked == first
    end

    test "Refresh shows what was recorded since, and keeps the window and the pick",
         %{conn: conn, tenant: tenant, pipeline: pipeline, today: today} do
      view = executions(conn, pipeline)
      window = flow(view).executions_window
      assert flow(view).executions.picked == today.exchange_id

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refute has_element?(view, "#pipeline-flow-execution-#{newer.id}")

      refresh(view)

      assert has_element?(view, "#pipeline-flow-execution-#{newer.id}")
      assert flow(view).executions_window == window
      assert flow(view).executions.picked == today.exchange_id
      assert flow(view).preview.exchange_id == today.exchange_id
    end

    test "Refresh moves a last-minutes range on to now",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = executions(conn, pipeline)
      pick_range(view, "60")
      assert_patch(view)

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refresh(view)

      assert has_element?(view, "#pipeline-flow-execution-#{newer.id}")
      assert flow(view).executions_window.range == 60
    end

    test "Refresh leaves an earlier window where it is",
         %{conn: conn, tenant: tenant, pipeline: pipeline, older: older} do
      view = executions(conn, pipeline)
      render_click(view, "flow_execution_step", %{"dir" => "-1"})
      assert_patch(view)
      anchor = flow(view).executions_window.anchor
      assert anchor

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refresh(view)

      assert flow(view).executions_window.anchor == anchor
      assert has_element?(view, "#pipeline-flow-execution-#{listed_id(tenant, older)}")
      refute has_element?(view, "#pipeline-flow-execution-#{newer.id}")
    end

    test "Refresh is off while the custom dates do not read",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&time_range=custom&date_from=nope"
        )

      assert has_element?(view, "#pipeline-flow-executions-refresh[disabled]")
    end

    test "Refresh works in a Workbench tab, on the tab's own component",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
      view |> element("[id$='-mode-executions']") |> render_click()

      newer = record(tenant, pipeline, exchange(tenant, "/newer"))
      refute has_element?(view, "[id$='-execution-#{newer.id}']")

      view |> element("[id$='-executions-refresh']") |> render_click()

      assert has_element?(view, "[id$='-execution-#{newer.id}']")
      refute_patched(view)
    end

    test "a Workbench tab opens on the page's range and offers its own back",
         %{conn: conn, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/monitor?time_range=4320",
        "stored" => nil
      })

      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

      view |> element("[id$='-mode-executions']") |> render_click()

      assert has_element?(view, "[id$='-executions-range'] option[selected]", "Last 3 days")
      assert has_element?(view, ~s|[data-time-window*='"time_range":"4320"']|)
    end

    test "a Workbench tab keeps the range in its state and patches nothing",
         %{conn: conn, pipeline: pipeline} do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})

      view |> element("[id$='-mode-executions']") |> render_click()
      view |> element("[id$='-executions-range']") |> render_change(%{"time_range" => "4320"})

      assert has_element?(view, "[id$='-executions-range'] option[selected]", "Last 3 days")
      refute_patched(view)
    end
  end

  # The id `backdate/3` gave a row, read back.
  defp listed_id(tenant, execution) do
    PipelineExecution
    |> Ash.Query.filter(exchange_id == ^execution.exchange_id)
    |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -3, :day)))
    |> Ash.read_one!(tenant: tenant.id, authorize?: false)
    |> Map.fetch!(:id)
  end

  describe "the pages" do
    setup %{tenant: tenant, pipeline: pipeline} do
      shared = exchange(tenant)
      ids = for _ <- 1..45, do: record(tenant, pipeline, shared).id
      {:ok, ids: Enum.sort(ids, :desc), shared: shared}
    end

    defp pager(view, label) do
      view |> element("#pipeline-flow-executions-pager button", label) |> render_click()
      view
    end

    test "Next and Previous walk the list and the address follows",
         %{conn: conn, pipeline: pipeline, ids: ids} do
      view = conn |> executions(pipeline) |> pager("Next")

      assert query_of(view) =~ "pipelines_exec_page=2"
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 20)}")
      refute has_element?(view, "#pipeline-flow-execution-#{hd(ids)}")
      assert listed(view) == 20

      pager(view, "Next")
      assert_patch(view)
      assert listed(view) == 5
      refute has_element?(view, "#pipeline-flow-executions-pager button", "Next")

      pager(view, "Previous")
      assert_patch(view)
      pager(view, "Previous")
      refute query_of(view) =~ "pipelines_exec_page"
      assert has_element?(view, "#pipeline-flow-execution-#{hd(ids)}")
    end

    test "a load on a page shows it; past the end shows the last one, and a bad one the first",
         %{conn: conn, pipeline: pipeline, ids: ids} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=2")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 20)}")

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=99999999999999999999999")

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert flow(view).executions_window.page == 3
      assert listed(view) == 5
      assert query_of(view) =~ "pipelines_exec_page=3"

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipelines_exec_page=-2")
      view |> element("#pipeline-flow-mode-executions") |> render_click()
      assert flow(view).executions_window.page == 1
    end

    test "Refresh keeps the page, and the rows move down it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, ids: ids, shared: shared} do
      view = conn |> executions(pipeline) |> pager("Next")
      assert_patch(view)

      record(tenant, pipeline, shared)
      refresh(view)

      assert flow(view).executions_window.page == 2
      assert has_element?(view, "#pipeline-flow-execution-#{Enum.at(ids, 19)}")
      assert flow(view).executions.picked == shared.id
    end

    test "a changed range goes back to page 1", %{conn: conn, pipeline: pipeline} do
      view = conn |> executions(pipeline) |> pager("Next")
      assert_patch(view)

      pick_range(view, "4320")

      refute query_of(view) =~ "pipelines_exec_page"
      assert flow(view).executions_window.page == 1
    end

    test "a page change keeps the pick and the preview, and the pinned row shows",
         %{conn: conn, tenant: tenant, pipeline: pipeline, ids: ids} do
      old = exchange(tenant, "/old")
      pipeline = connected(tenant, pipeline, old)

      view = conn |> executions(pipeline)
      view |> element("#pipeline-flow-execution-pick-#{hd(ids)}") |> render_click()
      before = flow(view).preview.exchange_id

      pager(view, "Next")

      assert flow(view).preview.exchange_id == before
      assert flow(view).executions.picked == before
      assert has_element?(view, "#pipeline-flow-execution-pinned", "Connected")
    end
  end

  describe "?pipeline_tab=" do
    test "a load opens each tab, the first render included",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ~w(tests executions history) do
        path = ~p"/pipelines/#{pipeline}/flow?pipeline_tab=#{tab}"
        selector = "#pipeline-flow-mode-#{tab}[aria-checked='true']"

        assert conn
               |> get(path)
               |> html_response(200)
               |> LazyHTML.from_document()
               |> LazyHTML.query(selector)
               |> Enum.count() == 1

        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, selector)
        assert flow(view).details_tab == String.to_existing_atom(tab)
        refute_patched(view)
      end
    end

    test "Executions reads with the window beside it",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      old = record(tenant, pipeline, exchange(tenant))
      backdate(tenant, old, 48)
      today = record(tenant, pipeline, exchange(tenant))

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&time_range=4320")

      assert listed(view) == 2
      assert today.id != old.id
      assert flow(view).executions_window.range == 4320
    end

    test "an unknown value shows Configuration and leaves the address",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ["nonsense", "configuration"] do
        {:ok, view, _html} =
          live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=#{tab}&pipeline_layout=vertical")

        assert flow(view).details_tab == :configuration
        assert address(view) == ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical"
      end
    end

    test "a click patches the tab in beside the other parameters, Configuration drops it",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical&time_range=4320")

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      query = URI.decode_query(query_of(view))

      assert query == %{
               "pipeline_layout" => "vertical",
               "time_range" => "4320",
               "pipeline_tab" => "executions"
             }

      view
      |> element("#pipeline-flow-mode button[phx-value-tab='configuration']")
      |> render_click()

      refute query_of(view) =~ "pipeline_tab"
      assert flow(view).details_tab == :configuration
      refute_patched(view)
    end

    test "a page past the end is put right in the address with the tab",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      record(tenant, pipeline, exchange(tenant))

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&pipelines_exec_page=9")

      assert URI.parse(address(view)).query == "pipeline_tab=executions"
    end

    test "a new pipeline ignores it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_tab=executions")

      assert flow(view).details_tab == :configuration
      assert address(view) == ~p"/pipelines/new/flow"
    end

    test "an earlier revision has History, not Tests or Executions",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 101},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id, authorize?: false)

      for tab <- ~w(tests executions) do
        {:ok, view, _html} =
          live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_tab=#{tab}")

        assert flow(view).details_tab == :configuration
        assert address(view) == ~p"/pipelines/#{pipeline}/flow?revision=1"
      end

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_tab=history")

      assert flow(view).details_tab == :history
    end

    test "History without its feature shows Configuration", %{conn: conn, pipeline: pipeline} do
      Licensing.put_test_override(:features, %{version_history: false})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=history")

      assert flow(view).details_tab == :configuration
      assert address(view) == ~p"/pipelines/#{pipeline}/flow"
    end

    test "keeps the exchange the page opened on", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      shared = exchange(tenant)
      record(tenant, pipeline, shared)

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&exchange=#{shared.id}")

      assert flow(view).details_tab == :executions
      assert flow(view).preview.exchange.id == shared.id
      refute_patched(view)
    end
  end

  defp connected(tenant, pipeline, exchange) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{source_exchange_id: exchange.id},
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.update!(tenant: tenant.id, authorize?: false)
  end

  describe "Save as test" do
    test "saves a test from the execution's exchange and shows it in Tests",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      recorded =
        exchange(tenant, "/parts/7", 200, %{
          direction: :reverse,
          upstream: "called",
          applied_pipeline_ids: [pipeline.id]
        })

      execution = record(tenant, pipeline, recorded)

      view = conn |> executions(pipeline) |> pick(execution)
      view |> element("#pipeline-flow-execution-save-test") |> render_click()

      assert flow(view).details_tab == :tests
      assert [test] = flow(view).tests.list
      assert flow(view).tests.selected == test.id
      assert has_element?(view, "#pipeline-flow-tests-notice", "Saved test")
      assert has_element?(view, "#pipeline-flow-test-#{test.id}", "GET /parts/7")
    end

    test "a refusal stays on Executions and says why",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      # A request the pipeline does not match (another host): it neither
      # ran nor would run on it, so there is nothing to test. An exchange it
      # matches but never ran on saves a request test instead.
      other = exchange(tenant, "/parts/8", 200, %{url: "https://elsewhere.example.test/parts/8"})
      execution = record(tenant, pipeline, other)
      view = conn |> executions(pipeline) |> pick(execution)

      view |> element("#pipeline-flow-execution-save-test") |> render_click()

      assert flow(view).details_tab == :executions
      assert {:error, _message} = flow(view).edit_notice
    end
  end

  describe "Connect" do
    test "writes at once: no new revision, and the copy keeps the executions",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      view = conn |> executions(pipeline) |> pick(execution)
      connect(view)

      saved = stored(tenant, pipeline)
      assert saved.source_exchange_id == linked.id
      assert saved.revision == pipeline.revision

      assert [%{"id" => id}] = saved.linked_exchange_snapshot["executions"]
      assert id == execution.id

      assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Connected.")
      assert has_element?(view, "#pipeline-flow-execution-connected", "Connected")
      assert has_element?(view, "#pipeline-flow-execution-#{execution.id}", "connected")
      refute has_element?(view, "#pipeline-flow-execution-connect")

      # The preview follows the connected exchange (Executions has no
      # exchange selector: Configuration's shows it).
      assert flow(view).preview_choice == :source
      assert flow(view).preview.exchange_id == linked.id

      assert FlowState.linked_exchange_id(flow(view)) == linked.id
    end

    test "the connected row still previews after the traffic is deleted",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      conn |> executions(pipeline) |> pick(execution) |> connect()
      delete_traffic(tenant, linked)

      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-pinned", "Connected")
      view |> element("#pipeline-flow-execution-pick-pinned") |> render_click()

      assert has_element?(view, "#pipeline-flow-execution-pinned[aria-current='true']")
      assert has_element?(view, "#pipeline-flow-execution-connected", "From the copy of")
      assert has_element?(view, "#pipeline-flow-execution-details", "GET /items")
      assert has_element?(view, ~s|[data-flow-node="before/0"] .alternera-pill|, "applied")

      assert [%{"path" => "before/0"}] = FlowState.recorded_steps(flow(view))
    end

    test "a gone exchange offers no Connect", %{conn: conn, tenant: tenant, pipeline: pipeline} do
      gone = exchange(tenant)
      execution = record(tenant, pipeline, gone)

      Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
        Ecto.UUID.dump!(tenant.id),
        Ecto.UUID.dump!(gone.id)
      ])

      view = conn |> executions(pipeline) |> pick(execution)

      refute has_element?(view, "#pipeline-flow-execution-connect")
      assert has_element?(view, "#pipeline-flow-execution-not-connectable")
    end

    test "a read-only member gets no Connect, and a request by hand writes nothing",
         %{tenant: tenant, pipeline: pipeline} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)
      viewer = Alternera.MaskingFixtures.member(%{id: tenant.id}, "log_viewer")

      view = build_conn() |> log_in_user(viewer) |> executions(pipeline) |> pick(execution)

      refute has_element?(view, "#pipeline-flow-execution-connect")

      render_hook(view, "flow_execution_connect", %{"exchange" => linked.id})
      assert stored(tenant, pipeline).source_exchange_id == nil
    end

    test "with a draft it goes in the draft, and only Save writes it",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      linked = exchange(tenant)
      execution = record(tenant, pipeline, linked)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view
      |> element("#pipeline-flow-pipeline-form")
      |> render_change(%{
        "_target" => ["pipeline", "name"],
        "pipeline" => %{"name" => "In draft"}
      })

      view |> element("#pipeline-flow-mode-executions") |> render_click()
      pick(view, execution)
      connect(view)

      assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Connected in your draft")
      assert has_element?(view, "#pipeline-flow-execution-connected", "Connected")
      refute has_element?(view, "#pipeline-flow-edit-bar")

      assert key
             |> Sessions.lookup()
             |> Session.snapshot()
             |> get_in([:document, "source_exchange_id"]) ==
               linked.id

      assert stored(tenant, pipeline).source_exchange_id == nil

      view |> element("button[phx-value-tab='configuration']") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert stored(tenant, pipeline).source_exchange_id == linked.id
    end
  end
end
