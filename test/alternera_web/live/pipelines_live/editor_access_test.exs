defmodule AlterneraWeb.PipelinesLive.EditorAccessTest do
  @moduledoc """
  A pipeline's access block in the editors (`Editor.AccessFields`): the
  Details column's Access section, which posts with the editor's form, and
  the flow's pipeline settings, where each change is a `set_meta`. With
  release control on, a block saved but not live says what callers meet. A
  save that does not touch the block keeps it, and the pipelines list marks a
  pipeline that has one.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "access-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    ada = create_client(tenant, %{display_name: "Ada", groups: ["partners"]})
    bo = create_client(tenant, %{display_name: "Bo"})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, ada: ada, bo: bo}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Access #{System.unique_integer([:positive])}",
            host_pattern: "access-#{System.unique_integer([:positive])}.example.com",
            priority: 50,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          attrs
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    pipeline
  end

  defp stored(pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: pipeline.tenant_id, authorize?: false)

  defp save(view, pipeline, extra) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" =>
        Map.merge(
          %{"name" => pipeline.name, "host_pattern" => pipeline.host_pattern, "priority" => "50"},
          extra
        )
    })
    |> render_submit()
  end

  defp open_flow(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  defp draft_document(pipeline) do
    pipeline.tenant_id
    |> Sessions.key(:pipeline, pipeline.id)
    |> Sessions.lookup()
    |> Session.snapshot()
    |> Map.fetch!(:document)
  end

  describe "the editor's Details column" do
    test "shows the block as chips, with the others to add", %{
      conn: conn,
      tenant: tenant,
      ada: ada,
      bo: bo
    } do
      pipeline = create_pipeline(tenant, %{access_groups: ["ops"], access_clients: [bo.id]})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-access h3", "Access")
      assert has_element?(view, "#pipeline-access-help", "Empty: anyone may run this pipeline.")

      # Chosen: checked checkboxes drawn as chips.
      assert has_element?(view, "#pipeline-access-groups-chosen input[value='ops'][checked]")

      assert has_element?(
               view,
               "#pipeline-access-clients-chosen input[value='#{bo.id}'][checked]"
             )

      # To add: the groups the clients are in, and the other clients.
      assert has_element?(view, "#pipeline-access-groups-picker input[value='partners']")
      assert has_element?(view, "#pipeline-access-clients-picker input[value='#{ada.id}']")
      refute has_element?(view, "#pipeline-access-clients-picker input[value='#{bo.id}']")

      # No client is in ops: the chip and a line say so.
      assert has_element?(view, "#pipeline-access-groups-chip-0.alternera-pill-amber")
      assert has_element?(view, "#pipeline-access-groups-warning-0", "No active client is in ops")

      # Who can run it: Bo, named; ops lets nobody in.
      assert has_element?(view, "#pipeline-access-summary-block-0", "Its own block lets in")

      assert has_element?(
               view,
               "#pipeline-access-summary-count",
               "1 of the tenant's 2 active clients"
             )
    end

    test "a block with no client in it warns that everyone is refused", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{access_groups: ["partnrs"]})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-access-summary-nobody", "No active client")
    end

    test "an open pipeline says anyone may run it", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-access-summary-anyone", "anyone")
    end

    test "a block picked and added is saved", %{conn: conn, tenant: tenant, ada: ada, bo: bo} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      # A group added by name (the picker's Enter) posts like a tick.
      view
      |> element("#pipeline-editor-form")
      |> render_change(%{"pipeline" => %{"access_groups" => ["", " Partners", "ops", ""]}})

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{"pipeline" => %{"access_clients" => ["", bo.id, ada.id]}})

      assert has_element?(view, "#pipeline-access-groups-chosen input[value='partners'][checked]")
      assert has_element?(view, "#pipeline-access-groups-chosen input[value='ops'][checked]")

      # The draft's changes list the block, its values lists.
      _ = render(view)
      assert has_element?(view, "#editing-draft-changes", "Access groups")
      assert has_element?(view, "#editing-draft-changes", "Access clients")

      save(view, pipeline, %{
        "access_groups" => ["partners", "ops"],
        "access_clients" => [bo.id, ada.id]
      })

      stored = stored(pipeline)
      assert stored.access_groups == ["partners", "ops"]
      assert Enum.sort(stored.access_clients) == Enum.sort([ada.id, bo.id])
    end

    test "a group name in another form is shown and not saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{"pipeline" => %{"access_groups" => ["ok", "bad name"]}})

      assert has_element?(view, "#pipeline-access-error", "\"bad name\"")

      # The draft's save check refuses it too; the Access block already says
      # so, so the box above the steps does not repeat it.
      assert_eventually(fn ->
        assert has_element?(view, "#pipeline-access-error", "a group name is lower-case")
        refute has_element?(view, "#editing-session-errors")
        refute render(view) =~ "must match the pattern"
      end)
    end

    test "a refused group name is shown to a co-editor and on reopening the draft", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      path = ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel"
      {:ok, view, _html} = live(conn, path)
      {:ok, other, _html} = live(conn, path)

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{"pipeline" => %{"access_groups" => ["ok", "bad name"]}})

      # The other's form is rebuilt from the draft and has not checked the
      # groups itself: the Access block says what the draft's check found,
      # once, and the box above the steps leaves it to the block.
      assert_eventually(fn ->
        assert has_element?(other, "#pipeline-access-error", "\"bad name\": a group name")
        refute has_element?(other, "#editing-session-errors")
      end)

      {:ok, reopened, _html} = live(conn, path)

      assert_eventually(fn ->
        assert has_element?(reopened, "#pipeline-access-error", "\"bad name\": a group name")
        refute has_element?(reopened, "#editing-session-errors")
      end)
    end

    test "the block survives a save that changes something else", %{
      conn: conn,
      tenant: tenant,
      bo: bo
    } do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_clients: [bo.id]})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
      save(view, pipeline, %{"name" => "Renamed with a block"})

      stored = stored(pipeline)
      assert stored.name == "Renamed with a block"
      assert stored.access_groups == ["partners"]
      assert stored.access_clients == [bo.id]
    end

    test "a save whose form does not post the block keeps it", %{
      conn: conn,
      tenant: tenant,
      bo: bo
    } do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_clients: [bo.id]})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

      stored = stored(pipeline)
      assert stored.access_groups == ["partners"]
      assert stored.access_clients == [bo.id]
    end
  end

  describe "the flow's pipeline settings" do
    test "a change to the block goes into the draft and is saved", %{
      conn: conn,
      tenant: tenant,
      ada: ada
    } do
      pipeline = create_pipeline(tenant)
      view = open_flow(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-pipeline-access h3", "Access")

      view
      |> element("#pipeline-flow-pipeline-access-form")
      |> render_change(%{
        "_target" => ["pipeline", "access_groups"],
        "pipeline" => %{"access_groups" => ["", "Partners", "ops"]}
      })

      view
      |> element("#pipeline-flow-pipeline-access-form")
      |> render_change(%{
        "_target" => ["pipeline", "access_clients"],
        "pipeline" => %{"access_clients" => ["", ada.id]}
      })

      assert draft_document(pipeline)["access_groups"] == ["partners", "ops"]
      assert draft_document(pipeline)["access_clients"] == [ada.id]

      view |> element("#pipeline-flow-edit-save") |> render_click()

      stored = stored(pipeline)
      assert stored.access_groups == ["partners", "ops"]
      assert stored.access_clients == [ada.id]
    end
  end

  test "the pipelines list marks a pipeline with a block", %{conn: conn, tenant: tenant, bo: bo} do
    # One host: the list's tree groups by it.
    host = "list-#{System.unique_integer([:positive])}.example.com"
    open = create_pipeline(tenant, %{host_pattern: host})

    closed =
      create_pipeline(tenant, %{
        host_pattern: host,
        access_groups: ["partners"],
        access_clients: [bo.id]
      })

    title = "[title*='groups partners'][title*='1 client']"

    {:ok, view, _html} = live(conn, ~p"/pipelines")
    view |> element("button[data-tree-node='group']") |> render_click()
    assert has_element?(view, "#pipeline-tree-access-#{closed.id}#{title}")
    refute has_element?(view, "#pipeline-tree-access-#{open.id}")

    {:ok, view, _html} = live(conn, ~p"/pipelines?pipelines_view=table")
    assert has_element?(view, "#pipeline-access-#{closed.id}#{title}")
    refute has_element?(view, "#pipeline-access-#{open.id}")
  end

  describe "a block saved but not released" do
    setup %{tenant: tenant} do
      pipeline = create_pipeline(tenant)
      user = create_user(%{current_tenant_id: tenant.id, role: :tenant_admin})
      {:ok, _tenant} = Releases.turn_on(tenant, user)
      {:ok, pipeline: pipeline}
    end

    test "the flow says the active release still lets in anyone", %{
      conn: conn,
      pipeline: pipeline
    } do
      pipeline
      |> Ash.Changeset.for_update(:update, %{access_groups: ["partners"]},
        authorize?: false,
        tenant: pipeline.tenant_id
      )
      |> Ash.update!(tenant: pipeline.tenant_id)

      view = open_flow(conn, pipeline)

      assert has_element?(
               view,
               "#pipeline-flow-pipeline-access-live",
               "The active release runs revision 1, which lets in anyone."
             )
    end

    test "nothing is said while the saved block is the live one", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open_flow(conn, pipeline)
      assert has_element?(view, "#pipeline-flow-pipeline-access")
      refute has_element?(view, "#pipeline-flow-pipeline-access-live")
    end
  end
end
