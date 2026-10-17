defmodule ReactiveProxyWeb.PipelinesLive.EditorSessionTest do
  @moduledoc """
  The pipeline editor as a client of its editing session (feature 055):
  the working copy is a draft that survives a reload, Update keeps the
  editor open, a save made elsewhere is announced and blocks Update until
  someone takes it or overwrites it, and the list marks a pipeline with
  unsaved edits.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and hear pipeline writes on the tenant's PubSub topic.
  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  require Ash.Query

  alias ReactiveProxy.Editing.Draft
  alias ReactiveProxy.Editing.Sessions
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.SystemActor

  @header %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Editor Session #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        name: "Ada",
        email: "editor_session_#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Session Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "session.example.com",
        on_receive: [@header]
      })
      |> Ash.create!(actor: user)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, pipeline: pipeline}
  end

  defp draft(tenant, pipeline) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: pipeline.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: tenant.id)
  end

  defp stored(tenant, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp versions(tenant, pipeline) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^pipeline.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp add_step(view, section \\ "on_receive") do
    view
    |> element("#pipeline-add-step-#{section}")
    |> render_change(%{"_target" => ["add_step", section], "add_step" => %{section => "rewrite"}})
  end

  defp type_name(view, name) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => name}})
    |> render_change()
  end

  # Waits until the session has handled what it was sent, so a message it
  # sent the page is ahead of the next render.
  defp settle(tenant, pipeline) do
    pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id))
    _ = :sys.get_state(pid)
    :ok
  end

  test "opening the editor starts a session and a clean draft", %{conn: conn} = ctx do
    {:ok, _view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")

    assert Sessions.lookup(Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id))
    assert %Draft{rev: 0, dirty: false} = draft(ctx.tenant, ctx.pipeline)
  end

  test "an edit is written to the draft and is there when the editor opens again",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    draft = draft(ctx.tenant, ctx.pipeline)
    assert draft.dirty
    assert [%{"type" => "insert_node", "by" => "Ada"}] = draft.log
    assert length(draft.document["on_receive"]) == 2

    {:ok, again, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    assert has_element?(again, "#pipeline-step-on_receive-1-id")
    assert has_element?(again, "#editing-draft-note")
    # Nothing was saved.
    assert length(stored(ctx.tenant, ctx.pipeline).on_receive) == 1
  end

  test "each kind of change becomes one operation", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")

    type_name(view, "Renamed together")
    view |> element("#pipeline-step-on_receive-0-enabled") |> render_click()

    types = Enum.map(draft(ctx.tenant, ctx.pipeline).log, & &1["type"])
    assert types == ["set_meta", "set_node"]
  end

  test "Update saves one version, keeps the editor open and leaves a clean draft",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    before = length(versions(ctx.tenant, ctx.pipeline))

    type_name(view, "Saved together")
    view |> form("#pipeline-editor-form") |> render_submit()

    assert stored(ctx.tenant, ctx.pipeline).name == "Saved together"
    assert length(versions(ctx.tenant, ctx.pipeline)) == before + 1
    assert has_element?(view, "#pipeline-editor-form")
    refute has_element?(view, "#editing-draft-note")
    refute draft(ctx.tenant, ctx.pipeline).dirty
  end

  test "Save and close saves and returns to the list", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    type_name(view, "Saved and closed")

    view
    |> form("#pipeline-editor-form")
    |> render_submit(%{"close" => "true"})

    assert_redirect(view)
    assert stored(ctx.tenant, ctx.pipeline).name == "Saved and closed"
  end

  test "a save made elsewhere is announced; Update is refused; Take theirs loads it",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    type_name(view, "Mine")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
    |> Ash.update!(actor: ctx.user)

    settle(ctx.tenant, ctx.pipeline)
    assert render(view) =~ "Saved outside this editor"
    assert has_element?(view, "#editing-diverged")

    view |> form("#pipeline-editor-form") |> render_submit()
    assert stored(ctx.tenant, ctx.pipeline).name == "Theirs"
    assert has_element?(view, "#editing-diverged")

    view |> element("#editing-take-theirs") |> render_click()
    refute has_element?(view, "#editing-diverged")
    assert view |> element("#pipeline_name") |> render() =~ "Theirs"
  end

  test "Overwrite saves the editor's version over the one saved elsewhere", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    type_name(view, "Mine")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
    |> Ash.update!(actor: ctx.user)

    settle(ctx.tenant, ctx.pipeline)
    view |> element("#editing-overwrite") |> render_click()

    assert stored(ctx.tenant, ctx.pipeline).name == "Mine"
    refute has_element?(view, "#editing-diverged")
  end

  test "the list marks a pipeline with unsaved edits, and Discard drops them",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    {:ok, table, _html} = live(conn, "/pipelines?pipelines_view=table")
    assert has_element?(table, "#pipeline-draft-#{ctx.pipeline.id}")

    {:ok, list, _html} = live(conn, "/pipelines")
    list |> element("button[data-tree-node='group']") |> render_click()
    assert has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")

    list |> element("#pipeline-tree-discard-draft-#{ctx.pipeline.id}") |> render_click()
    refute has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")
    refute draft(ctx.tenant, ctx.pipeline).dirty

    # The open editor follows: the step it added is gone.
    settle(ctx.tenant, ctx.pipeline)
    refute has_element?(view, "#pipeline-step-on_receive-1-id")
  end

  test "deleting the pipeline deletes its draft", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    Ash.destroy!(ctx.pipeline, actor: ctx.user)
    assert draft(ctx.tenant, ctx.pipeline) == nil
  end

  test "the editing registry and supervisor run in the application" do
    assert Process.whereis(ReactiveProxy.Editing.SessionRegistry)
    assert Process.whereis(ReactiveProxy.Editing.SessionSupervisor)
  end
end
