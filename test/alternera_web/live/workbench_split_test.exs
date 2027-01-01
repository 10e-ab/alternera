defmodule AlterneraWeb.WorkbenchSplitTest do
  @moduledoc """
  The Workbench split in panes (`docs/design/WORKBENCH_DESIGN.md`,
  `Workbench.Tabs`): the split buttons, every pane drawing its selected
  tab, splits nested up to four panes with a divider each, moving a tab
  within and between panes (the hook's `move_tab`), a pane's split
  collapsing when it empties, the dividers' ratios (`resize_split`),
  merging, Close and Escape in the focused pane, Close all across both
  panes, a reload, the editors' messages reaching the tab of the editor
  that sent them when a test editor and a pipeline editor are drawn at
  once, and two of a kind drawn side by side
  (`workbench_same_kind_test.exs` has more of that).

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.EditingSessionHelpers, only: [ask_session: 3]
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant(%{name: "WB split #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    on_exit(fn -> stop_sessions(tenant) end)

    a = create_http_exchange(tenant, %{url: "https://split.example.test/a"})
    b = create_http_exchange(tenant, %{url: "https://split.example.test/b"})
    c = create_http_exchange(tenant, %{url: "https://split.example.test/c"})
    d = create_http_exchange(tenant, %{url: "https://split.example.test/d"})

    {:ok,
     conn: log_in_user(conn, ada),
     tenant: tenant,
     a: "exchange:" <> a.id,
     b: "exchange:" <> b.id,
     c: "exchange:" <> c.id,
     d: "exchange:" <> d.id,
     mock: create_mock(tenant, "One"),
     other_test: create_mock(tenant, "Two"),
     pipeline: create_pipeline(tenant, "Pipe")}
  end

  defp create_mock(tenant, name) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "#{name} #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      host_pattern: "#{String.downcase(name)}.example.com",
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_pipeline(tenant, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "#{name} #{System.unique_integer([:positive])}",
        host_pattern: "#{String.downcase(name)}.example.com",
        priority: 50,
        before: [],
        implementation: [%{"id" => "next", "type" => "continue"}],
        after: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(Alternera.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
  end

  # A flow tab opens in the layout the URL names: Parallel draws its editor.
  defp mount_workbench(conn, stored \\ nil) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/tests?pipeline_layout=parallel",
      "stored" => stored
    })

    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()

  # Each pane's tab keys, and each pane's selected key.
  defp pane_keys(view) do
    document = doc(view)

    for pane <- strips(),
        keys =
          document
          |> LazyHTML.query("#{pane} [data-workbench-tab]")
          |> attrs("data-workbench-tab"),
        keys != [],
        do: keys
  end

  defp pane_selected(view) do
    document = doc(view)

    for pane <- strips(),
        key <-
          document
          |> LazyHTML.query("#{pane} [data-selected='true']")
          |> attrs("data-workbench-tab"),
        do: key
  end

  defp strips,
    do: ["#workbench-tabs", "#workbench-tabs-1", "#workbench-tabs-2", "#workbench-tabs-3"]

  defp attrs(nodes, name), do: LazyHTML.attribute(nodes, name)

  defp focused_pane(view),
    do: doc(view) |> LazyHTML.query("#workbench") |> attrs("data-focused") |> List.first()

  defp item_id(key), do: AlterneraWeb.Workbench.item_dom_id(key)

  defp session_key(tenant, "test:" <> id), do: Sessions.key(tenant.id, :test, id)
  defp session_key(tenant, "pipeline-flow:" <> id), do: Sessions.key(tenant.id, :pipeline, id)

  defp participants(tenant, key) do
    ask_session(session_key(tenant, key), [], &Session.snapshot(&1).participants)
  end

  defp draft(tenant, key) do
    {:ok, draft} = Sessions.draft(session_key(tenant, key))
    draft
  end

  defp settle(view, tenant, keys) do
    for key <- List.wrap(keys),
        do: ask_session(session_key(tenant, key), nil, &:sys.get_state/1)

    _ = render(view)
    :ok
  end

  describe "splitting" do
    test "the split buttons show with two tabs and no split", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.a)
      refute has_element?(view, "#workbench-split-right")
      refute has_element?(view, "#workbench-split-down")

      open(view, ctx.b)
      assert has_element?(view, "#workbench-split-right", "Split right")
      assert has_element?(view, "#workbench-split-down", "Split down")

      assert has_element?(
               view,
               "#workbench-name[title^='Scratch'] .alternera-bar-label",
               "Scratch"
             )

      # Every button of the bar has an icon, which stands alone where it is
      # narrow, and says what it does.
      for {id, icon, label} <- [
            {"split-right", "hero-view-columns", "Split right"},
            {"split-down", "hero-view-columns", "Split down"},
            {"minimise", "hero-minus", "Minimise"},
            {"close-all", "hero-x-circle-mini", "Close all"}
          ] do
        assert has_element?(view, "#workbench-#{id}[title^='#{label}'] .#{icon}")
        assert has_element?(view, "#workbench-#{id} .alternera-bar-label", label)
      end

      refute has_element?(view, "#workbench-unsplit")
    end

    test "Split right moves the selected tab into a second pane; both panes draw",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for key <- [ctx.a, ctx.b, ctx.c], do: open(view, key)
      render_click(view, "select", %{"key" => ctx.b})

      view |> element("#workbench-split-right") |> render_click()

      assert has_element?(view, "#workbench[data-split='right']")
      assert pane_keys(view) == [[ctx.a, ctx.c], [ctx.b]]
      assert pane_selected(view) == [ctx.c, ctx.b]
      assert focused_pane(view) == "1"
      assert has_element?(view, "#workbench-pane-0 ##{item_id(ctx.c)}")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(ctx.b)}")
      assert has_element?(view, "#workbench-divider[role='separator']")
      refute has_element?(view, "#workbench-split-right")
      assert has_element?(view, "#workbench-unsplit", "Merge panes")

      assert_push_event(view, "workbench:persist", %{split: "right", focused: 1})
    end

    test "Split down stacks the panes", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, ctx.a)
      open(view, ctx.b)
      view |> element("#workbench-split-down") |> render_click()

      assert has_element?(view, "#workbench[data-split='down']")
      assert has_element?(view, "#workbench-panes.flex-col")
      assert has_element?(view, "#workbench-divider[aria-orientation='horizontal']")
      assert pane_keys(view) == [[ctx.a], [ctx.b]]
    end

    test "Merge panes puts every tab back in one", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for key <- [ctx.a, ctx.b, ctx.c], do: open(view, key)
      view |> element("#workbench-split-right") |> render_click()

      view |> element("#workbench-unsplit") |> render_click()

      refute has_element?(view, "#workbench[data-split]")
      refute has_element?(view, "#workbench-panes")
      assert pane_keys(view) == [[ctx.a, ctx.b, ctx.c]]
      assert pane_selected(view) == [ctx.c]
    end
  end

  describe "nested splits" do
    # a b c d in one pane; Split right (d to the right), c dragged after
    # it, then Split down on the right pane: three panes, the right one a
    # column of two.
    setup %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for key <- [ctx.a, ctx.b, ctx.c, ctx.d], do: open(view, key)
      view |> element("#workbench-split-right") |> render_click()
      render_hook(view, "move_tab", %{"key" => ctx.c, "pane" => 1, "index" => 0})
      view |> element("#workbench-split-down") |> render_click()
      %{view: view}
    end

    test "Split down on the right pane nests a column: three panes, two dividers",
         %{view: view} = ctx do
      assert pane_keys(view) == [[ctx.a, ctx.b], [ctx.d], [ctx.c]]
      assert focused_pane(view) == "2"

      assert has_element?(view, "#workbench-panes[data-split='right'] > div > #workbench-pane-0")
      assert has_element?(view, "#workbench-panes-1[data-split='down'][data-workbench-split='1']")
      assert has_element?(view, "#workbench-panes-1 #workbench-pane-1")
      assert has_element?(view, "#workbench-panes-1 #workbench-pane-2")
      assert has_element?(view, "#workbench-divider[aria-orientation='vertical']")
      assert has_element?(view, "#workbench-divider-1[aria-orientation='horizontal']")

      for key <- [ctx.b, ctx.d, ctx.c],
          do: assert(has_element?(view, "##{item_id(key)}"))

      assert_push_event(view, "workbench:persist", %{
        layout: %{split: "right", children: [0, %{split: "down", children: [1, 2]}]}
      })
    end

    test "a 2x2 grid of four panes hides the split buttons", %{view: view} = ctx do
      render_hook(view, "focus_pane", %{"pane" => 0})
      assert has_element?(view, "#workbench-split-down")
      view |> element("#workbench-split-down") |> render_click()

      assert pane_keys(view) == [[ctx.a], [ctx.b], [ctx.d], [ctx.c]]
      assert has_element?(view, "#workbench-panes-0[data-split='down']")
      assert has_element?(view, "#workbench-panes-1[data-split='down']")
      for n <- 0..3, do: assert(has_element?(view, "#workbench-pane-#{n}"))
      refute has_element?(view, "#workbench-split-right")
      refute has_element?(view, "#workbench-split-down")
      assert has_element?(view, "#workbench-unsplit")
    end

    test "a tab dragged between panes that are not siblings", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => ctx.a, "pane" => 2, "index" => 1})
      assert pane_keys(view) == [[ctx.b], [ctx.d], [ctx.c, ctx.a]]
      assert focused_pane(view) == "2"
      assert has_element?(view, "#workbench-pane-2 ##{item_id(ctx.a)}")
    end

    test "closing a pane's last tab collapses its split", %{view: view} = ctx do
      view |> element("#workbench-pane-2-close") |> render_click()

      assert pane_keys(view) == [[ctx.a, ctx.b], [ctx.d]]
      refute has_element?(view, "#workbench-panes-1")
      refute has_element?(view, "#workbench-pane-2")
      assert has_element?(view, "#workbench-panes[data-split='right']")
      assert focused_pane(view) == "1"
    end

    test "the left pane emptied leaves the column as the whole layout", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => ctx.a, "pane" => 1, "index" => 0})
      render_hook(view, "move_tab", %{"key" => ctx.b, "pane" => 1, "index" => 0})

      assert pane_keys(view) == [[ctx.b, ctx.a, ctx.d], [ctx.c]]
      assert has_element?(view, "#workbench-panes[data-split='down']")
      refute has_element?(view, "#workbench-panes-1")
    end

    test "Merge panes joins all three in tree order", %{view: view} = ctx do
      view |> element("#workbench-unsplit") |> render_click()
      assert pane_keys(view) == [[ctx.a, ctx.b, ctx.d, ctx.c]]
      refute has_element?(view, "#workbench-panes")
    end

    test "a divider let go keeps its ratio; a bad path is ignored", %{view: view} do
      render_hook(view, "resize_split", %{"path" => "1", "ratio" => 0.3})
      assert has_element?(view, "#workbench-panes-1[data-ratio='0.3']")
      assert has_element?(view, "#workbench-divider-1[aria-valuenow='30']")
      assert has_element?(view, "#workbench-panes[data-ratio='0.5']")

      assert_push_event(view, "workbench:persist", %{
        layout: %{ratio: 0.5, children: [0, %{ratio: 0.3}]}
      })

      render_hook(view, "resize_split", %{"path" => "x-1", "ratio" => 0.3})
      render_hook(view, "resize_split", %{"path" => "0", "ratio" => 0.3})
      assert has_element?(view, "#workbench-panes[data-ratio='0.5']")
    end
  end

  describe "moving a tab" do
    setup %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for key <- [ctx.a, ctx.b, ctx.c], do: open(view, key)
      view |> element("#workbench-split-right") |> render_click()
      %{view: view}
    end

    test "onto the other pane moves it there, selected, that pane focused", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => ctx.a, "pane" => 1, "index" => 0})

      assert pane_keys(view) == [[ctx.b], [ctx.a, ctx.c]]
      assert pane_selected(view) == [ctx.b, ctx.a]
      assert focused_pane(view) == "1"
      assert has_element?(view, "#workbench-pane-1 ##{item_id(ctx.a)}")
    end

    test "within its pane reorders it", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => ctx.a, "pane" => 0, "index" => 1})
      assert pane_keys(view) == [[ctx.b, ctx.a], [ctx.c]]
      assert focused_pane(view) == "0"
    end

    test "the last tab of a pane dragged away closes the split", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => ctx.c, "pane" => 0, "index" => 2})

      refute has_element?(view, "#workbench[data-split]")
      assert pane_keys(view) == [[ctx.a, ctx.b, ctx.c]]
      assert pane_selected(view) == [ctx.c]
    end

    test "a move of no tab, or to no pane, is ignored", %{view: view} = ctx do
      render_hook(view, "move_tab", %{"key" => "exchange:nope", "pane" => 1, "index" => 0})
      render_hook(view, "move_tab", %{"key" => ctx.a, "pane" => "x", "index" => 0})
      assert pane_keys(view) == [[ctx.a, ctx.b], [ctx.c]]
    end
  end

  describe "the focused pane" do
    setup %{conn: conn} = ctx do
      view = mount_workbench(conn)
      for key <- [ctx.a, ctx.b], do: open(view, key)
      view |> element("#workbench-split-right") |> render_click()
      %{view: view}
    end

    test "a new tab opens in the focused pane", %{view: view} = ctx do
      render_hook(view, "focus_pane", %{"pane" => 0})
      assert focused_pane(view) == "0"
      open(view, ctx.c)
      assert pane_keys(view) == [[ctx.a, ctx.c], [ctx.b]]
    end

    test "opening a tab open in the other pane selects it there", %{view: view} = ctx do
      open(view, ctx.a)
      assert focused_pane(view) == "0"
      assert pane_keys(view) == [[ctx.a], [ctx.b]]
    end

    test "closing the focused pane's tab closes the split", %{view: view} = ctx do
      render_hook(view, "focus_pane", %{"pane" => 0})
      render_hook(view, "close_selected", %{})

      refute has_element?(view, "#workbench[data-split]")
      assert pane_keys(view) == [[ctx.b]]
    end

    test "each pane's Close closes its own tab", %{view: view} = ctx do
      view |> element("#workbench-pane-1-close") |> render_click()
      assert pane_keys(view) == [[ctx.a]]
      refute has_element?(view, "#workbench-pane-1")
      assert has_element?(view, "#workbench-close")
    end
  end

  describe "a reload" do
    test "restores the panes, the selections and the focus", %{conn: conn} = ctx do
      stored = %{
        "items" => [
          %{"key" => ctx.a, "tenant_id" => ctx.tenant.id, "pane" => 0},
          %{"key" => ctx.b, "tenant_id" => ctx.tenant.id, "pane" => 0},
          %{"key" => ctx.c, "tenant_id" => ctx.tenant.id, "pane" => 1}
        ],
        "selected" => ctx.a,
        "minimised" => false,
        "pinned" => true,
        "split" => "down",
        "focused" => 0,
        "pane_selected" => [ctx.a, ctx.c]
      }

      view = mount_workbench(conn, stored)

      assert has_element?(view, "#workbench[data-split='down']")
      assert pane_keys(view) == [[ctx.a, ctx.b], [ctx.c]]
      assert pane_selected(view) == [ctx.a, ctx.c]
      assert focused_pane(view) == "0"
    end
  end

  describe "a reload of nested panes" do
    test "restores the tree, its ratios, the selections and the focus", %{conn: conn} = ctx do
      item = fn key, pane -> %{"key" => key, "tenant_id" => ctx.tenant.id, "pane" => pane} end

      stored = %{
        "items" => [item.(ctx.a, 0), item.(ctx.b, 1), item.(ctx.c, 2), item.(ctx.d, 2)],
        "selected" => ctx.c,
        "minimised" => false,
        "pinned" => true,
        "layout" => %{
          "split" => "down",
          "ratio" => 0.4,
          "children" => [0, %{"split" => "right", "ratio" => 0.7, "children" => [1, 2]}]
        },
        "split" => "down",
        "focused" => 2,
        "pane_selected" => [ctx.a, ctx.b, ctx.c]
      }

      view = mount_workbench(conn, stored)

      assert pane_keys(view) == [[ctx.a], [ctx.b], [ctx.c, ctx.d]]
      assert pane_selected(view) == [ctx.a, ctx.b, ctx.c]
      assert focused_pane(view) == "2"
      assert has_element?(view, "#workbench-panes[data-split='down'][data-ratio='0.4']")
      assert has_element?(view, "#workbench-panes-1[data-split='right'][data-ratio='0.7']")
    end

    test "a pane whose tabs no longer open goes, and its split with it", %{conn: conn} = ctx do
      item = fn key, pane -> %{"key" => key, "tenant_id" => ctx.tenant.id, "pane" => pane} end

      stored = %{
        "items" => [
          item.(ctx.a, 0),
          item.("exchange:" <> Ecto.UUID.generate(), 1),
          item.(ctx.c, 2)
        ],
        "selected" => ctx.a,
        "layout" => %{
          "split" => "right",
          "children" => [0, %{"split" => "down", "children" => [1, 2]}]
        },
        "focused" => 1,
        "pane_selected" => [ctx.a, nil, ctx.c]
      }

      view = mount_workbench(conn, stored)

      assert pane_keys(view) == [[ctx.a], [ctx.c]]
      assert has_element?(view, "#workbench-panes[data-split='right']")
      refute has_element?(view, "#workbench-panes-1")
    end

    test "the two-pane copy, with its browser-kept ratio, still restores", %{conn: conn} = ctx do
      item = fn key, pane -> %{"key" => key, "tenant_id" => ctx.tenant.id, "pane" => pane} end

      stored = %{
        "items" => [item.(ctx.a, 0), item.(ctx.b, 1)],
        "selected" => ctx.b,
        "split" => "right",
        "focused" => 1,
        "pane_selected" => [ctx.a, ctx.b],
        "ratio" => 0.35
      }

      view = mount_workbench(conn, stored)

      assert pane_keys(view) == [[ctx.a], [ctx.b]]
      assert has_element?(view, "#workbench-panes[data-split='right'][data-ratio='0.35']")
      assert focused_pane(view) == "1"
    end
  end

  describe "a test editor beside a pipeline flow" do
    setup %{conn: conn} = ctx do
      view = mount_workbench(conn)
      test_key = "test:" <> ctx.mock.id
      pipeline_key = "pipeline-flow:" <> ctx.pipeline.id
      open(view, test_key)
      open(view, pipeline_key)
      view |> element("#workbench-split-right") |> render_click()
      settle(view, ctx.tenant, [test_key, pipeline_key])
      %{view: view, test_key: test_key, pipeline_key: pipeline_key}
    end

    test "both are drawn, each in its session, with its own footer", %{view: view} = ctx do
      assert has_element?(view, "#workbench-pane-0 #p0-test-editor-form")
      assert has_element?(view, "#workbench-pane-1 #p1-pipeline-editor-form")
      assert has_element?(view, "#workbench-pane-0-actions #wb-test-editor-save")
      assert has_element?(view, "#workbench-pane-1 #" <> item_id(ctx.pipeline_key) <> "-flow")
      assert [_] = participants(ctx.tenant, ctx.test_key)
      assert [_] = participants(ctx.tenant, ctx.pipeline_key)
    end

    test "a dirty pipeline editor marks its own tab only", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Unsaved pipe"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.pipeline_key)
      assert draft(ctx.tenant, ctx.pipeline_key).dirty

      # The test tab is clean: its Close closes it at once.
      view |> element("#workbench-pane-0-close") |> render_click()
      assert pane_keys(view) == [[ctx.pipeline_key]]

      # The pipeline's asks.
      view |> element("#workbench-close") |> render_click()
      assert has_element?(view, "#" <> item_id(ctx.pipeline_key) <> "-flow-close-warning")
    end

    test "a dirty test editor marks its own tab only", %{view: view} = ctx do
      view
      |> form("#p0-test-editor-form", %{"test" => %{"name" => "Unsaved test"}})
      |> render_change()

      settle(view, ctx.tenant, ctx.test_key)
      assert draft(ctx.tenant, ctx.test_key).dirty

      view |> element("#workbench-pane-1-close") |> render_click()
      assert pane_keys(view) == [[ctx.test_key]]

      view |> element("#workbench-close") |> render_click()
      assert has_element?(view, "#wb-test-editor-close-warning")
    end

    test "each editor's edits reach its own session", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Pipe draft"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      view
      |> form("#p0-test-editor-form", %{"test" => %{"name" => "Test draft"}})
      |> render_change()

      settle(view, ctx.tenant, [ctx.test_key, ctx.pipeline_key])
      assert draft(ctx.tenant, ctx.pipeline_key).document["name"] == "Pipe draft"
      assert draft(ctx.tenant, ctx.test_key).document["name"] == "Test draft"
    end

    test "a save retitles the tab of the editor that saved", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Renamed pipe"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.pipeline_key)
      view |> form("#p1-pipeline-editor-form") |> render_submit()
      settle(view, ctx.tenant, ctx.pipeline_key)

      assert has_element?(
               view,
               "#workbench-tabs-1 [data-workbench-tab='#{ctx.pipeline_key}']",
               "Renamed pipe"
             )

      refute has_element?(
               view,
               "#workbench-tabs [data-workbench-tab='#{ctx.test_key}']",
               "Renamed pipe"
             )

      assert pane_keys(view) == [[ctx.test_key], [ctx.pipeline_key]]
    end

    test "Close all closes the clean tab and stops at the dirty editor", %{view: view} = ctx do
      view
      |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => "Unsaved pipe"}})
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(view, ctx.tenant, ctx.pipeline_key)
      view |> element("#workbench-close-all") |> render_click()

      assert pane_keys(view) == [[ctx.pipeline_key]]
      assert has_element?(view, "#" <> item_id(ctx.pipeline_key) <> "-flow-close-warning")
    end

    test "a message naming a closed tab is dropped", %{view: view} = ctx do
      send(view.pid, {:workbench_item, "test:gone", {:test_editor_dirty, true}})
      assert pane_keys(view) == [[ctx.test_key], [ctx.pipeline_key]]
    end
  end

  describe "two test editors" do
    test "both are drawn, each in its session, the second pane's ids prefixed",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = "test:" <> ctx.mock.id
      two = "test:" <> ctx.other_test.id
      open(view, one)
      open(view, two)
      view |> element("#workbench-split-right") |> render_click()
      settle(view, ctx.tenant, [one, two])

      assert has_element?(view, "#workbench-pane-0 ##{item_id(one)} #p0-test-editor-form")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(two)} #p1-test-editor-form")
      assert [_] = participants(ctx.tenant, one)
      assert [_] = participants(ctx.tenant, two)

      view
      |> form("#p1-test-editor-form", %{"test" => %{"name" => "Second draft"}})
      |> render_change()

      settle(view, ctx.tenant, [one, two])
      assert draft(ctx.tenant, two).document["name"] == "Second draft"
      refute draft(ctx.tenant, one).dirty
    end
  end

  describe "two viewers of a kind, one in each pane" do
    # Opens `keys` in order, splits the last one into the second pane and
    # renders: a duplicate DOM id fails the render (LiveViewTest).
    defp split_with(conn, keys) do
      view = mount_workbench(conn)
      for key <- keys, do: open(view, key)
      view |> element("#workbench-split-right") |> render_click()
      view
    end

    test "two exchanges are both drawn, each footer with ids of its own", %{conn: conn} = ctx do
      view = split_with(conn, [ctx.a, ctx.b])

      assert has_element?(view, "#workbench-pane-0 ##{item_id(ctx.a)}")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(ctx.b)}")
      assert has_element?(view, "#workbench-pane-0-actions #workbench-exchange-show-in-search")

      assert has_element?(
               view,
               "#workbench-pane-1-actions #workbench-exchange-show-in-search-pane-1"
             )
    end

    test "two traces are both drawn", %{conn: conn} = ctx do
      traces =
        for name <- ["one", "two"] do
          root = create_http_exchange(ctx.tenant, %{url: "https://split.example.test/#{name}"})

          create_http_exchange(ctx.tenant, %{
            url: "https://split.example.test/#{name}/child",
            parent_exchange_id: root.id,
            trace_id: root.id
          })

          "trace:" <> root.id
        end

      view = split_with(conn, traces)

      assert has_element?(view, "#workbench-pane-0 ##{item_id(List.first(traces))}")
      assert has_element?(view, "#workbench-pane-0 #p0-trace-modal-members")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(List.last(traces))}")
      assert has_element?(view, "#workbench-pane-1 #p1-trace-modal-members")
    end

    test "two exchanges' pipeline executions are both drawn", %{conn: conn} = ctx do
      pipeline =
        insert_pipeline(%{
          tenant_id: ctx.tenant.id,
          name: "Split Exec Pipeline",
          host_pattern: "split.example.test",
          priority: 10
        })

      keys =
        for name <- ["one", "two"] do
          exchange =
            create_http_exchange(ctx.tenant, %{
              url: "https://split.example.test/pe/#{name}",
              applied_pipeline_ids: [pipeline.id]
            })

          PipelineExecution
          |> Ash.Changeset.for_create(:create, %{
            tenant_id: ctx.tenant.id,
            pipeline_id: pipeline.id,
            exchange_id: exchange.id,
            method: "GET",
            original_url: exchange.url,
            transformed_url: exchange.url,
            conditions_matched: true,
            summary: %{"steps" => []},
            execution_time_us: 900,
            success: true
          })
          |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

          "pipeline-executions:" <> exchange.id
        end

      view = split_with(conn, keys)

      assert has_element?(view, "#workbench-pane-0 ##{item_id(List.first(keys))}")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(List.last(keys))}")
      assert has_element?(view, "#workbench-pane-1 #p1-wb-pipeline-executions-header")

      # A trace beside them is drawn too.
      root = create_http_exchange(ctx.tenant, %{url: "https://split.example.test/t"})

      create_http_exchange(ctx.tenant, %{
        url: "https://split.example.test/t/child",
        parent_exchange_id: root.id,
        trace_id: root.id
      })

      render_hook(view, "focus_pane", %{"pane" => 0})
      open(view, "trace:" <> root.id)
      assert has_element?(view, "#workbench-pane-0 ##{item_id("trace:" <> root.id)}")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(List.last(keys))}")
    end

    test "two executions of one test are both drawn", %{conn: conn} = ctx do
      keys =
        for _n <- 1..2 do
          execution =
            TestExecution
            |> Ash.Changeset.for_create(
              :create,
              %{
                tenant_id: ctx.tenant.id,
                test_id: ctx.mock.id,
                execution_type: :mock,
                execution_result: :success,
                match_type: :conditions
              },
              authorize?: false
            )
            |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

          "test-execution:" <> execution.id
        end

      view = split_with(conn, keys)

      assert has_element?(view, "#workbench-pane-0 ##{item_id(List.first(keys))}")
      assert has_element?(view, "#workbench-pane-1 ##{item_id(List.last(keys))}")
    end
  end
end
