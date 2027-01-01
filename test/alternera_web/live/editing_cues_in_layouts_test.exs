defmodule AlterneraWeb.EditingCuesInLayoutsTest do
  @moduledoc """
  What an agent in the draft looks like on the layouts without cards: the
  flow's Horizontal and Vertical canvas (`FlowState.collab/3`,
  `EditingPresence.node_badges/1`) and the Text layout (`EditingTextMarks`).
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.TestText
  alias AlterneraWeb.EditingTextMarks
  alias AlterneraWeb.TestsLive.Editor.FlowMode

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Cues #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada", current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Cues #{System.unique_integer([:positive])}",
        host_pattern: "cues.example.com",
        before: [
          %{"id" => "tag", "plugin" => "rewrite", "settings" => %{"rewrites" => []}},
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ]
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, ada), ada: ada, pipeline: pipeline, key: key}
  end

  defp agent_joins(key, ada) do
    session = Sessions.lookup(key)

    agent = %{
      ada
      | __metadata__:
          Map.put(ada.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
    }

    {:ok, id, _snapshot} = Session.join(session, agent, lease: true)
    {session, id}
  end

  defp eventually(check, tries \\ 50) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(check, tries - 1)
    end
  end

  describe "the canvas" do
    test "a Workbench tab shows who is in the draft in the frame's title row", ctx do
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{ctx.pipeline.id}"})

      refute has_element?(view, "#workbench-modal-title-center")

      agent_joins(ctx.key, ctx.ada)

      assert eventually(fn ->
               has_element?(view, "#workbench-modal-title-center [data-editing-participant]")
             end)

      # The tabs stay in the toolbar; fullscreen hides the frame.
      assert has_element?(view, ".alternera-flow-header [id$='-flow-mode-tests']")
      assert has_element?(view, ".alternera-flow-fullscreen-only [data-editing-participant]")
    end

    test "the user in another window is in the title row too", ctx do
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      # The same user's editor in another window (another process) holds
      # the draft before the tab opens; the diagram edits as that participant
      # but is not it.
      {:ok, session} = Sessions.open(ctx.key, idle_ms: 60_000)
      {:ok, _id, _snapshot} = Session.join(session, ctx.ada)
      render_hook(view, "open", %{"item" => "pipeline-flow:#{ctx.pipeline.id}"})

      assert eventually(fn ->
               has_element?(view, "#workbench-modal-title-center [data-editing-participant]")
             end)
    end

    test "shows who is in the draft and on which step, and what they changed until seen", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      assert render(view)

      {session, agent} = agent_joins(ctx.key, ctx.ada)

      assert eventually(fn ->
               has_element?(view, "#pipeline-flow-editing-presence [data-editing-participant]")
             end)

      :ok = Session.working_on(session, agent, "tag", "settings", "adding a header")
      badges = "#pipeline-flow-node-before\\/0-editing"
      assert eventually(fn -> has_element?(view, badges, "dev-agent") end)

      {:ok, _rev} =
        Session.apply(session, agent, %{
          "type" => "set_meta",
          "field" => "description",
          "value" => "from the agent"
        })

      pipeline = "#pipeline-flow-node-pipeline-editing"
      assert eventually(fn -> has_element?(view, pipeline <> " [data-editing-mark]") end)

      view |> render_hook("select_node", %{"path" => "pipeline"})
      assert has_element?(view, "#pipeline-flow-mark-panel", "from the agent")

      # The change reads as a line diff; the whole values wait behind a
      # client-side toggle.
      assert has_element?(
               view,
               "#pipeline-flow-mark-panel-change-0-diff [data-diff-line='added']",
               "from the agent"
             )

      assert has_element?(view, "#pipeline-flow-mark-panel-change-0-toggle")
      assert has_element?(view, "#pipeline-flow-mark-panel-change-0-full.hidden")

      view |> element("#pipeline-flow-mark-panel-seen") |> render_click()
      refute has_element?(view, pipeline <> " [data-editing-mark]")
    end
  end

  describe "the test's canvas" do
    test "turns the session's places into its nodes" do
      collab = %{
        me: "me",
        target: nil,
        open: nil,
        participants: [
          %{
            id: "a",
            name: "agent",
            focus: "meta",
            field: "host_pattern",
            participant_kind: :agent,
            mode: :edit
          }
        ],
        marks: [
          %{
            key: "k",
            node: "meta",
            field: "status_code",
            agent: "agent",
            color: "bg-sky-600",
            recent: false,
            keys: ["k"],
            changes: []
          }
        ]
      }

      html =
        render_component(&FlowMode.canvas/1,
          doc: %{"type" => "mock", "name" => "T", "status_code" => 200},
          layout: :horizontal,
          run: nil,
          collab: collab,
          user: nil,
          myself: nil,
          dom_prefix: ""
        )

      doc = LazyHTML.from_fragment(html)
      badge = fn node -> LazyHTML.query(doc, "#test-flow-horizontal-node-#{node}-editing") end

      assert LazyHTML.text(badge.("answer")) =~ "agent"
      assert LazyHTML.text(badge.("answer")) =~ "changed"
      assert LazyHTML.text(badge.("match")) =~ "agent"
      assert Enum.empty?(Enum.to_list(badge.("test")))
    end
  end

  describe "the Text layout" do
    test "a Workbench tab shows who is in the editor's draft in the frame's title row", ctx do
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{ctx.pipeline.id}"})
      view |> element("[id$='-flow-layout-text']") |> render_click()

      refute has_element?(view, "#workbench-modal-title-center")

      agent_joins(ctx.key, ctx.ada)

      assert eventually(fn ->
               has_element?(view, "#workbench-modal-title-center [data-editing-participant]")
             end)

      # The editor's heading keeps its own row for fullscreen only.
      assert has_element?(view, "[id$='editing-presence-row'].alternera-flow-fullscreen-only")
    end

    test "the page opens in a Workbench, as its own tab", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      button = "#pipeline-flow-open-in-workbench[data-workbench-choose]"

      assert has_element?(
               view,
               "#{button}[data-workbench-open^='pipeline-flow:#{ctx.pipeline.id}']:not([disabled])"
             )

      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/new/flow")
      assert has_element?(view, "#{button}[disabled][title='Create the pipeline first']")
    end

    test "a tab keeps showing the draft when the page it was opened from leaves", ctx do
      # A session stops `:editing_idle_ms` (100 ms in tests) after its last
      # participant leaves: on a busy machine the tab joined later than that.
      Alternera.ScopedEnv.put_test_override(:editing_idle_ms, 60_000)
      {:ok, page, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      render(page)
      session = Sessions.lookup(ctx.key)
      assert eventually(fn -> Session.participant_of(session, ctx.ada) end)
      me = Session.participant_of(session, ctx.ada)

      {:ok, _rev} =
        Session.apply(session, me, %{"type" => "set_meta", "field" => "priority", "value" => 41})

      {:ok, tab, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(tab, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(tab, "open", %{"item" => "pipeline-flow:#{ctx.pipeline.id}"})
      node = "[id$='flow-node-pipeline']"
      assert has_element?(tab, node, "41")

      GenServer.stop(page.pid)

      # The tab takes a place of its own, and is still drawn from the draft
      # once it has followed the page's leaving.
      assert eventually(fn -> Session.participant_of(session, ctx.ada) not in [nil, me] end)
      assert has_element?(tab, node, "41")
    end

    test "marks where an agent is, and clears a change seen", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
      view |> element("#pipeline-flow-layout-text") |> render_click()
      render_hook(element(view, "#pipeline-text"), "pipeline_text_open", %{})

      {session, agent} = agent_joins(ctx.key, ctx.ada)
      :ok = Session.working_on(session, agent, "tag", "settings", "adding a header")

      assert_push_event(view, "pipeline_text:marks", %{
        marks: [%{kind: "here", name: "dev-agent", title: "dev-agent is working here" <> _}]
      })
    end
  end

  describe "place_line" do
    @text """
    name: Cues
    host_pattern: cues.example.com
    labels:
      team: a
    conditions: []
    before:
    - id: tag
      plugin: rewrite
      timeout_ms: 100
      configuration:
        rewrites: []
    - id: answer
      plugin: respond
    """

    test "finds a pipeline's places, and nil for one the text does not show" do
      assert PipelineText.place_line(@text, {"meta", "host_pattern"}) == 2
      assert PipelineText.place_line(@text, {"labels", "team"}) == 3
      assert PipelineText.place_line(@text, {"match", nil}) == 5
      assert PipelineText.place_line(@text, {"before", nil}) == 6
      assert PipelineText.place_line(@text, {"tag", nil}) == 7
      assert PipelineText.place_line(@text, {"tag", "settings"}) == 10
      assert PipelineText.place_line(@text, {"tag", "timeout_ms"}) == 9
      # Not under the next step.
      assert PipelineText.place_line(@text, {"answer", "timeout_ms"}) == 12
      assert PipelineText.place_line(@text, {"gone", nil}) == nil
    end

    test "finds a test's places" do
      text = "name: T\nstatus_code: 200\nresponse_headers: []\nconditions: []\n"

      assert TestText.place_line(text, {"meta", "status_code"}) == 2
      assert TestText.place_line(text, {"h1", "header"}) == 3
      assert TestText.place_line(text, {"e1", "condition"}) == 4
      assert TestText.place_line(text, {"meta", "unknown"}) == nil
    end
  end

  describe "marks/3" do
    test "leave this participant out, and a place the text does not show" do
      collab = %{
        me: "me",
        participants: [
          %{id: "me", name: "Ada", focus: "tag"},
          %{id: "a", name: "agent", focus: "tag", field: nil},
          %{id: "b", name: "Bob", focus: "gone", field: nil}
        ],
        marks: []
      }

      line = fn _text, {node, _field} -> if node == "tag", do: 7 end

      assert [%{line: 7, kind: "here", name: "agent"}] =
               EditingTextMarks.marks(collab, fn -> "text" end, line)
    end

    test "do not read the text when nobody is there" do
      collab = %{me: "me", participants: [%{id: "me", focus: "tag"}], marks: []}
      assert EditingTextMarks.marks(collab, fn -> flunk("read") end, fn _, _ -> 1 end) == []
    end
  end
end
