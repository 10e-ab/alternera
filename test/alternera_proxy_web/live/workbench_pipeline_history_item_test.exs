defmodule AlterneraProxyWeb.WorkbenchPipelineHistoryItemTest do
  @moduledoc """
  A pipeline's version history as a Workbench tab
  (`Workbench.PipelineHistoryItem`): the editor's History button opens it,
  the tab lists the versions and restores one, and answers the restore
  itself.

  As in `workbench_viewer_items_test.exs`, the hook's events are pushed
  with `render_hook/3`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "wb-history-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "History #{System.unique_integer([:positive])}",
          host_pattern: "history-#{tenant.id}.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline}
  end

  test "the editor's History button opens the tab when the Workbench is up", %{
    conn: conn,
    pipeline: pipeline
  } do
    # The Workbench is off in tests: the page draws the editor, and the
    # button carries the key the Workbench hook would open.
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/edit")

    assert has_element?(
             view,
             ~s(#pipeline-editor-history[data-workbench-open="pipeline-history:#{pipeline.id}"]),
             "History"
           )
  end

  describe "the tab" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    defp mount_workbench(conn) do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      view
    end

    test "lists the versions and restores one", %{
      conn: conn,
      user: user,
      tenant: tenant,
      pipeline: pipeline
    } do
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 70}, tenant: tenant.id, actor: user)
      |> Ash.update!(tenant: tenant.id)

      [create | _] =
        Pipeline.Version
        |> Ash.Query.filter(version_source_id == ^pipeline.id and version_action_type == :create)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      key = "pipeline-history:#{pipeline.id}"
      view = mount_workbench(conn)
      render_hook(view, "open", %{"item" => key})

      assert has_element?(view, "#workbench-tab-0-select", "History · #{pipeline.name}")
      item = "#" <> Workbench.item_dom_id(key)
      assert has_element?(view, "#{item} #wb-pipeline-history-#{pipeline.id}")
      assert has_element?(view, "#workbench-pipeline-history-edit", "Open in editor")

      view
      |> element("button[phx-click='toggle_expand'][phx-value-version-id='#{create.id}']")
      |> render_click()

      view
      |> element("button[phx-click='restore_version'][phx-value-version-id='#{create.id}']")
      |> render_click()

      assert Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).priority == 50
      # The tab answered its own restore and stays open.
      assert has_element?(view, "#workbench-tab-0-select", "History · #{pipeline.name}")
    end
  end
end
