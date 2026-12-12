defmodule AlterneraWeb.PipelinesLive.DraftBadgeTest do
  @moduledoc """
  The pipelines list's draft badge (feature 055): a pipeline with unsaved
  edits is marked, and the badge's title names who left them and who is
  in the editor now (their live `Editing.Participant` rows).
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Draft Badge #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada", current_tenant_id: tenant.id})
    bob = create_user(%{name: "Bob", current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Badge Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "badge.example.com",
        before: []
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok,
     ada: log_in_user(conn, ada),
     bob: log_in_user(build_conn(), bob),
     pipeline: pipeline,
     key: key}
  end

  defp badge_title(view, id) do
    [_, title] = Regex.run(~r/title="([^"]*)"/, view |> element(id) |> render())
    title
  end

  test "the badge names who left the edits and who is editing now", ctx do
    {:ok, editor, _html} =
      live(ctx.ada, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited by Ada"}})
    |> render_change()

    {:ok, list, _html} = live(ctx.bob, "/pipelines?pipelines_view=table")

    assert badge_title(list, "#pipeline-draft-#{ctx.pipeline.id}") ==
             "Unsaved changes by Ada; Ada editing"
  end

  test "once nobody is in the editor the badge names who left the edits only", ctx do
    {:ok, editor, _html} =
      live(ctx.ada, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited by Ada"}})
    |> render_change()

    # Ada's page goes away (a closed browser tab), and with it her participant.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(editor.pid)
    Process.exit(editor.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
    _ = :sys.get_state(Sessions.lookup(ctx.key))

    {:ok, list, _html} = live(ctx.bob, "/pipelines?pipelines_view=table")
    assert badge_title(list, "#pipeline-draft-#{ctx.pipeline.id}") == "Unsaved changes by Ada"
  end

  # Not data-confirm: a browser that suppresses dialogs answers
  # window.confirm with false and cancels the click. The first click and
  # No are client-side (JS.hide/JS.show), so only their markup is checked.
  defp assert_asks_in_place(view, first) do
    assert has_element?(view, first)
    refute has_element?(view, "#{first}[data-confirm]")
    refute view |> element(first) |> render() =~ "discard_draft"
    assert has_element?(view, "#{first}-ask.hidden", "Discard?")
    assert has_element?(view, "#{first}-ask #{first}-confirm[phx-click='discard_draft']")
    assert has_element?(view, "#{first}-ask #{first}-cancel", "No")
  end

  defp edit_name(ctx) do
    {:ok, editor, _html} =
      live(ctx.ada, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited by Ada"}})
    |> render_change()

    _ = :sys.get_state(Sessions.lookup(ctx.key))
    editor
  end

  test "the table's Discard asks in the row; Yes drops the draft", ctx do
    edit_name(ctx)
    {:ok, list, _html} = live(ctx.bob, "/pipelines?pipelines_view=table")
    first = "#pipeline-discard-draft-#{ctx.pipeline.id}"
    assert_asks_in_place(list, first)

    list |> element("#{first}-confirm") |> render_click()
    refute has_element?(list, "#pipeline-draft-#{ctx.pipeline.id}")
    refute has_element?(list, first)
  end

  test "the tree's Discard asks in the leaf; Yes drops the draft", ctx do
    edit_name(ctx)
    {:ok, list, _html} = live(ctx.bob, "/pipelines")
    list |> element("button[data-tree-node='group']") |> render_click()
    first = "#pipeline-tree-discard-draft-#{ctx.pipeline.id}"
    assert_asks_in_place(list, first)

    list |> element("#{first}-confirm") |> render_click()
    refute has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")
    refute has_element?(list, first)
  end
end
