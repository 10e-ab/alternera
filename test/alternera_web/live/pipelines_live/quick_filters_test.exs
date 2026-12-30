defmodule AlterneraWeb.PipelinesLive.QuickFiltersTest do
  @moduledoc """
  The Pipelines list's quick filters in the sidebar: how many pipelines each
  leaves, in the tree and in the table, kept in the address.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    [on, off] =
      for {name, enabled} <- [{"on", true}, {"off", false}] do
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: "#{name}.example",
          enabled: enabled,
          before: []
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, on.id)),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), on: on, off: off}
  end

  defp count(view, kind, n),
    do: assert(has_element?(view, "#pipelines-quick-#{kind} .tabular-nums", ~r/^\s*#{n}\s*$/))

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render(view)
    view
  end

  defp pick(view, kind), do: view |> element("#pipelines-quick-#{kind}") |> render_click()

  test "the tree keeps the disabled ones, with the way to them open", ctx do
    view = open(ctx.conn, "/pipelines?pipelines_group_by=host")
    count(view, "all", 2)
    count(view, "disabled", 1)
    assert has_element?(view, "#pipelines-quick-failing[disabled]")

    pick(view, "disabled")
    assert assert_patch(view) =~ "pipelines_show=disabled"
    assert has_element?(view, "#pipeline-tree-pipeline-#{ctx.off.id}")
    refute has_element?(view, "#pipeline-tree-pipeline-#{ctx.on.id}")
    assert has_element?(view, ~s(#pipelines-quick-disabled[aria-pressed="true"]))

    pick(view, "all")
    refute assert_patch(view) =~ "pipelines_show"
  end

  test "the table reads the narrowed page, from the address too", ctx do
    view = open(ctx.conn, "/pipelines?pipelines_view=table")
    pick(view, "disabled")
    assert assert_patch(view) =~ "pipelines_show=disabled"

    for view <- [view, open(ctx.conn, "/pipelines?pipelines_view=table&pipelines_show=disabled")] do
      assert has_element?(view, "#pipelines-table [data-row-id='#{ctx.off.id}']")
      refute has_element?(view, "#pipelines-table [data-row-id='#{ctx.on.id}']")
      count(view, "all", 2)
    end
  end

  test "a filter that leaves nothing is taken off", ctx do
    for mode <- ["table", "labels"] do
      view = open(ctx.conn, "/pipelines?pipelines_view=#{mode}&pipelines_show=failing")
      assert has_element?(view, ~s(#pipelines-quick-all[aria-pressed="true"]))
    end
  end

  test "drafts are the pipelines with unsaved changes", ctx do
    {:ok, editor, _html} = live(ctx.conn, "/pipelines/#{ctx.on.id}/flow?pipeline_layout=parallel")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited"}})
    |> render_change()

    view = open(ctx.conn, "/pipelines?pipelines_view=table")
    count(view, "drafts", 1)
    pick(view, "drafts")
    assert has_element?(view, "#pipelines-table [data-row-id='#{ctx.on.id}']")
    refute has_element?(view, "#pipelines-table [data-row-id='#{ctx.off.id}']")
  end

  test "switching a pipeline on in the table lowers Disabled", ctx do
    view = open(ctx.conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_enabled", %{"pipeline_id" => ctx.off.id})
    count(view, "disabled", 0)
  end

  test "only the list of pipelines has them", ctx do
    view = open(ctx.conn, "/pipelines?pipelines_tab=stores")
    refute has_element?(view, "#pipelines-quick")
    assert has_element?(view, "#sidebar-list-fold", "Pipelines")
  end
end
