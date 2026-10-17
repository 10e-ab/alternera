defmodule ReactiveProxyWeb.PipelinesLive.DraftBadgeTest do
  @moduledoc """
  The pipelines list's draft badge (feature 055): a pipeline with unsaved
  edits is marked, and the badge's title names who left them and who is
  in the editor now (their live `Editing.Client` rows).
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry.
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Editing.Sessions
  alias ReactiveProxy.Pipelines.Pipeline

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
        on_receive: []
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(ReactiveProxy.Editing.SessionSupervisor, pid)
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
    {:ok, editor, _html} = live(ctx.ada, "/pipelines/#{ctx.pipeline.id}/edit")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited by Ada"}})
    |> render_change()

    {:ok, list, _html} = live(ctx.bob, "/pipelines?pipelines_view=table")

    assert badge_title(list, "#pipeline-draft-#{ctx.pipeline.id}") ==
             "Unsaved changes by Ada; Ada editing"
  end

  test "once nobody is in the editor the badge names who left the edits only", ctx do
    {:ok, editor, _html} = live(ctx.ada, "/pipelines/#{ctx.pipeline.id}/edit")

    editor
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Edited by Ada"}})
    |> render_change()

    ref = Process.monitor(editor.pid)
    render_click(editor, "close_editor")
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 2_000
    _ = :sys.get_state(Sessions.lookup(ctx.key))

    {:ok, list, _html} = live(ctx.bob, "/pipelines?pipelines_view=table")
    assert badge_title(list, "#pipeline-draft-#{ctx.pipeline.id}") == "Unsaved changes by Ada"
  end
end
