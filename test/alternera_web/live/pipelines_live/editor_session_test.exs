defmodule AlterneraWeb.PipelinesLive.EditorSessionTest do
  @moduledoc """
  The pipeline editor as a participant of its editing session (feature 055):
  the working copy is a draft that survives a reload, Update keeps the
  editor open, a save made elsewhere is announced and blocks Update until
  someone takes it or overwrites it, and the list marks a pipeline with
  unsaved edits.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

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
        before: [@header]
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

  defp add_step(view, section \\ "before") do
    view
    |> element("#pipeline-add-step-#{section}")
    |> render_change(%{"_target" => ["add_step", section], "add_step" => %{section => "rewrite"}})
  end

  # With the `_target` a browser sends: without one the editor takes every
  # posted field (`EditingPostedFields.take/3`), and this participant's form may
  # still hold a value another participant has just changed.
  defp type_name(view, name) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => name}})
    |> render_change(%{"_target" => ["pipeline", "name"]})
  end

  # Waits until the session has handled what it was sent, so a message it
  # sent the page is ahead of the next render.
  # Renders until `selector` shows (up to ten seconds): a session's message
  # reaches the view, and through `send_update` its component, after the
  # call that caused it returns.
  defp await_element(view, selector, text \\ nil, tries \\ 500) do
    _ = render(view)

    cond do
      if(text, do: has_element?(view, selector, text), else: has_element?(view, selector)) ->
        :ok

      tries == 0 ->
        flunk("#{selector} did not show")

      true ->
        Process.sleep(20)
        await_element(view, selector, text, tries - 1)
    end
  end

  defp settle(tenant, pipeline) do
    pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id))
    _ = :sys.get_state(pid)
    :ok
  end

  test "opening the editor starts a session and a clean draft", %{conn: conn} = ctx do
    {:ok, _view, _html} =
      live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    assert Sessions.lookup(Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id))
    assert %Draft{rev: 0, dirty: false} = draft(ctx.tenant, ctx.pipeline)
  end

  test "an edit is written to the draft and is there when the editor opens again",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    draft = draft(ctx.tenant, ctx.pipeline)
    assert draft.dirty
    assert [%{"type" => "insert_node", "by" => "Ada"}] = draft.log
    assert length(draft.document["before"]) == 2

    {:ok, again, _html} =
      live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(again, "#pipeline-step-before-1-id")
    # Inside one stable element with its placeholder: as siblings of the
    # columns, their swap made morphdom move the columns, which lost their
    # scroll position.
    assert has_element?(again, "#editing-draft-line > #editing-draft-note")
    # Nothing was saved.
    assert length(stored(ctx.tenant, ctx.pipeline).before) == 1
  end

  test "each kind of change becomes one operation", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

    type_name(view, "Renamed together")
    view |> element("#pipeline-step-before-0-enabled") |> render_click()

    types = Enum.map(draft(ctx.tenant, ctx.pipeline).log, & &1["type"])
    assert types == ["set_meta", "set_node"]
  end

  test "Update saves one version, keeps the editor open and leaves a clean draft",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    before = length(versions(ctx.tenant, ctx.pipeline))

    type_name(view, "Saved together")
    view |> form("#pipeline-editor-form") |> render_submit()

    assert stored(ctx.tenant, ctx.pipeline).name == "Saved together"
    assert length(versions(ctx.tenant, ctx.pipeline)) == before + 1
    assert has_element?(view, "#pipeline-editor-form")
    refute has_element?(view, "#editing-draft-note")
    refute draft(ctx.tenant, ctx.pipeline).dirty
  end

  test "a save made elsewhere is announced; Update is refused; Take theirs loads it",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    type_name(view, "Mine")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
    |> Ash.update!(actor: ctx.user)

    settle(ctx.tenant, ctx.pipeline)
    await_element(view, "#editing-diverged")
    assert render(view) =~ "Saved outside this editor"
    assert has_element?(view, "#editing-diverged")

    view |> form("#pipeline-editor-form") |> render_submit()
    assert stored(ctx.tenant, ctx.pipeline).name == "Theirs"
    assert has_element?(view, "#editing-diverged")

    view |> element("#editing-take-theirs") |> render_click()
    view |> element("#editing-take-theirs-confirm") |> render_click()
    refute has_element?(view, "#editing-diverged")
    assert view |> element("#pipeline_name") |> render() =~ "Theirs"
  end

  test "Overwrite saves the editor's version over the one saved elsewhere", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    type_name(view, "Mine")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
    |> Ash.update!(actor: ctx.user)

    settle(ctx.tenant, ctx.pipeline)
    await_element(view, "#editing-overwrite")
    view |> element("#editing-overwrite") |> render_click()
    view |> element("#editing-overwrite-confirm") |> render_click()

    assert stored(ctx.tenant, ctx.pipeline).name == "Mine"
    refute has_element?(view, "#editing-diverged")
  end

  # In-page, not data-confirm: a browser that suppresses dialogs answers
  # window.confirm with false and would cancel every click.
  test "Take theirs and Overwrite ask in the callout first; Cancel takes the question back",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    type_name(view, "Mine")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
    |> Ash.update!(actor: ctx.user)

    settle(ctx.tenant, ctx.pipeline)
    await_element(view, "#editing-take-theirs")
    refute has_element?(view, "#editing-take-theirs[data-confirm]")
    refute has_element?(view, "#editing-overwrite[data-confirm]")

    view |> element("#editing-take-theirs") |> render_click()
    assert has_element?(view, "#editing-resolve-confirm", "will be lost")
    assert has_element?(view, "#editing-take-theirs-confirm")
    refute has_element?(view, "#editing-take-theirs")
    assert has_element?(view, "#editing-diverged")
    assert view |> element("#pipeline_name") |> render() =~ "Mine"

    view |> element("#editing-resolve-cancel") |> render_click()
    refute has_element?(view, "#editing-resolve-confirm")
    assert has_element?(view, "#editing-take-theirs")
    assert has_element?(view, "#editing-diverged")

    view |> element("#editing-overwrite") |> render_click()
    assert has_element?(view, "#editing-resolve-confirm", "theirs stays in History")
    refute has_element?(view, "#editing-take-theirs-confirm")
    assert stored(ctx.tenant, ctx.pipeline).name == "Theirs"

    view |> element("#editing-resolve-cancel") |> render_click()
    view |> element("#editing-take-theirs") |> render_click()
    view |> element("#editing-take-theirs-confirm") |> render_click()
    refute has_element?(view, "#editing-diverged")
    refute has_element?(view, "#editing-resolve-confirm")
    assert view |> element("#pipeline_name") |> render() =~ "Theirs"
  end

  test "Discard draft asks on the note's line first; Yes puts the draft back on the stored pipeline",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "#editing-discard")
    type_name(view, "Mine")
    settle(ctx.tenant, ctx.pipeline)
    await_element(view, "#editing-discard")
    refute has_element?(view, "#editing-discard[data-confirm]")

    view |> element("#editing-discard") |> render_click()

    assert has_element?(
             view,
             "#editing-draft-note #editing-discard-question",
             "lost for everyone"
           )

    assert has_element?(view, "#editing-discard-confirm")
    refute has_element?(view, "#editing-discard")
    assert draft(ctx.tenant, ctx.pipeline).dirty

    view |> element("#editing-discard-cancel") |> render_click()
    refute has_element?(view, "#editing-discard-question")
    assert has_element?(view, "#editing-discard")
    assert draft(ctx.tenant, ctx.pipeline).dirty

    view |> element("#editing-discard") |> render_click()
    view |> element("#editing-discard-confirm") |> render_click()
    settle(ctx.tenant, ctx.pipeline)

    refute draft(ctx.tenant, ctx.pipeline).dirty
    refute has_element?(view, "#editing-draft-note")
    assert has_element?(view, "#editing-draft-line > #editing-draft-note-space")
    assert view |> element("#pipeline_name") |> render() =~ ctx.pipeline.name
    assert stored(ctx.tenant, ctx.pipeline).name == ctx.pipeline.name
  end

  test "Discard draft on a new pipeline deletes its draft and closes the editor",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")
    type_name(view, "Never saved")
    assert has_element?(view, "#editing-discard")

    view |> element("#editing-discard") |> render_click()
    view |> element("#editing-discard-confirm") |> render_click()

    assert_redirect(view, "/pipelines")

    refute ctx.tenant.id
           |> Sessions.drafts(:pipeline)
           |> Map.keys()
           |> Enum.any?(&String.starts_with?(to_string(&1), "new:"))
  end

  test "the list marks a pipeline with unsaved edits, and Discard drops them",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)
    assert has_element?(view, "#pipeline-step-before-1-id")

    {:ok, table, _html} = live(conn, "/pipelines?pipelines_view=table")
    assert has_element?(table, "#pipeline-draft-#{ctx.pipeline.id}")

    {:ok, list, _html} = live(conn, "/pipelines")
    list |> element("button[data-tree-node='group']") |> render_click()
    assert has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")

    list |> element("#pipeline-tree-discard-draft-#{ctx.pipeline.id}-confirm") |> render_click()
    refute has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")
    refute draft(ctx.tenant, ctx.pipeline).dirty

    # The open editor follows: the step it added is gone. The session's
    # word reaches the editor after `settle/2` on a loaded machine.
    settle(ctx.tenant, ctx.pipeline)

    assert_eventually(
      fn -> refute has_element?(view, "#pipeline-step-before-1-id") end,
      timeout: 10_000
    )
  end

  test "deleting the pipeline deletes its draft", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view)

    Ash.destroy!(ctx.pipeline, actor: ctx.user)
    assert draft(ctx.tenant, ctx.pipeline) == nil
  end

  # Sessions are `:temporary` (`Editing.SessionSupervisor`): the editor and
  # the flow beside it hear of the crash (`Editing.SessionWatch`) and join
  # the draft again, a fresh session, without the user doing anything.
  test "a session that crashes is joined again at once, and editing goes on",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")
    key = Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id)
    old = Sessions.lookup(key)
    assert [_editor | _] = Session.snapshot(old).participants

    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, :killed}

    assert_eventually(fn ->
      _ = render(view)
      fresh = Sessions.lookup(key)
      assert is_pid(fresh) and fresh != old
      assert [_editor | _] = Session.snapshot(fresh).participants
    end)

    type_name(view, "Renamed after the crash")
    settle(ctx.tenant, ctx.pipeline)
    assert draft(ctx.tenant, ctx.pipeline).document["name"] == "Renamed after the crash"
  end

  test "the editing registry and supervisor run in the application" do
    assert Process.whereis(Alternera.Editing.SessionRegistry)
    assert Process.whereis(Alternera.Editing.SessionSupervisor)
  end
end
