defmodule AlterneraProxyWeb.PipelinesLive.EditorSessionTest do
  @moduledoc """
  The pipeline editor as a client of its editing session (feature 055):
  the working copy is a draft that survives a reload, Update keeps the
  editor open, a save made elsewhere is announced and blocks Update until
  someone takes it or overwrites it, and the list marks a pipeline with
  unsaved edits.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and hear pipeline writes on the tenant's PubSub topic.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor
  alias AlterneraProxyWeb.PipelinesLive.Index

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
  # posted field (`EditingPostedFields.take/3`), and this client's form may
  # still hold a value another client has just changed.
  defp type_name(view, name) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => name}})
    |> render_change(%{"_target" => ["pipeline", "name"]})
  end

  # Waits until the session has handled what it was sent, so a message it
  # sent the page is ahead of the next render.
  # Renders until `selector` shows (up to two seconds): a session's message
  # reaches the view, and through `send_update` its component, after the
  # call that caused it returns.
  defp await_element(view, selector, text \\ nil, tries \\ 100) do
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
    assert length(draft.document["before"]) == 2

    {:ok, again, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    assert has_element?(again, "#pipeline-step-before-1-id")
    # Inside one stable element with its placeholder: as siblings of the
    # columns, their swap made morphdom move the columns, which lost their
    # scroll position.
    assert has_element?(again, "#editing-draft-line > #editing-draft-note")
    # Nothing was saved.
    assert length(stored(ctx.tenant, ctx.pipeline).before) == 1
  end

  test "each kind of change becomes one operation", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")

    type_name(view, "Renamed together")
    view |> element("#pipeline-step-before-0-enabled") |> render_click()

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

    assert_patch(view)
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
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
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
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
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

  describe "Close" do
    test "with no unsaved changes closes at once", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      assert has_element?(view, "#pipeline-editor-save", "Save")
      refute has_element?(view, "#pipeline-editor-save-close")

      view |> element("#pipeline-editor-cancel", "Close") |> render_click()
      assert_patch(view)
    end

    # In the page, not data-confirm: a browser that suppresses dialogs
    # answers window.confirm with false at once.
    test "with unsaved changes asks; Keep editing stays; Close and keep the draft keeps it",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Kept in the draft")
      settle(ctx.tenant, ctx.pipeline)

      view |> element("#pipeline-editor-cancel") |> render_click()
      assert has_element?(view, "#pipeline-editor-close-warning", "unsaved changes")
      assert has_element?(view, "#pipeline-editor-close-stay", "Keep editing")
      assert has_element?(view, "#pipeline-editor-close-keep", "Close and keep the draft")
      assert has_element?(view, "#pipeline-editor-close-save", "Save and close")
      refute has_element?(view, "#pipeline-editor-cancel")
      refute has_element?(view, "#pipeline-editor-save")
      assert has_element?(view, "#pipeline-editor-form")

      view |> element("#pipeline-editor-close-stay") |> render_click()
      refute has_element?(view, "#pipeline-editor-close-warning")
      assert has_element?(view, "#pipeline-editor-cancel")
      assert has_element?(view, "#pipeline-editor-form")

      view |> element("#pipeline-editor-cancel") |> render_click()
      view |> element("#pipeline-editor-close-keep") |> render_click()
      assert_patch(view)

      assert draft(ctx.tenant, ctx.pipeline).dirty
      assert stored(ctx.tenant, ctx.pipeline).name == ctx.pipeline.name

      {:ok, table, _html} = live(conn, "/pipelines?pipelines_view=table")
      assert has_element?(table, "#pipeline-draft-#{ctx.pipeline.id}")
    end

    test "with unsaved changes, Save and close saves and closes", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Saved on the way out")
      settle(ctx.tenant, ctx.pipeline)

      view |> element("#pipeline-editor-cancel") |> render_click()

      assert has_element?(
               view,
               "#pipeline-editor-close-save[type='submit'][form='pipeline-editor-form'][name='close'][value='true']"
             )

      # What the button submits: the editor's form, with close=true.
      view |> form("#pipeline-editor-form") |> render_submit(%{"close" => "true"})

      assert_patch(view)
      assert stored(ctx.tenant, ctx.pipeline).name == "Saved on the way out"
      refute draft(ctx.tenant, ctx.pipeline).dirty
    end

    test "with unsaved changes, Discard and close drops the draft and closes",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Thrown away")
      settle(ctx.tenant, ctx.pipeline)
      assert draft(ctx.tenant, ctx.pipeline).dirty

      view |> element("#pipeline-editor-cancel") |> render_click()
      assert has_element?(view, "#pipeline-editor-close-warning", "discard them for everyone")

      view |> element("#pipeline-editor-close-discard", "Discard and close") |> render_click()
      assert_patch(view)
      assert_push_event(view, "notification", %{message: "Unsaved changes discarded"})

      refute draft(ctx.tenant, ctx.pipeline).dirty
      assert stored(ctx.tenant, ctx.pipeline).name == ctx.pipeline.name

      {:ok, table, _html} = live(conn, "/pipelines?pipelines_view=table")
      refute has_element?(table, "#pipeline-draft-#{ctx.pipeline.id}")
    end

    test "on a new pipeline, Discard and close deletes the draft and closes",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/new")
      type_name(view, "Never saved")

      view |> element("#pipeline-editor-cancel") |> render_click()
      view |> element("#pipeline-editor-close-discard") |> render_click()
      assert_patch(view)

      refute ctx.tenant.id
             |> Sessions.drafts(:pipeline)
             |> Map.keys()
             |> Enum.any?(&String.starts_with?(to_string(&1), "new:"))
    end

    test "a new pipeline's note and close warning offer no draft to keep", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/pipelines/new")
      type_name(view, "Never saved")

      assert has_element?(
               view,
               "#editing-draft-note",
               "Not saved yet: Save creates the pipeline."
             )

      refute has_element?(view, "#editing-draft-note", "kept as a draft")
      assert has_element?(view, "#editing-discard", "Discard draft")

      view |> element("#pipeline-editor-cancel") |> render_click()

      assert has_element?(
               view,
               "#pipeline-editor-close-warning",
               "This pipeline is not saved yet. Save it, or discard it."
             )

      refute has_element?(view, "#pipeline-editor-close-warning", "Close and keep the draft")
      refute has_element?(view, "#pipeline-editor-close-keep")
      assert has_element?(view, "#pipeline-editor-close-stay")
      assert has_element?(view, "#pipeline-editor-close-discard")
      assert has_element?(view, "#pipeline-editor-close-save")
    end

    test "a saved pipeline's note and close warning keep the draft", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Mine")
      settle(ctx.tenant, ctx.pipeline)

      assert has_element?(
               view,
               "#editing-draft-note",
               "Unsaved changes are kept as a draft until you save or discard them."
             )

      refute has_element?(view, "#editing-draft-note", "Not saved yet")

      view |> element("#pipeline-editor-cancel") |> render_click()

      assert has_element?(
               view,
               "#pipeline-editor-close-warning",
               "Close and keep the draft to come back"
             )

      refute has_element?(view, "#pipeline-editor-close-warning", "not saved yet")
      assert has_element?(view, "#pipeline-editor-close-keep")
      assert has_element?(view, "#pipeline-editor-close-stay")
      assert has_element?(view, "#pipeline-editor-close-discard")
      assert has_element?(view, "#pipeline-editor-close-save")
    end

    test "the corner ✕, the backdrop and Escape ask too while there are unsaved changes",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Mine")
      settle(ctx.tenant, ctx.pipeline)

      view |> element("#pipeline-editor-modal-close-x") |> render_click()
      assert has_element?(view, "#pipeline-editor-close-warning")
      view |> element("#pipeline-editor-close-stay") |> render_click()

      view |> element("#pipeline-editor-modal-backdrop") |> render_click()
      assert has_element?(view, "#pipeline-editor-close-warning")
      view |> element("#pipeline-editor-close-stay") |> render_click()

      view |> element("#pipeline-editor-modal") |> render_keydown(%{"key" => "Escape"})
      assert has_element?(view, "#pipeline-editor-close-warning")
      assert has_element?(view, "#pipeline-editor-form")
    end

    test "once the draft is saved there is nothing left to ask", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
      type_name(view, "Saved, then closed")
      view |> form("#pipeline-editor-form") |> render_submit()
      assert has_element?(view, "#pipeline-editor-form")

      view |> element("#pipeline-editor-cancel") |> render_click()
      assert_patch(view)
    end
  end

  test "Discard draft asks on the note's line first; Yes puts the draft back on the stored pipeline",
       %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    refute has_element?(view, "#editing-discard")
    type_name(view, "Mine")
    settle(ctx.tenant, ctx.pipeline)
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
    {:ok, view, _html} = live(conn, "/pipelines/new")
    type_name(view, "Never saved")
    assert has_element?(view, "#editing-discard")

    view |> element("#editing-discard") |> render_click()
    view |> element("#editing-discard-confirm") |> render_click()

    assert_patch(view)

    refute ctx.tenant.id
           |> Sessions.drafts(:pipeline)
           |> Map.keys()
           |> Enum.any?(&String.starts_with?(to_string(&1), "new:"))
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

    list |> element("#pipeline-tree-discard-draft-#{ctx.pipeline.id}-confirm") |> render_click()
    refute has_element?(list, "#pipeline-tree-draft-#{ctx.pipeline.id}")
    refute draft(ctx.tenant, ctx.pipeline).dirty

    # The open editor follows: the step it added is gone.
    settle(ctx.tenant, ctx.pipeline)
    refute has_element?(view, "#pipeline-step-before-1-id")
  end

  test "deleting the pipeline deletes its draft", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    add_step(view)

    Ash.destroy!(ctx.pipeline, actor: ctx.user)
    assert draft(ctx.tenant, ctx.pipeline) == nil
  end

  describe "a new pipeline saved by another member of its draft" do
    # The assistant joins the draft of a pipeline not saved yet by the id
    # the page puts in its context, and saves it there: the editor follows
    # the created pipeline as after its own Save, instead of staying on a
    # draft whose session ended with the create.
    test "the page names the draft, and the editor follows the save", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/new")
      type_name(view, "Saved by the agent")

      draft_id = :sys.get_state(view.pid).socket.assigns.editor_new_draft
      assert "new:" <> _ = draft_id

      assert Index.assistant_page_context(:sys.get_state(view.pid).socket.assigns)[:pipeline_id] ==
               draft_id

      session = Sessions.lookup({ctx.tenant.id, :pipeline, draft_id})

      agent = %{
        ctx.user
        | __metadata__:
            Map.put(ctx.user.__metadata__ || %{}, :api_key, %{
              role: :tenant_admin,
              name: "dev-agent"
            })
      }

      {:ok, agent_id, snap} = Session.join(session, agent, lease: true)

      {:ok, %{results: [:applied, :applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [
            %{"type" => "set_meta", "field" => "host_pattern", "value" => "agent.example.com"},
            %{
              "type" => "insert_node",
              "list" => "implementation",
              "index" => 0,
              "node" => %{"type" => "upstream", "id" => "upstream"}
            }
          ],
          snap.rev
        )

      {:ok, %{created: true, pipeline_id: id}} = Session.commit(session, agent_id, close: false)

      assert_patch(view, "/pipelines/#{id}/edit")
      assert stored(ctx.tenant, %{id: id}).name == "Saved by the agent"
    end
  end

  test "the editing registry and supervisor run in the application" do
    assert Process.whereis(AlterneraProxy.Editing.SessionRegistry)
    assert Process.whereis(AlterneraProxy.Editing.SessionSupervisor)
  end
end
