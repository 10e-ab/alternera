defmodule AlterneraWeb.PipelinesLive.FlowHistoryTest do
  @moduledoc """
  The flow's History mode (`FlowHistory`, `FlowHistoryPanel`): the
  versions left of the diagram; a click draws a revision, two ticked
  compare (the diagram marked, or as text), Restore, and leaving History
  draws the flow as it was opened.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Work.PipelineChanges
  alias Alternera.Work.Tasks
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.Workbench.PipelineFlowItem

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-history-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    # Revision 1: two steps. Revision 2: one changed, one removed, one
    # added, and the priority.
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow history #{System.unique_integer([:positive])}",
          host_pattern: "flow-history-#{tenant.id}.example.com",
          priority: 50,
          before: [rewrite("keep", %{"X-A" => "1"}), rewrite("drop", %{"X-B" => "1"})],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    pipeline =
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          priority: 70,
          before: [rewrite("keep", %{"X-A" => "2"}), rewrite("new", %{"X-C" => "1"})]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.update!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline}
  end

  defp history(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-mode-history") |> render_click()
    view
  end

  defp compare(view, revisions) do
    for revision <- revisions do
      view |> element("#pipeline-flow-history-compare-#{revision}") |> render_click()
    end

    view
  end

  test "writes the times in the viewer's timezone, as Executions does",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    user =
      create_user(%{
        email: "flow-history-zone-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin,
        timezone: "Asia/Tokyo"
      })

    view = history(log_in_user(conn, user), pipeline)

    assert has_element?(view, "#pipeline-flow-history-list [data-revision='2']", " JST")
    assert has_element?(view, "#pipeline-flow-history-version", " JST")
  end

  test "an earlier revision's banner writes its time in the viewer's timezone",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    user =
      create_user(%{
        email: "flow-revision-zone-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin,
        timezone: "Asia/Tokyo"
      })

    {:ok, view, _html} = live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?revision=1")

    assert has_element?(view, "#pipeline-flow-revision", " JST")
    refute has_element?(view, "#pipeline-flow-revision", " UTC")
  end

  test "lists the versions left of the diagram, the current one marked",
       %{conn: conn, pipeline: pipeline} do
    view = history(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-mode-history[aria-checked='true']")
    assert has_element?(view, "#pipeline-flow-history-list [data-revision='2']", "current")

    assert has_element?(
             view,
             "#pipeline-flow-history-list [data-revision='2'][aria-current='true']"
           )

    assert has_element?(view, "#pipeline-flow-history-list [data-revision='1']", "create")
    assert has_element?(view, "#pipeline-flow-history", "Revision 2")

    refute has_element?(
             view,
             "#pipeline-flow-preview-bar [id^='pipeline-flow-pipeline-preview-option']"
           )
  end

  test "a click draws that revision, read only, with Restore",
       %{conn: conn, pipeline: pipeline, tenant: tenant} do
    view = history(conn, pipeline)
    view |> element("#pipeline-flow-history-pick-1") |> render_click()

    assert has_element?(
             view,
             "#pipeline-flow-history-list [data-revision='1'][aria-current='true']"
           )

    assert has_element?(view, ~s|[data-flow-node="before/1"]|, "drop")
    assert has_element?(view, "#pipeline-flow-revision", "revision 1")
    refute has_element?(view, "#pipeline-flow-edit")
    # History stays the mode, and on, while it draws an earlier revision.
    assert has_element?(view, "#pipeline-flow-mode-history[aria-checked='true']")
    refute has_element?(view, "#pipeline-flow-mode-history[disabled]")

    view |> element("#pipeline-flow-history-restore") |> render_click()

    restored = Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)
    assert restored.priority == 50
    assert restored.revision == 3
    assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Revision 1 restored")
    assert has_element?(view, "#pipeline-flow-history-list [data-revision='3']", "current")
  end

  test "two ticked: the newer drawn, marked with what changed since the older",
       %{conn: conn, pipeline: pipeline} do
    view = conn |> history(pipeline) |> compare([1, 2])

    assert has_element?(view, "#pipeline-flow-history", "Revision 1 → 2")
    assert has_element?(view, ~s|[data-flow-node="before/0"][data-diff="changed"]|, "changed")
    assert has_element?(view, ~s|[data-flow-node="before/1"][data-diff="added"]|, "added")
    assert has_element?(view, "#pipeline-flow-history-removed-bar", "drop")
    assert has_element?(view, "#pipeline-flow-node-pipeline-diff", "changed")
    refute has_element?(view, "#pipeline-flow-node-match-diff")
    assert has_element?(view, "#pipeline-flow-history-meta", "priority")

    # The panel names each marked step and what changed in it, so a
    # change is read without finding its mark on the diagram.
    assert has_element?(view, "#pipeline-flow-history-step-before\\/0", "keep")
    assert has_element?(view, "#pipeline-flow-history-step-before\\/0", "rewrites")
    assert has_element?(view, "#pipeline-flow-history-step-before\\/1", "added")

    # Text: the two as the export writes them, in a line diff.
    view |> element("#pipeline-flow-history-text") |> render_click()
    assert has_element?(view, "#pipeline-flow-history-text-diff [data-diff-line='added']", "X-C")

    assert has_element?(
             view,
             "#pipeline-flow-history-text-diff [data-diff-line='removed']",
             "drop"
           )

    view |> element("#pipeline-flow-history-clear") |> render_click()
    refute has_element?(view, "#pipeline-flow-history-text-diff")
    refute has_element?(view, "[data-diff]")
  end

  # Parallel (`FlowParallel`): the editor marks the comparison on its cards
  # and sections; as text, the diff takes the editor's place.
  test "in Parallel the editor marks what changed, and the text diff takes its place",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-layout-parallel") |> render_click()
    view |> element("#pipeline-flow-mode-history") |> render_click()
    compare(view, [1, 2])

    assert has_element?(view, ~s|[data-pipeline-step][data-step-id="keep"][data-diff="changed"]|)
    assert has_element?(view, ~s|[data-pipeline-step][data-step-id="new"][data-diff="added"]|)
    refute has_element?(view, ~s|[data-pipeline-step][data-step-id="upstream"][data-diff]|)
    assert has_element?(view, ~s|section[data-section="before"][data-diff="changed"]|)
    refute has_element?(view, ~s|section[data-section="implementation"][data-diff]|)
    assert has_element?(view, "#pipeline-flow-history-removed-bar", "drop")

    view |> element("#pipeline-flow-history-text") |> render_click()
    assert has_element?(view, ".alternera-flow-parallel #pipeline-flow-history-text-diff")
    assert has_element?(view, ".hidden #pipeline-flow-parallel #pipeline-editor-form")
    refute has_element?(view, "[data-pipeline-step][data-diff]")
  end

  # The editor holds its session's document, never a version.
  test "in Parallel an earlier version is drawn on the canvas, the current one in the editor",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} =
      live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=history&pipeline_layout=parallel")

    refute has_element?(view, ".hidden #pipeline-flow-parallel")

    view |> element("#pipeline-flow-history-pick-1") |> render_click()
    assert has_element?(view, "#pipeline-flow[data-layout='canvas'][data-layouts-off]")
    assert has_element?(view, ".hidden #pipeline-flow-parallel")
    assert has_element?(view, "[data-flow-viewport]:not(.hidden)", "drop")

    view |> element("#pipeline-flow-history-pick-2") |> render_click()
    assert has_element?(view, "#pipeline-flow[data-layout='parallel']:not([data-layouts-off])")
    refute has_element?(view, ".hidden #pipeline-flow-parallel")
  end

  test "a picked step and the revision share the details column, a tab each",
       %{conn: conn, pipeline: pipeline} do
    view = history(conn, pipeline)
    refute has_element?(view, "#pipeline-flow-history-tabs")

    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "#pipeline-flow-history-tabs", "Revision 2")
    assert has_element?(view, "#pipeline-flow-history-tabs", "Rewrite")
    assert has_element?(view, "#pipeline-flow-details")
    refute has_element?(view, "#pipeline-flow-history")

    view |> element("#pipeline-flow-history-tabs [phx-value-tab='revision']") |> render_click()
    assert has_element?(view, "#pipeline-flow-history", "Revision 2")
    refute has_element?(view, "#pipeline-flow-details")

    # Another pick shows its details again.
    render_hook(view, "select_node", %{"path" => "match"})
    assert has_element?(view, "#pipeline-flow-history-tabs", "Match")
    refute has_element?(view, "#pipeline-flow-history")

    # Closing the details leaves the revision's panel, without tabs.
    render_hook(view, "close_node", %{})
    refute has_element?(view, "#pipeline-flow-history-tabs")
    assert has_element?(view, "#pipeline-flow-history")
  end

  test "in Parallel and Text the editor is read-only here, with no Save",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=history")

    for layout <- ["parallel", "text"] do
      render_click(view, "flow_layout", %{"layout" => layout})
      refute has_element?(view, "#pipeline-flow-parallel-save")
    end

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert has_element?(view, "#pipeline-flow-parallel-save")
  end

  test "History edits nothing: edit mode stops on the way in, and Edit is gone",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    assert has_element?(view, "#pipeline-flow-edit-bar")

    view |> element("#pipeline-flow-mode-history") |> render_click()

    refute has_element?(view, "#pipeline-flow-edit-bar")
    refute has_element?(view, "#pipeline-flow-actions")
    refute has_element?(view, "[data-flow-slot]")

    # An Edit sent anyway is ignored.
    render_hook(view, "flow_edit", %{})
    refute has_element?(view, "#pipeline-flow-edit-bar")

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save")
  end

  test "the picked step stays picked as another revision is drawn, found by its id",
       %{conn: conn, pipeline: pipeline} do
    view = history(conn, pipeline)

    render_hook(view, "select_node", %{"path" => "before/0"})
    view |> element("#pipeline-flow-history-pick-1") |> render_click()
    assert has_element?(view, "#pipeline-flow-details", "keep")
    assert has_element?(view, "#pipeline-flow-history-tabs")

    # The revision's tab stays the one shown.
    view |> element("#pipeline-flow-history-tabs [phx-value-tab='revision']") |> render_click()
    view |> element("#pipeline-flow-history-pick-2") |> render_click()
    assert has_element?(view, "#pipeline-flow-history", "Revision 2")
    assert has_element?(view, "#pipeline-flow-history-tabs", "Rewrite")

    # A step the revision does not hold: nothing picked there.
    render_hook(view, "select_node", %{"path" => "before/1"})
    assert has_element?(view, "#pipeline-flow-details", "new")
    view |> element("#pipeline-flow-history-pick-1") |> render_click()
    refute has_element?(view, "#pipeline-flow-details")
    assert has_element?(view, "#pipeline-flow-history", "Revision 1")
  end

  test "leaving History draws the flow as it was opened", %{conn: conn, pipeline: pipeline} do
    view = history(conn, pipeline)
    view |> element("#pipeline-flow-history-pick-1") |> render_click()

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()

    refute has_element?(view, "#pipeline-flow-history-list")
    refute has_element?(view, "#pipeline-flow-revision")
    assert has_element?(view, ~s|[data-flow-node="before/1"]|, "new")
  end

  test "the Workbench tab keeps its key while History draws other revisions",
       %{user: user, tenant: tenant, pipeline: pipeline} do
    {:ok, state} = FlowState.read(pipeline.id, user, tenant.id)
    key = PipelineFlowItem.key(state)

    state = state |> FlowState.show_details_tab("history", user) |> FlowHistory.pick(1, user)

    assert FlowState.historical?(state)
    assert PipelineFlowItem.key(state) == key
  end

  describe "diff/3" do
    test "a step moved to another list reads as moved, not changed",
         %{user: user, tenant: tenant, pipeline: pipeline} do
      {:ok, state} = FlowState.read(pipeline.id, user, tenant.id)
      old = state.pipeline
      new = %{old | before: [], after: old.before}

      diff = FlowHistory.diff(old, new, FlowGraph.build(new))

      assert diff.nodes == %{"after/0" => :moved, "after/1" => :moved}
      assert diff.removed == []
      assert diff.meta == []
      refute diff.match?
    end
  end

  describe "the tabs while a version is drawn" do
    defp at_current?(view, pipeline) do
      refute has_element?(view, "#pipeline-flow-revision")
      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert flow.history == nil
      assert flow.pipeline.revision == pipeline.revision
      true
    end

    test "Tests and Executions stay on with a version picked, and lead to the current revision",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ~w(tests executions) do
        view = history(conn, pipeline)
        view |> element("#pipeline-flow-history-pick-1") |> render_click()

        refute has_element?(view, "#pipeline-flow-mode-tests[disabled]")
        refute has_element?(view, "#pipeline-flow-mode-executions[disabled]")

        view |> element("#pipeline-flow-mode-#{tab}") |> render_click()

        assert has_element?(view, "#pipeline-flow-mode-#{tab}[aria-checked='true']")
        assert at_current?(view, pipeline)
        assert :sys.get_state(view.pid).socket.assigns.current_uri =~ "pipeline_tab=#{tab}"
      end
    end

    test "from a comparison too", %{conn: conn, pipeline: pipeline} do
      view = history(conn, pipeline) |> compare([1, 2])

      view |> element("#pipeline-flow-mode-tests") |> render_click()

      assert has_element?(view, "#pipeline-flow-mode-tests[aria-checked='true']")
      assert at_current?(view, pipeline)
    end

    test "after a Restore too", %{conn: conn, pipeline: pipeline, tenant: tenant} do
      view = history(conn, pipeline)
      view |> element("#pipeline-flow-history-pick-1") |> render_click()
      view |> element("#pipeline-flow-history-restore") |> render_click()

      view |> element("#pipeline-flow-mode-executions") |> render_click()

      assert has_element?(view, "#pipeline-flow-mode-executions[aria-checked='true']")

      assert at_current?(
               view,
               Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)
             )
    end

    test "stay off for a flow opened at an earlier revision", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1")

      assert has_element?(view, "#pipeline-flow-mode-tests[disabled]")
      assert has_element?(view, "#pipeline-flow-mode-executions[disabled]")

      view |> element("#pipeline-flow-mode-history") |> render_click()
      assert has_element?(view, "#pipeline-flow-mode-tests[disabled]")

      view |> element("#pipeline-flow-history-pick-2") |> render_click()
      assert has_element?(view, "#pipeline-flow-mode-executions[disabled]")
    end
  end

  describe "the pages" do
    setup %{tenant: tenant, user: user, pipeline: pipeline} do
      # 22 versions, revisions 1 to 22.
      pipeline =
        Enum.reduce(1..20, pipeline, fn n, pipeline ->
          pipeline
          |> Ash.Changeset.for_update(:update, %{priority: 100 + n},
            tenant: tenant.id,
            actor: user
          )
          |> Ash.update!(tenant: tenant.id)
        end)

      {:ok, pipeline: pipeline}
    end

    defp rows(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#pipeline-flow-history-list li[data-revision]")
      |> Enum.count()
    end

    defp page(view, number) do
      view
      |> element("#pipeline-flow-history-pager button[phx-value-page='#{number}']")
      |> render_click()

      view
    end

    defp address(view), do: :sys.get_state(view.pid).socket.assigns.current_uri

    test "20 a page, in the address, the last row compared across the page break",
         %{conn: conn, pipeline: pipeline} do
      view = history(conn, pipeline)

      assert rows(view) == 20

      # Revision 3, the page's last: what it changed from revision 2, on the next page.
      refute has_element?(view, "#pipeline-flow-history-list [data-revision='3']", "no field")
      assert has_element?(view, "#pipeline-flow-history-list [data-revision='3']", "1 field")

      page(view, 2)
      assert rows(view) == 2
      assert address(view) =~ "pipelines_history_page=2"
      refute has_element?(view, "#pipeline-flow-history-pager button[phx-value-page='3']")

      page(view, 1)
      refute address(view) =~ "pipelines_history_page"
    end

    test "ticks stay across pages, and two on different pages compare",
         %{conn: conn, pipeline: pipeline} do
      view = history(conn, pipeline) |> compare([22])

      page(view, 2)
      refute has_element?(view, "#pipeline-flow-history-diff")
      compare(view, [2])

      assert has_element?(view, "#pipeline-flow-history-diff")
      assert has_element?(view, "#pipeline-flow-history", "Revision 2 → 22")

      page(view, 1)
      assert has_element?(view, "#pipeline-flow-history-compare-22[checked]")
    end

    test "the revision drawn keeps its panel off the page", %{conn: conn, pipeline: pipeline} do
      view = history(conn, pipeline)

      page(view, 2)
      view |> element("#pipeline-flow-history-pick-1") |> render_click()
      assert has_element?(view, "#pipeline-flow-history-version", "create")

      page(view, 1)
      assert has_element?(view, "#pipeline-flow-history-version", "create")
      assert has_element?(view, "#pipeline-flow-history", "Revision 1")
    end

    test "a load opens the page; past the end the last, garbage the first",
         %{conn: conn, pipeline: pipeline} do
      path = ~p"/pipelines/#{pipeline}/flow"

      {:ok, view, _html} = live(conn, path <> "?pipeline_tab=history&pipelines_history_page=2")
      assert rows(view) == 2

      {:ok, view, _html} = live(conn, path <> "?pipeline_tab=history&pipelines_history_page=99")
      assert rows(view) == 2
      assert address(view) =~ "pipelines_history_page=2"

      {:ok, view, _html} = live(conn, path <> "?pipeline_tab=history&pipelines_history_page=x")
      assert rows(view) == 20
      refute address(view) =~ "pipelines_history_page"
    end

    test "Restore goes to the first page, where the new revision is",
         %{conn: conn, pipeline: pipeline} do
      view = history(conn, pipeline)

      page(view, 2)
      view |> element("#pipeline-flow-history-pick-1") |> render_click()
      view |> element("#pipeline-flow-history-restore") |> render_click()

      assert has_element?(view, "#pipeline-flow-history-list [data-revision='23']", "current")
      refute address(view) =~ "pipelines_history_page"
    end
  end

  test "a revision is linked to the task it was made for, and the link taken away",
       %{conn: conn, pipeline: pipeline, tenant: tenant, user: user} do
    {:ok, task} = Tasks.add(tenant.id, user, %{title: "Change the header"})

    view = history(conn, pipeline)
    assert has_element?(view, "#pipeline-flow-history-tasks", "No task.")

    # Cancel closes the picker and links nothing.
    view |> element("#pipeline-flow-history-task-choose") |> render_click()
    view |> element("#pipeline-flow-history-task-cancel") |> render_click()
    refute has_element?(view, "#pipeline-flow-history-task-form")
    assert has_element?(view, "#pipeline-flow-history-task-choose")

    view |> element("#pipeline-flow-history-task-choose") |> render_click()

    view
    |> form("#pipeline-flow-history-task-form", %{"task_id" => task.id})
    |> render_submit()

    assert has_element?(view, "#pipeline-flow-history-tasks", "Change the header")

    assert has_element?(
             view,
             "#pipeline-flow-history-list [data-revision='2']",
             "For Change the header"
           )

    [link] =
      PipelineChanges.for_pipeline(tenant.id, pipeline.id, user) |> Map.fetch!(2)

    assert link.how == :by_hand
    assert has_element?(view, "#pipeline-flow-history-task-#{link.id}", "Linked by")

    view |> element("#pipeline-flow-history-task-#{link.id}-unlink") |> render_click()
    assert has_element?(view, "#pipeline-flow-history-tasks", "No task.")
    refute has_element?(view, "#pipeline-flow-history-list [data-revision='2']", "For ")
  end

  test "a Workbench key with pipeline_tab=history opens on History",
       %{pipeline: pipeline, tenant: tenant, user: user} do
    item = %{current_user: user, tenant_id: tenant.id, page_url: "/pipelines"}

    assert {:ok, %{details_tab: :history, history: %{}}} =
             PipelineFlowItem.load("#{pipeline.id}?pipeline_tab=history", item)
  end

  test "Compare on a Workbench tab already open ticks the two revisions again",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/pipelines",
      "stored" => nil
    })

    # The pipeline already open as a link opens it, then Compare.
    render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
    key = "pipeline-flow:#{pipeline.id}?compare=1,2"
    render_hook(view, "open", %{"item" => key})
    assert has_element?(view, "[id$='-history-compare-1'][checked]")
    assert has_element?(view, "[id$='-history-compare-2'][checked]")

    # The comparison cleared, the tab open: Compare again ticks both.
    view |> element("[id$='-history-clear']") |> render_click()
    refute has_element?(view, "[id$='-history-compare-1'][checked]")

    # Minimised meanwhile, as one goes back to the task to click it.
    render_hook(view, "minimise", %{})
    render_hook(view, "open", %{"item" => key})
    assert has_element?(view, "[id$='-history-compare-1'][checked]")
    assert has_element?(view, "[id$='-history-compare-2'][checked]")
  end
end
