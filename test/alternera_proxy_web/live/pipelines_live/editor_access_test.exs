defmodule AlterneraProxyWeb.PipelinesLive.EditorAccessTest do
  @moduledoc """
  A pipeline's access block in the editors (`Editor.AccessFields`): the
  Details column's Access section, which posts with the editor's form, and
  the flow's pipeline settings, where each change is a `set_meta`. Setting a
  block needs the `client_auth` licence; without it the fields are disabled
  under a notice and only Clear access changes the block. With release
  control on, a block saved but not live says what callers meet. A save that does
  not touch the block keeps it, and the pipelines list marks a pipeline that
  has one.

  async: false — an editing session runs, registered by its pipeline's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "access-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    ada = create_proxy_user(tenant, %{display_name: "Ada", groups: ["partners"]})
    bo = create_proxy_user(tenant, %{display_name: "Bo"})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, ada: ada, bo: bo}
  end

  # Scoped to this test process and the LiveView it spawns.
  defp licence(on?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, on?))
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
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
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
    test "shows the block's fields and the tenant's proxy users", %{
      conn: conn,
      tenant: tenant,
      ada: ada,
      bo: bo
    } do
      pipeline = create_pipeline(tenant, %{access_groups: ["ops"], access_proxy_users: [bo.id]})
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-access h3", "Access")
      assert has_element?(view, "#pipeline-access-help", "Empty: anyone may run this pipeline.")
      assert has_element?(view, "#pipeline_access_groups[value='ops']:not([disabled])")
      assert has_element?(view, "#pipeline-access-known-groups", "partners")
      assert has_element?(view, "#pipeline-access-user-#{ada.id}:not([checked])")
      assert has_element?(view, "#pipeline-access-user-#{bo.id}[checked]")
      refute has_element?(view, "#pipeline-access-unlicensed")
      refute has_element?(view, "#pipeline-access-clear")
    end

    test "a block typed and ticked is saved", %{conn: conn, tenant: tenant, ada: ada, bo: bo} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"access_groups" => " Partners, ops,,"}})
      |> render_change()

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"access_proxy_users" => [bo.id, ada.id]}
      })
      |> render_change()

      assert has_element?(view, "#pipeline_access_groups[value='partners, ops']")

      # The draft's changes list the block, its values lists.
      _ = render(view)
      assert has_element?(view, "#editing-draft-changes", "Access groups")
      assert has_element?(view, "#editing-draft-changes", "Access proxy users")

      save(view, pipeline, %{
        "access_groups" => "partners, ops",
        "access_proxy_users" => [bo.id, ada.id]
      })

      stored = stored(pipeline)
      assert stored.access_groups == ["partners", "ops"]
      assert Enum.sort(stored.access_proxy_users) == Enum.sort([ada.id, bo.id])
    end

    test "a group name in another form is shown and not saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"access_groups" => "ok, bad name"}})
      |> render_change()

      assert has_element?(view, "#pipeline-access-error", "\"bad name\"")
    end

    test "the block survives a save that changes something else", %{
      conn: conn,
      tenant: tenant,
      bo: bo
    } do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_proxy_users: [bo.id]})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
      save(view, pipeline, %{"name" => "Renamed with a block"})

      stored = stored(pipeline)
      assert stored.name == "Renamed with a block"
      assert stored.access_groups == ["partners"]
      assert stored.access_proxy_users == [bo.id]
    end

    test "a save whose form does not post the block keeps it", %{
      conn: conn,
      tenant: tenant,
      bo: bo
    } do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_proxy_users: [bo.id]})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

      stored = stored(pipeline)
      assert stored.access_groups == ["partners"]
      assert stored.access_proxy_users == [bo.id]
    end
  end

  describe "without the client_auth licence" do
    setup %{tenant: tenant, bo: bo} do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_proxy_users: [bo.id]})

      licence(false)
      {:ok, pipeline: pipeline}
    end

    test "the fields are disabled under a notice", %{conn: conn, pipeline: pipeline, bo: bo} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-access-unlicensed", "client auth licence")
      assert has_element?(view, "#pipeline_access_groups[disabled][value='partners']")
      assert has_element?(view, "#pipeline-access-user-#{bo.id}[disabled][checked]")
      assert has_element?(view, "#pipeline-access-clear")
    end

    test "an unrelated save keeps the block", %{conn: conn, pipeline: pipeline, bo: bo} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      # What the browser posts: the hidden copies of the disabled fields.
      save(view, pipeline, %{
        "name" => "Renamed unlicensed",
        "access_groups" => "partners",
        "access_proxy_users" => ["", bo.id]
      })

      stored = stored(pipeline)
      assert stored.name == "Renamed unlicensed"
      assert stored.access_groups == ["partners"]
      assert stored.access_proxy_users == [bo.id]
    end

    test "Clear access empties the block, and Save stores it", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-access-clear") |> render_click()

      assert has_element?(view, "#pipeline_access_groups[value='']")
      refute has_element?(view, "#pipeline-access-clear")

      save(view, pipeline, %{"access_groups" => "", "access_proxy_users" => [""]})

      stored = stored(pipeline)
      assert stored.access_groups == []
      assert stored.access_proxy_users == []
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
        "pipeline" => %{"access_groups" => "Partners, ops"}
      })

      view
      |> element("#pipeline-flow-pipeline-access-form")
      |> render_change(%{
        "_target" => ["pipeline", "access_proxy_users"],
        "pipeline" => %{"access_proxy_users" => ["", ada.id]}
      })

      assert draft_document(pipeline)["access_groups"] == ["partners", "ops"]
      assert draft_document(pipeline)["access_proxy_users"] == [ada.id]

      view |> element("#pipeline-flow-edit-save") |> render_click()

      stored = stored(pipeline)
      assert stored.access_groups == ["partners", "ops"]
      assert stored.access_proxy_users == [ada.id]
    end

    test "without the licence the block can be cleared, not set", %{
      conn: conn,
      tenant: tenant,
      bo: bo
    } do
      pipeline =
        create_pipeline(tenant, %{access_groups: ["partners"], access_proxy_users: [bo.id]})

      licence(false)
      view = open_flow(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-pipeline-access-unlicensed")
      assert has_element?(view, "#pipeline-flow-pipeline_access_groups[disabled]")

      view
      |> element("#pipeline-flow-pipeline-access-form")
      |> render_change(%{
        "_target" => ["pipeline", "access_groups"],
        "pipeline" => %{"access_groups" => "ops"}
      })

      assert draft_document(pipeline)["access_groups"] == ["partners"]

      view |> element("#pipeline-flow-pipeline-access-clear") |> render_click()
      assert draft_document(pipeline)["access_groups"] == []
      assert draft_document(pipeline)["access_proxy_users"] == []

      view |> element("#pipeline-flow-edit-save") |> render_click()

      stored = stored(pipeline)
      assert stored.access_groups == []
      assert stored.access_proxy_users == []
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
        access_proxy_users: [bo.id]
      })

    title = "[title*='groups partners'][title*='1 proxy user']"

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
      licence(true)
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
