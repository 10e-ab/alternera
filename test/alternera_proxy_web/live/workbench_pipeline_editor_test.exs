defmodule AlterneraProxyWeb.WorkbenchPipelineEditorTest do
  @moduledoc """
  The pipeline editor as a Workbench item (step 4 of
  `docs/WORKBENCH_DESIGN.md`, `Workbench.PipelineEditorItem`) in isolation:
  saved and new pipelines as tabs, one tab per pipeline whose preview
  follows the exchange it is asked for with, the close question on a draft
  with unsaved changes and each of its answers, Close all stopping at the
  first such tab, saving (kept open, closed, a new pipeline re-keyed in
  place), the editing session joined while the tab is drawn and left when
  it is not, a Call step's Edit opening the called pipeline after the
  caller, and a reload.

  As in `workbench_live_test.exs`, the hook's events are pushed with
  `render_hook/3`.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use AlterneraProxyWeb.ConnCase, async: false
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    # What does not open or restore is logged at warning and info level.
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant(%{name: "WB pipelines #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    [one, two, three] = for name <- ["One", "Two", "Three"], do: create_pipeline(tenant, name)

    on_exit(fn -> stop_sessions(tenant) end)

    {:ok, conn: log_in_user(conn, ada), tenant: tenant, one: one, two: two, three: three}
  end

  defp create_pipeline(tenant, name, sections \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com",
          priority: 50,
          before: [],
          implementation: [%{"id" => "next", "type" => "continue"}],
          after: []
        },
        sections
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(AlterneraProxy.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})
  defp key(pipeline), do: "pipeline:" <> pipeline.id

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  defp selected_key(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-selected='true']")
    |> LazyHTML.attribute("data-workbench-tab")
    |> List.first()
  end

  defp tab_title(view, key) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(
      ~s(#workbench-tabs [data-workbench-tab="#{key}"] button[phx-click="select"])
    )
    |> LazyHTML.attribute("title")
    |> List.first()
  end

  defp select_tab(view, key), do: render_click(view, "select", %{"key" => key})

  # With the `_target` a browser sends (`EditingPostedFields.take/3`).
  defp type_name(view, name) do
    view
    |> form("#p0-pipeline-editor-form", %{"pipeline" => %{"name" => name}})
    |> render_change(%{"_target" => ["pipeline", "name"]})
  end

  defp session_key(tenant, "pipeline:new:" <> uuid),
    do: Sessions.key(tenant.id, :pipeline, "new:" <> uuid)

  defp session_key(tenant, "pipeline:" <> id), do: Sessions.key(tenant.id, :pipeline, id)

  defp clients(tenant, key) do
    case Sessions.lookup(session_key(tenant, key)) do
      nil -> []
      pid -> Session.snapshot(pid).clients
    end
  end

  defp draft(tenant, key) do
    {:ok, draft} = Sessions.draft(session_key(tenant, key))
    draft
  end

  # The session has applied what the editor sent, and the Workbench has
  # handled what the editor told it.
  defp settle(view, tenant, key) do
    if pid = Sessions.lookup(session_key(tenant, key)), do: :sys.get_state(pid)
    _ = render(view)
    :ok
  end

  defp stored(ctx, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: ctx.tenant.id)

  defp exchange(ctx, path) do
    create_http_exchange(ctx.tenant, %{
      url: "https://wbpipe.example.test#{path}",
      response_storage_type: :inline_text,
      response_text_body: ~s({"ok": true}),
      response_body_size: 12,
      response_content_type: "application/json"
    })
  end

  describe "opening" do
    test "a saved pipeline opens with its title and its editor", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))

      assert tab_keys(view) == [key(ctx.one)]
      assert tab_title(view, key(ctx.one)) == "Edit · " <> ctx.one.name
      assert has_element?(view, "#workbench-item-pipeline-#{ctx.one.id} #p0-pipeline-editor-form")
      assert has_element?(view, "#wb-pipeline-editor-save")
      assert has_element?(view, "#workbench-close")
    end

    # An editor's frame is pinned from its first tab (`Item.pins_frame?/0`).
    test "an editor's tab pins the frame on its own", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))

      assert has_element?(view, "#workbench[data-pinned='true']")
      assert has_element?(view, "#workbench-modal-row[data-modal-pinned]")
      # At the top of the window, not at a viewer's corner.
      assert has_element?(view, "#workbench[data-pin-at-top='true']")
    end

    test "a member who may not write pipelines gets it read-only", %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = mount_workbench(log_in_user(conn, viewer))
      open(view, key(ctx.one))

      assert tab_title(view, key(ctx.one)) == "View · " <> ctx.one.name
      assert has_element?(view, "#p0-pipeline-editor-form")
      refute has_element?(view, "#wb-pipeline-editor-save")
    end

    test "a new pipeline opens as pipeline:new:<uuid>, titled New pipeline", %{conn: conn} do
      view = mount_workbench(conn)
      open(view, "pipeline:new")

      assert [key] = tab_keys(view)
      assert key =~ ~r/^pipeline:new:[0-9a-f-]{36}$/
      assert tab_title(view, key) == "New pipeline"
      assert has_element?(view, "#p0-pipeline-editor-form")

      # The same seed again is the same tab; another seed is another.
      open(view, "pipeline:new")
      assert tab_keys(view) == [key]
    end

    test "a new pipeline from an exchange is seeded from it", %{conn: conn} = ctx do
      seed = exchange(ctx, "/orders/7")
      view = mount_workbench(conn)
      open(view, "pipeline:new?from_exchange=#{seed.id}")

      assert [_key] = tab_keys(view)
      assert has_element?(view, "#p0-pipeline_host_pattern[value='wbpipe.example.test']")
      refute has_element?(view, "#p0-wb-pipeline-editor-notice")

      # Another seed is another tab.
      open(view, "pipeline:new")
      assert [_seeded, _blank] = tab_keys(view)
    end

    test "a seed the exchange cannot give opens a blank pipeline and says why", %{conn: conn} do
      view = mount_workbench(conn)

      capture_log(fn -> open(view, "pipeline:new?from_exchange=#{Ecto.UUID.generate()}") end)

      assert [_key] = tab_keys(view)
      assert has_element?(view, "#p0-wb-pipeline-editor-notice", "Request not found.")
    end

    test "a member who may not write pipelines gets no new pipeline", %{conn: conn} = ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")
      view = mount_workbench(log_in_user(conn, viewer))

      log = capture_log(fn -> open(view, "pipeline:new") end)

      assert log =~ ~s(Could not open "pipeline:new")
      assert tab_keys(view) == []
    end

    test "a pipeline of another tenant does not open", %{conn: conn} do
      other = create_tenant(%{name: "WB other #{System.unique_integer([:positive])}"})
      foreign = create_pipeline(other, "Foreign")
      view = mount_workbench(conn)

      log = capture_log(fn -> open(view, key(foreign)) end)

      assert log =~ ~s(Could not open "#{key(foreign)}")
      assert tab_keys(view) == []
    end
  end

  describe "the preview's exchange" do
    test "is the one asked for; asking again with another selects the tab and switches it, the draft untouched",
         %{conn: conn} = ctx do
      first = exchange(ctx, "/first")
      second = exchange(ctx, "/second")
      view = mount_workbench(conn)

      open(view, key(ctx.one) <> "?exchange=#{first.id}")
      assert tab_keys(view) == [key(ctx.one)]
      settle(view, ctx.tenant, key(ctx.one))
      assert has_element?(view, "#p0-pipeline-opened-exchange", String.slice(first.id, -8, 8))

      type_name(view, "Draft across exchanges")
      settle(view, ctx.tenant, key(ctx.one))

      open(view, key(ctx.two))
      assert selected_key(view) == key(ctx.two)

      open(view, key(ctx.one) <> "?exchange=#{second.id}")
      assert tab_keys(view) == [key(ctx.one), key(ctx.two)]
      assert selected_key(view) == key(ctx.one)
      settle(view, ctx.tenant, key(ctx.one))
      assert has_element?(view, "#p0-pipeline-opened-exchange", String.slice(second.id, -8, 8))
      assert has_element?(view, "#p0-pipeline_name[value='Draft across exchanges']")
      assert draft(ctx.tenant, key(ctx.one)).dirty
    end

    test "switches in place on the tab shown, keeping the unsaved edits", %{conn: conn} = ctx do
      first = exchange(ctx, "/first")
      second = exchange(ctx, "/second")
      view = mount_workbench(conn)

      open(view, key(ctx.one) <> "?exchange=#{first.id}")
      type_name(view, "Kept in place")
      settle(view, ctx.tenant, key(ctx.one))

      open(view, key(ctx.one) <> "?exchange=#{second.id}")
      settle(view, ctx.tenant, key(ctx.one))

      assert tab_keys(view) == [key(ctx.one)]
      assert has_element?(view, "#p0-pipeline-opened-exchange", String.slice(second.id, -8, 8))
      assert has_element?(view, "#p0-pipeline_name[value='Kept in place']")
    end
  end

  describe "closing" do
    test "a clean editor closes at once", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))

      view |> element("#workbench-close") |> render_click()
      assert tab_keys(view) == []
    end

    test "Close, × and Escape on unsaved changes ask; Keep editing stays", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))
      type_name(view, "Unsaved")
      settle(view, ctx.tenant, key(ctx.one))

      ask = fn ->
        assert has_element?(view, "#wb-pipeline-editor-close-warning", "unsaved changes")
        assert has_element?(view, "#wb-pipeline-editor-close-keep", "Close and keep the draft")
        assert has_element?(view, "#wb-pipeline-editor-close-discard", "Discard and close")
        assert has_element?(view, "#wb-pipeline-editor-close-save", "Save and close")
        refute has_element?(view, "#workbench-close")
        refute has_element?(view, "#wb-pipeline-editor-save")
        assert tab_keys(view) == [key(ctx.one)]

        view |> element("#wb-pipeline-editor-close-stay") |> render_click()
        refute has_element?(view, "#wb-pipeline-editor-close-warning")
        assert has_element?(view, "#workbench-close")
      end

      view |> element("#workbench-close") |> render_click()
      ask.()

      view |> element("#workbench-tab-0-close") |> render_click()
      ask.()

      # Escape (and the backdrop) send the frame's cancel.
      render_hook(view, "close_selected", %{"key" => "Escape"})
      ask.()
    end

    test "Discard and close closes the tab and drops the draft", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))
      type_name(view, "Thrown away")
      settle(view, ctx.tenant, key(ctx.one))

      view |> element("#workbench-close") |> render_click()
      view |> element("#wb-pipeline-editor-close-discard") |> render_click()

      assert_push_event(view, "notification", %{message: "Unsaved changes discarded"})
      assert tab_keys(view) == []
      refute draft(ctx.tenant, key(ctx.one)).dirty
      assert stored(ctx, ctx.one).name == ctx.one.name
    end

    test "Close and keep the draft closes the tab and keeps the draft", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))
      type_name(view, "Kept for later")
      settle(view, ctx.tenant, key(ctx.one))

      view |> element("#workbench-tab-0-close") |> render_click()
      view |> element("#wb-pipeline-editor-close-keep") |> render_click()
      settle(view, ctx.tenant, key(ctx.one))

      assert tab_keys(view) == []
      assert draft(ctx.tenant, key(ctx.one)).dirty
      assert draft(ctx.tenant, key(ctx.one)).document["name"] == "Kept for later"
      assert clients(ctx.tenant, key(ctx.one)) == []
    end

    test "Save and close saves and closes the tab, the neighbour selected", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.two))
      open(view, key(ctx.one))
      select_tab(view, key(ctx.two))
      select_tab(view, key(ctx.one))
      type_name(view, "Saved on the way out")
      settle(view, ctx.tenant, key(ctx.one))

      view |> element("#workbench-close") |> render_click()

      assert has_element?(
               view,
               "#wb-pipeline-editor-close-save[type='submit'][form='p0-pipeline-editor-form'][name='close'][value='true']"
             )

      view |> form("#p0-pipeline-editor-form") |> render_submit(%{"close" => "true"})

      assert_push_event(view, "notification", %{message: "Pipeline updated successfully"})
      assert stored(ctx, ctx.one).name == "Saved on the way out"
      assert tab_keys(view) == [key(ctx.two)]
      assert selected_key(view) == key(ctx.two)
    end

    test "a new pipeline's question has no draft to keep", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "pipeline:new")
      [key] = tab_keys(view)
      type_name(view, "Never saved")
      settle(view, ctx.tenant, key)

      view |> element("#workbench-close") |> render_click()

      assert has_element?(
               view,
               "#wb-pipeline-editor-close-warning",
               "This pipeline is not saved yet. Save it, or discard it."
             )

      refute has_element?(view, "#wb-pipeline-editor-close-keep")

      view |> element("#wb-pipeline-editor-close-discard") |> render_click()
      assert tab_keys(view) == []
      assert draft(ctx.tenant, key) == nil
    end

    test "Close all closes the clean tabs before the first dirty one and stops there",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      [one, two, three] = for p <- [ctx.one, ctx.two, ctx.three], do: key(p)

      open(view, one)
      open(view, two)
      type_name(view, "Two, unsaved")
      settle(view, ctx.tenant, two)
      open(view, three)
      assert selected_key(view) == three

      view |> element("#workbench-close-all") |> render_click()
      settle(view, ctx.tenant, two)

      assert tab_keys(view) == [two, three]
      assert selected_key(view) == two
      assert has_element?(view, "#wb-pipeline-editor-close-warning")

      view |> element("#wb-pipeline-editor-close-keep") |> render_click()
      assert tab_keys(view) == [three]
    end
  end

  describe "saving" do
    test "Save keeps the tab and retitles it", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, key(ctx.one))
      new_name = "Renamed #{System.unique_integer([:positive])}"
      type_name(view, new_name)
      settle(view, ctx.tenant, key(ctx.one))

      view |> form("#p0-pipeline-editor-form") |> render_submit()

      assert_push_event(view, "notification", %{message: "Pipeline updated successfully"})
      assert stored(ctx, ctx.one).name == new_name
      assert tab_keys(view) == [key(ctx.one)]
      assert tab_title(view, key(ctx.one)) == "Edit · " <> new_name
      assert has_element?(view, "#p0-pipeline-editor-form")
    end

    test "a new pipeline saved and kept open becomes pipeline:<id> in place",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = key(ctx.one)
      two = key(ctx.two)
      open(view, one)
      open(view, two)
      select_tab(view, one)
      open(view, "pipeline:new")
      assert [^one, new_key, ^two] = tab_keys(view)

      name = "Brand new pipeline #{System.unique_integer([:positive])}"
      type_name(view, name)
      settle(view, ctx.tenant, new_key)

      view
      |> element("[id$='pipeline-add-step-implementation']")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      view
      |> form("#p0-pipeline-editor-form", %{
        "pipeline" => %{"host_pattern" => "brand.example.com"}
      })
      |> render_submit()

      assert_push_event(view, "notification", %{message: "Pipeline created successfully"})
      assert [^one, saved_key, ^two] = tab_keys(view)
      assert "pipeline:" <> id = saved_key
      refute saved_key == new_key
      assert selected_key(view) == saved_key
      assert tab_title(view, saved_key) == "Edit · " <> name
      assert Ash.get!(Pipeline, id, authorize?: false, tenant: ctx.tenant.id).name == name

      settle(view, ctx.tenant, saved_key)
      assert has_element?(view, "#workbench-item-pipeline-#{id} #p0-pipeline-editor-form")
      assert [_] = clients(ctx.tenant, saved_key)
    end
  end

  describe "the editing session" do
    test "is joined while the tab is drawn and left on a switch; the draft stays",
         %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = key(ctx.one)
      two = key(ctx.two)
      open(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = clients(ctx.tenant, one)

      type_name(view, "Draft across a switch")
      settle(view, ctx.tenant, one)

      # Switching away asks nothing.
      open(view, two)
      settle(view, ctx.tenant, one)
      assert tab_keys(view) == [one, two]
      refute has_element?(view, "#wb-pipeline-editor-close-warning")
      assert clients(ctx.tenant, one) == []
      assert [_] = clients(ctx.tenant, two)
      assert draft(ctx.tenant, one).dirty

      select_tab(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = clients(ctx.tenant, one)
      assert clients(ctx.tenant, two) == []
      assert has_element?(view, "#p0-pipeline_name[value='Draft across a switch']")
    end

    test "a new pipeline's draft stays across a switch", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      open(view, "pipeline:new")
      [key] = tab_keys(view)
      type_name(view, "New, kept")
      settle(view, ctx.tenant, key)

      open(view, key(ctx.one))
      settle(view, ctx.tenant, key)
      assert clients(ctx.tenant, key) == []

      select_tab(view, key)
      settle(view, ctx.tenant, key)
      assert [_] = clients(ctx.tenant, key)
      assert has_element?(view, "#p0-pipeline_name[value='New, kept']")
    end

    test "is left when the tab closes and when the Workbench minimises", %{conn: conn} = ctx do
      view = mount_workbench(conn)
      one = key(ctx.one)
      open(view, one)
      settle(view, ctx.tenant, one)
      assert [_] = clients(ctx.tenant, one)

      view |> element("#workbench-minimise") |> render_click()
      settle(view, ctx.tenant, one)
      assert clients(ctx.tenant, one) == []

      view |> element("#workbench-pill") |> render_click()
      settle(view, ctx.tenant, one)
      assert [_] = clients(ctx.tenant, one)

      view |> element("#workbench-close") |> render_click()
      settle(view, ctx.tenant, one)
      assert clients(ctx.tenant, one) == []
    end
  end

  describe "a Call step's Edit" do
    test "opens the called pipeline as a tab right after the caller, or selects it",
         %{conn: conn} = ctx do
      caller =
        create_pipeline(ctx.tenant, "Caller", %{
          before: [
            %{
              "id" => "call-one",
              "plugin" => "call",
              "settings" => %{"pipeline_id" => ctx.one.id}
            }
          ]
        })

      view = mount_workbench(conn)
      open(view, key(caller))
      open(view, key(ctx.two))
      select_tab(view, key(caller))

      link = "#p0-pipeline-step-before-0-pipeline-edit"
      assert has_element?(view, "#{link}[data-workbench-open='#{key(ctx.one)}']")

      # The click the hook catches, as it reaches the Workbench.
      [item] =
        view
        |> element(link)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("data-workbench-open")

      open(view, item)
      assert tab_keys(view) == [key(caller), key(ctx.one), key(ctx.two)]
      assert selected_key(view) == key(ctx.one)

      select_tab(view, key(caller))
      open(view, item)
      assert tab_keys(view) == [key(caller), key(ctx.one), key(ctx.two)]
      assert selected_key(view) == key(ctx.one)
    end
  end

  describe "a reload" do
    test "restores a saved pipeline's tab with its exchange and a new one's while its draft is there; drops one whose draft is gone",
         %{conn: conn} = ctx do
      previewed = exchange(ctx, "/previewed")
      first = mount_workbench(conn)
      open(first, key(ctx.one) <> "?exchange=#{previewed.id}")
      open(first, "pipeline:new")
      [_one, new_key] = tab_keys(first)
      type_name(first, "Survives a reload")
      settle(first, ctx.tenant, new_key)

      # What the hook keeps: the saved pipeline's tab with its exchange.
      kept = key(ctx.one) <> "?" <> URI.encode_query(%{"exchange" => previewed.id})
      assert_push_event(first, "workbench:persist", %{items: [%{key: ^kept}, %{key: ^new_key}]})

      gone = "pipeline:new:" <> Ecto.UUID.generate()

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})

      log =
        capture_log(fn ->
          render_hook(view, "init", %{
            "url" => "http://localhost/pipelines",
            "stored" => %{
              "items" => [
                %{
                  "key" => key(ctx.one) <> "?exchange=#{previewed.id}",
                  "tenant_id" => ctx.tenant.id
                },
                %{"key" => new_key, "tenant_id" => ctx.tenant.id},
                %{"key" => gone, "tenant_id" => ctx.tenant.id}
              ],
              "selected" => key(ctx.one),
              "minimised" => false
            }
          })
        end)

      assert log =~ ~s(Not restoring "#{gone}": its draft is gone)
      assert tab_keys(view) == [key(ctx.one), new_key]
      assert selected_key(view) == key(ctx.one)
      settle(view, ctx.tenant, key(ctx.one))
      assert has_element?(view, "#p0-pipeline-opened-exchange", String.slice(previewed.id, -8, 8))

      select_tab(view, new_key)
      settle(view, ctx.tenant, new_key)
      assert tab_title(view, new_key) == "New pipeline"
      assert has_element?(view, "#p0-pipeline_name[value='Survives a reload']")
    end
  end
end
