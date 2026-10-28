defmodule AlterneraProxyWeb.PipelinesLive.EditorCollabTest do
  @moduledoc """
  Two (and three) pipeline editors on one editing session (feature 055,
  phase 2): who is here, edits that reach the others without a reload,
  who is in which step and field and who is typing in it (nothing is
  held: the last change wins), the Activity panel, the live save check,
  and watching: a log viewer always, a second editor without the
  `:collaborative_editing` gate.

  Ada and Bob are tenant admins, Vic a log viewer. Focus and blur are
  what the `EditingFocus` hook pushes (`render_hook` on the form that
  carries it); a change to a field that is disabled on the page is pushed
  at the editor with `with_target/2`, as a page could send it.
  """

  # async: false — editing sessions run under the application's supervisor
  # and registry, and the gate override reaches them through `$callers`.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor
  alias AlterneraProxyWeb.PipelinesLive.Editor

  @tag_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }
  @script_step %{
    "id" => "script-1",
    "plugin" => "script",
    "settings" => %{"language" => "lua", "source" => "return res.body"}
  }
  @answer_step %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}

  # The cards of the three steps, in Before.
  @tag_card "pipeline-step-before-0"
  @script_card "pipeline-step-before-1"
  @answer_card "pipeline-step-before-2"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Editor Collab #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada", current_tenant_id: tenant.id})
    bob = create_user(%{name: "Bob", current_tenant_id: tenant.id})
    vic = create_user(%{name: "Vic", current_tenant_id: tenant.id})
    MaskingFixtures.set_role_unannounced(vic, tenant, "log_viewer")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Collab Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "collab.example.com",
        before: [@tag_step, @script_step, @answer_step]
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    Logger.put_module_level(Editor, :warning)
    on_exit(fn -> Logger.delete_module_level(Editor) end)

    {:ok,
     ada: log_in_user(conn, ada),
     ada_user: ada,
     bob: log_in_user(build_conn(), bob),
     vic: log_in_user(build_conn(), vic),
     tenant: tenant,
     pipeline: pipeline,
     key: key}
  end

  defp gate(on?) do
    Licensing.put_test_override(
      :features,
      Map.new(Licensing.configured_features()) |> Map.put(:collaborative_editing, on?)
    )
  end

  # The pipelines list behind the editor is read on the socket after the
  # first render; let it land, so the page is idle when the test drives the
  # editor and a session update forwarded to the editor is not overtaken by
  # the test's next call.
  defp open(conn, ctx) do
    {:ok, view, _html} = live(conn, "/pipelines/#{ctx.pipeline.id}/edit")
    render(view)
    view
  end

  # Waits until the session has handled what it was sent; a render of a
  # view after it has the session's messages to it behind it.
  defp settle(ctx) do
    _ = :sys.get_state(Sessions.lookup(ctx.key))
    :ok
  end

  defp draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: ctx.pipeline.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  defp step(ctx, id), do: Enum.find(draft(ctx).document["before"], &(&1["id"] == id))

  defp focus(view, node, field) do
    view
    |> element("#pipeline-editor-form")
    |> render_hook("editing_focus", %{"node" => node, "field" => field})
  end

  defp blur(view),
    do: view |> element("#pipeline-editor-form") |> render_hook("editing_blur", %{})

  defp node_key(view, card) do
    [_, key] = Regex.run(~r/data-node-key="([^"]+)"/, view |> element("##{card}") |> render())
    key
  end

  defp type_description(view, card, value) do
    key = node_key(view, card)

    view
    |> element("##{card}-description")
    |> render_change(%{
      "_target" => ["step_description", key],
      "step_description" => %{key => value}
    })
  end

  # A change to a field the page shows disabled, pushed at the editor.
  defp push_description(view, card, value) do
    key = node_key(view, card)

    view
    |> with_target("[id^='pipeline-editor-component-']")
    |> render_change("set_step_description", %{
      "_target" => ["step_description", key],
      "step_description" => %{key => value}
    })
  end

  # What the EditingFocus hook pushes for this client's pointer or caret.
  defp cursor(view, kind, position) do
    view
    |> element("#pipeline-editor-form")
    |> render_hook("editing_cursor", %{"kind" => kind, "position" => position})
  end

  defp add_step(view) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })
  end

  # With the `_target` a browser sends: without one the editor takes every
  # posted field (`EditingPostedFields.take/3`), and this client's form may
  # still hold a value another client has just changed.
  defp set_host(view, host) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"host_pattern" => host}})
    |> render_change(%{"_target" => ["pipeline", "host_pattern"]})
  end

  test "scenario 1: each is in the other's header; a rename and a label reach the other", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    settle(ctx)

    # Each header shows the others, never the viewer's own chip.
    assert has_element?(a, "#editing-presence [data-editing-client]", "Bob")
    refute has_element?(a, "#editing-presence [data-editing-client]", "Ada")
    assert has_element?(b, "#editing-presence [data-editing-client]", "Ada")
    refute has_element?(b, "#editing-presence [data-editing-client]", "Bob")

    key = node_key(a, @tag_card)

    a
    |> element("##{@tag_card}-id")
    |> render_change(%{"_target" => ["step_id", key], "step_id" => %{key => "tagged"}})

    settle(ctx)
    assert b |> element("##{@tag_card}-id") |> render() =~ ~s(value="tagged")

    b
    |> element("button[phx-click='add_label']")
    |> render_click(%{"key" => "env", "value" => "prod"})

    settle(ctx)
    assert has_element?(a, "input[name='label_value_env'][value='prod']")
  end

  test "scenario 2: a step from one and the host from the other both land", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    add_step(a)
    settle(ctx)
    set_host(b, "both.example.com")
    settle(ctx)

    doc = draft(ctx).document
    assert length(doc["before"]) == 4
    assert doc["host_pattern"] == "both.example.com"

    for view <- [a, b] do
      assert has_element?(view, "#pipeline-step-before-3")
      assert view |> element("#pipeline_host_pattern") |> render() =~ "both.example.com"
    end
  end

  test "scenario 3: who is in a field shows on it and its step; it stays open, the last change wins",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    focus(a, "tag", "description")
    settle(ctx)

    assert has_element?(b, "#editing-in-tag-description [data-editing-client]", "Ada")
    refute has_element?(b, "#editing-in-tag-description [data-editing-typing]")
    assert has_element?(b, "##{@tag_card}-editing-clients [data-editing-client]", "Ada")
    assert has_element?(b, "##{@tag_card}[data-editing-others]")
    refute has_element?(b, "##{@tag_card}-description[disabled]")
    # Nobody sees themselves in a field.
    refute has_element?(a, "#editing-in-tag-description")

    type_description(a, @tag_card, "from ada")
    settle(ctx)
    type_description(b, @tag_card, "from bob")
    settle(ctx)

    assert step(ctx, "tag")["description"] == "from bob"
    assert a |> element("##{@tag_card}-description") |> render() =~ "from bob"
    refute has_element?(b, "##{@tag_card}-errors")

    # A step's plugin settings are one field (E1), open to the others too.
    focus(a, "script-1", "settings")
    settle(ctx)
    assert has_element?(b, "#editing-in-script-1-settings [data-editing-client]", "Ada")
    assert has_element?(b, "##{@script_card}-editing-clients", "Ada")
    refute has_element?(b, "##{@script_card}-step-settings[disabled]")
    refute has_element?(b, "##{@tag_card}-editing-clients")
    refute has_element?(b, "##{@tag_card}[data-editing-others]")
  end

  test "Over the limit is a field of its own: who is in it shows on it", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    assert has_element?(
             a,
             "#pipeline_over_limit[data-editing-node='meta'][data-editing-field='over_limit']"
           )

    focus(a, "meta", "over_limit")
    settle(ctx)

    assert has_element?(b, "#editing-in-meta-over_limit [data-editing-client]", "Ada")
    refute has_element?(a, "#editing-in-meta-over_limit")
  end

  test "Log failures is a field of its own, and a change to it reaches the other", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    assert has_element?(
             a,
             "#pipeline_failure_log_level[data-editing-node='meta'][data-editing-field='failure_log_level']"
           )

    focus(a, "meta", "failure_log_level")
    settle(ctx)

    assert has_element?(b, "#editing-in-meta-failure_log_level [data-editing-client]", "Ada")
    refute has_element?(a, "#editing-in-meta-failure_log_level")

    a
    |> form("#pipeline-editor-form", %{"pipeline" => %{"failure_log_level" => "warning"}})
    |> render_change(%{"_target" => ["pipeline", "failure_log_level"]})

    settle(ctx)

    assert draft(ctx).document["failure_log_level"] == "warning"
    assert has_element?(b, "#pipeline_failure_log_level option[value='warning'][selected]")
  end

  test "typing: a change shows the other as typing in that field until typing_ms passes", ctx do
    # The session waits for the first editor however long its page takes
    # to mount (the test config's idle_ms is 100 ms): else the editor
    # starts a session of its own, with the default typing_ms. A typing_ms
    # of 100 ms ran out under a loaded suite before the first assertion
    # read the page; 1,000 ms still ends within the wait below.
    {:ok, _pid} = Sessions.open(ctx.key, typing_ms: 1_000, idle_ms: 60_000)
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    focus(a, "tag", "description")
    type_description(a, @tag_card, "from ada")
    settle(ctx)

    assert has_element?(b, "#editing-in-tag-description [data-editing-typing]", "Ada is typing")
    assert has_element?(b, "##{@tag_card}-editing-clients", "is typing")

    # A change without the focus on the field shows the typing all the same.
    focus(a, "meta", nil)

    a
    |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "typed"}})
    |> render_change(%{"_target" => ["pipeline", "description"]})

    settle(ctx)
    assert has_element?(b, "#editing-in-meta-description [data-editing-typing]", "Ada")

    # The session ends the typing after typing_ms; its presence reaches
    # the editor through the page (a `send_update`), so it is waited for.
    assert eventually(
             fn ->
               _ = render(b)

               not has_element?(b, "#editing-in-meta-description") and
                 not has_element?(b, "[data-editing-typing]")
             end,
             200
           )
  end

  test "a condition row is one field: who is in it and who is typing in it shows on it", ctx do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{conditions: [%{"type" => "path", "value" => "/a"}]})
    |> Ash.update!(actor: SystemActor.new(), tenant: ctx.tenant.id)

    {:ok, _pid} = Sessions.open(ctx.key, typing_ms: 60_000, idle_ms: 60_000)
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    [_, key, eid] =
      Regex.run(
        ~r/id="pipeline-condition-([^"]+)"[^>]*data-editing-node="([^"]+)"[^>]*data-editing-field="condition"/,
        render(b)
      )

    focus(a, eid, "condition")
    settle(ctx)
    assert has_element?(b, "#pipeline-condition-#{key} #editing-in-#{eid}-condition", "Ada")
    refute has_element?(a, "#editing-in-#{eid}-condition")

    a |> element("#pipeline-condition-#{key}-pattern") |> render_blur(%{"value" => "/b"})
    settle(ctx)

    # Into Bob's pattern input too, should it have the focus there.
    assert_push_event(b, "editing:field-value", %{
      values: [%{id: "pipeline-condition-" <> ^key <> "-pattern", to: "/b"}]
    })

    assert has_element?(b, "#editing-in-#{eid}-condition [data-editing-typing]", "Ada is typing")
    assert b |> element("#pipeline-condition-#{key}-pattern") |> render() =~ "/b"
    assert has_element?(b, "#editing-activity", "Ada changed a condition")
  end

  describe "what another client does, seen in the editor" do
    test "a person's change flashes with their name and raises no toast", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      set_host(b, "flash.example.com")
      settle(ctx)
      _ = render(a)

      assert_push_event(a, "editing:flash", %{
        targets: [%{node: "meta", field: "host_pattern"}],
        name: "Bob"
      })

      refute_push_event(a, "notification", %{id: "editing-changed-" <> _})
    end

    test "an agent's note stays as a toast until its change, which flashes and raises one",
         ctx do
      a = open(ctx.ada, ctx)
      settle(ctx)
      session = Sessions.lookup(ctx.key)

      agent =
        Ash.get!(AlterneraProxy.Accounts.User, ctx.ada_user.id, authorize?: false)
        |> then(
          &%{
            &1
            | __metadata__:
                Map.put(&1.__metadata__ || %{}, :api_key, %{
                  role: :tenant_admin,
                  name: "dev-agent"
                })
          }
        )

      {:ok, agent_id, snap} = Session.join(session, agent, lease: true)
      :ok = Session.working_on(session, agent_id, "tag", "settings", "adding a header")
      settle(ctx)

      assert_push_event(a, "notification", %{
        id: "editing-note-" <> ^agent_id,
        persist: true,
        message: "dev-agent is working on the settings of tag: adding a header"
      })

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_meta", "field" => "description", "value" => "from the agent"}],
          snap.rev
        )

      settle(ctx)
      _ = render(a)

      assert_push_event(a, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "dev-agent changed the description"
      })

      assert_push_event(a, "notification-dismiss", %{id: "editing-note-" <> ^agent_id})
    end
  end

  describe "a field the other changed while it had the focus here" do
    # In a browser the focused input keeps the old text (LiveView never
    # patches a focused input), and the form posts it with every change and
    # on Save. Bob's page is driven as that browser would.
    defp ada_sets_description(a) do
      a
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "from ada"}})
      |> render_change(%{"_target" => ["pipeline", "description"]})
    end

    test "the new value is pushed into it; a change elsewhere does not write the old one back",
         ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "description")

      ada_sets_description(a)
      settle(ctx)

      assert_push_event(b, "editing:field-value", %{
        values: [%{node: "meta", field: "description", input: 0, from: "", to: "from ada"}]
      })

      b
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"name" => "Bob's name", "description" => ""}
      })
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(ctx)
      assert draft(ctx).document["description"] == "from ada"
      assert draft(ctx).document["name"] == "Bob's name"
    end

    test "a Save does not take it either, unless it has the focus", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "description")
      ada_sets_description(a)
      settle(ctx)

      focus(b, "meta", "name")

      b
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => ""}})
      |> render_submit()

      settle(ctx)

      assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).description ==
               "from ada"

      focus(b, "meta", "description")

      b
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "bob's own"}})
      |> render_submit()

      settle(ctx)

      assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).description ==
               "bob's own"
    end
  end

  # True once `check` is, polling every 20 ms for up to two seconds.
  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  test "focus chips: a click anywhere in a step shows on its card, until elsewhere", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    # Not in a field: what the hook sends for a click in the card.
    a |> element("#pipeline-editor-form") |> render_hook("editing_focus", %{"node" => "answer"})
    settle(ctx)

    assert has_element?(b, "##{@answer_card}-editing-clients [data-editing-client]", "Ada")
    assert has_element?(b, "##{@answer_card}[data-editing-others]")
    refute has_element?(b, "##{@tag_card}-editing-clients")
    refute has_element?(b, "##{@tag_card}[data-editing-others]")
    # Nobody's own focus is shown back to them.
    refute has_element?(a, "##{@answer_card}-editing-clients")
    refute has_element?(a, "##{@answer_card}[data-editing-others]")

    # Out of a field into the rest of its step: still in the step.
    focus(a, "tag", "description")
    settle(ctx)
    assert has_element?(b, "#editing-in-tag-description", "Ada")
    focus(a, "tag", nil)
    settle(ctx)
    refute has_element?(b, "#editing-in-tag-description")
    assert has_element?(b, "##{@tag_card}-editing-clients", "Ada")
    refute has_element?(b, "##{@answer_card}-editing-clients")

    blur(a)
    settle(ctx)
    refute has_element?(b, "##{@tag_card}-editing-clients")
    refute has_element?(b, "[data-editing-others]")
  end

  test "Activity lists the edits by name and a save, and shows them again on reopening",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    add_step(a)
    settle(ctx)
    set_host(b, "activity.example.com")
    settle(ctx)
    a |> form("#pipeline-editor-form") |> render_submit()
    settle(ctx)

    for view <- [a, b] do
      assert has_element?(view, "#editing-activity li", "Ada added a step")
      assert has_element?(view, "#editing-activity li", "Bob set host_pattern")
      assert has_element?(view, "#editing-activity li", "Saved by Ada")
    end

    again = open(ctx.ada, ctx)
    assert has_element?(again, "#editing-activity li", "Bob set host_pattern")
    assert has_element?(again, "#editing-activity li", "Saved by Ada")
  end

  test "Discard draft by one puts the other back on the stored pipeline, with an Activity line",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    set_host(a, "discarded.example.com")
    settle(ctx)
    assert b |> element("#pipeline_host_pattern") |> render() =~ "discarded.example.com"
    assert has_element?(b, "#editing-draft-note")

    a |> element("#editing-discard") |> render_click()
    a |> element("#editing-discard-confirm") |> render_click()
    settle(ctx)

    refute draft(ctx).dirty

    for view <- [a, b] do
      assert view |> element("#pipeline_host_pattern") |> render() =~ "collab.example.com"
      refute has_element?(view, "#editing-draft-note")
      assert has_element?(view, "#editing-activity li", "Unsaved changes discarded by Ada")
    end
  end

  test "a watcher's Close closes at once, whatever the draft holds", ctx do
    gate(false)
    a = open(ctx.ada, ctx)
    {b, _log} = with_log(fn -> open(ctx.bob, ctx) end)
    set_host(a, "unsaved.example.com")
    settle(ctx)
    assert has_element?(b, "#editing-watching")

    b |> element("#pipeline-editor-cancel") |> render_click()
    assert_patch(b)

    a |> element("#pipeline-editor-cancel") |> render_click()
    assert has_element?(a, "#pipeline-editor-close-warning")
  end

  test "Discard and close by one closes their editor; the other gets the stored pipeline back",
       ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    set_host(a, "closing.example.com")
    settle(ctx)
    assert b |> element("#pipeline_host_pattern") |> render() =~ "closing.example.com"

    a |> element("#pipeline-editor-cancel") |> render_click()
    a |> element("#pipeline-editor-close-discard") |> render_click()
    assert_patch(a)
    settle(ctx)

    refute draft(ctx).dirty
    assert b |> element("#pipeline_host_pattern") |> render() =~ "collab.example.com"
    refute has_element?(b, "#editing-draft-note")
    assert has_element?(b, "#editing-activity li", "Unsaved changes discarded by Ada")
  end

  test "a log viewer has no Discard draft", ctx do
    a = open(ctx.ada, ctx)
    v = open(ctx.vic, ctx)
    set_host(a, "watched.example.com")
    settle(ctx)

    assert has_element?(a, "#editing-discard")
    refute has_element?(v, "#editing-discard")

    v |> with_target("[id^='pipeline-editor-component-']") |> render_click("editing_discard", %{})
    settle(ctx)
    assert draft(ctx).dirty
  end

  test "live errors: a setting the other breaks shows on the node before a save", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    refute has_element?(a, "##{@answer_card}-errors")

    # What the Respond editor hands the pipeline editor for a status typed
    # out of range.
    Phoenix.LiveView.send_update(b.pid, Editor,
      id: ctx.pipeline.id,
      step_settings_changed: {node_key(b, @answer_card), %{"status" => 9999}}
    )

    _ = render(b)
    settle(ctx)

    assert has_element?(a, "##{@answer_card}-errors", "9999")
    assert has_element?(a, "##{@answer_card}[data-error]")
    # Nothing was saved.
    stored = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    assert Enum.at(stored.before, 2)["settings"]["status"] == 200
  end

  test "scenario 8: without the gate a second editor watches until the first leaves", ctx do
    gate(false)
    a = open(ctx.ada, ctx)

    {b, log} = with_log(fn -> open(ctx.bob, ctx) end)
    assert log =~ "allows one editor"

    assert has_element?(b, "#editing-watching", "Ada")
    assert has_element?(b, "#pipeline-editor-fields[disabled]")
    refute has_element?(b, "#editing-start-editing")
    refute has_element?(b, "#pipeline-editor-read-only-note")
    refute has_element?(a, "#editing-watching")
    refute has_element?(b, "#pipeline-editor-save")
    assert has_element?(a, "#pipeline-editor-save")
    # The Lua editor reads this; a disabled fieldset does not stop CodeMirror.
    assert has_element?(b, "##{@script_card}-source[data-read-only='true']")
    assert has_element?(a, "##{@script_card}-source[data-read-only='false']")

    log = capture_log(fn -> push_description(b, @tag_card, "from bob") end)
    assert log =~ "refused set_step_description: watching"
    assert step(ctx, "tag")["description"] in [nil, ""]

    # Back on the list (a patch), Ada's page has left the session.
    render_click(a, "close_editor")
    assert_patch(a, "/pipelines")
    settle(ctx)

    # The session tells Bob's page, and the page its editor (a
    # `send_update`): the button can still be on its way after the settle.
    assert eventually(fn -> has_element?(b, "#editing-start-editing") end)
    b |> element("#editing-start-editing") |> render_click()
    refute has_element?(b, "#editing-watching")
    assert has_element?(b, "#pipeline-editor-save")
    refute has_element?(b, "#pipeline-editor-fields[disabled]")
    assert has_element?(b, "##{@script_card}-source[data-read-only='false']")

    type_description(b, @tag_card, "from bob")
    assert step(ctx, "tag")["description"] == "from bob"
  end

  test "scenario 11: a log viewer watches the live copy and every participant", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    c = open(ctx.vic, ctx)
    settle(ctx)

    assert has_element?(c, "#pipeline-editor-fields[disabled]")
    assert has_element?(c, "#editing-presence [data-editing-client]", "Ada")
    assert has_element?(c, "#editing-presence [data-editing-client]", "Bob")
    assert has_element?(a, "#editing-presence [data-editing-mode='watch']", "Vic")
    assert has_element?(b, "#editing-presence [data-editing-mode='watch']", "Vic")
    refute has_element?(a, "#editing-presence [data-editing-mode='watch']", "Bob")

    type_description(a, @tag_card, "seen by vic")
    settle(ctx)
    assert c |> element("##{@tag_card}-description") |> render() =~ "seen by vic"
  end

  # The `li` rows of the Activity panel.
  defp activity_rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#editing-activity li")
    |> Enum.count()
  end

  describe "a shorter Activity list" do
    test "back-to-back edits of one field are one line with a count", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      for text <- ["o", "on", "one"] do
        type_description(a, @tag_card, text)
        settle(ctx)
      end

      _ = render(b)

      assert has_element?(
               b,
               "#editing-activity li[data-activity-count='3']",
               "Ada changed the description of tag"
             )

      assert has_element?(b, "#editing-activity li span[id$='-count']", "×3")
      assert activity_rows(b) == 1
      refute has_element?(b, "#editing-activity-toggle")
    end

    test "the newest eight lines show until Show all", ctx do
      a = open(ctx.ada, ctx)
      _b = open(ctx.bob, ctx)

      # Ten lines: the description and the host in turn.
      for i <- 1..5 do
        type_description(a, @tag_card, "text #{i}")
        settle(ctx)
        set_host(a, "h#{i}.example.com")
        settle(ctx)
      end

      _ = render(a)
      assert activity_rows(a) == 8
      assert has_element?(a, "#editing-activity-toggle", "Show all")

      a |> element("#editing-activity-toggle") |> render_click()
      assert activity_rows(a) == 10
      assert has_element?(a, "#editing-activity-toggle", "Show fewer")

      a |> element("#editing-activity-toggle") |> render_click()
      assert activity_rows(a) == 8
    end
  end

  describe "signals on folded parts" do
    test "a folded section shows who is inside and what they just did", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      b |> element("#pipeline-section-before-collapse") |> render_click()
      assert has_element?(b, "#pipeline-section-before-body.hidden")

      focus(a, "tag", "description")
      settle(ctx)
      _ = render(b)

      assert has_element?(
               b,
               "#pipeline-section-before-editing-inside [data-editing-client]",
               "Ada"
             )

      # Unfolded, the header shows neither: the cards do.
      refute has_element?(a, "#pipeline-section-before-editing-inside")

      type_description(a, @tag_card, "inside")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "#pipeline-section-before-editing-note", "Ada changed")
      assert has_element?(b, "#pipeline-section-before-editing-note code", "tag")
      refute has_element?(b, "#pipeline-section-after-editing-note")
      # Nobody gets a note of their own change.
      refute has_element?(a, "[id$='-editing-note']")

      # The note goes after a few seconds (`send_update_after`); here the
      # expiry is sent at once.
      [_, id] =
        Regex.run(
          ~r/data-note-id="(\d+)"/,
          b |> element("#pipeline-section-before-editing-note") |> render()
        )

      Phoenix.LiveView.send_update(b.pid, Editor,
        id: ctx.pipeline.id,
        editing_note_expired: {{:section, "before"}, String.to_integer(id)}
      )

      _ = render(b)
      refute has_element?(b, "#pipeline-section-before-editing-note")
      assert has_element?(b, "#pipeline-section-before-editing-inside", "Ada")

      blur(a)
      settle(ctx)
      _ = render(b)
      refute has_element?(b, "#pipeline-section-before-editing-inside")
    end

    test "a folded card notes a change to it; an unfolded one does not", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      b |> element("##{@tag_card}-collapse") |> render_click()
      assert has_element?(b, "##{@tag_card}[data-collapsed]")

      type_description(a, @tag_card, "folded")
      settle(ctx)
      type_description(a, @script_card, "open")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-editing-note", "Ada changed")
      refute has_element?(b, "##{@script_card}-editing-note")
      refute has_element?(b, "[id^='pipeline-section-'][id$='-editing-note']")
    end

    test "a folded container shows who is in a step inside it, and a step moved in", ctx do
      ctx = with_choice(ctx)
      choice_card = "pipeline-step-before-1"
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      b |> element("##{choice_card}-collapse") |> render_click()
      assert has_element?(b, "##{choice_card}[data-collapsed]")

      focus(a, "get", "description")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{choice_card}-editing-inside [data-editing-client]", "Ada")
      # Ada is in a step of the choice, not in the choice itself.
      refute has_element?(b, "##{choice_card}-editing-clients")

      # A step dragged from Before into the branch: a move into the
      # folded card.
      a
      |> element("#pipeline-list-before")
      |> render_hook("drop_node", %{
        "key" => node_key(a, "pipeline-step-before-2"),
        "list" => branch_list_key(a, choice_card),
        "index" => 0
      })

      settle(ctx)
      _ = render(b)
      assert has_element?(b, "##{choice_card}-editing-note", "Ada moved")
      assert has_element?(b, "##{choice_card}-editing-note code", "answer")
    end
  end

  describe "subsections, branches and narrow headers" do
    test "who is in a field shows on the heading of the subsection that holds it", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      focus(a, "tag", "step_id")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-meta-editing [data-editing-client]", "Ada")
      refute has_element?(b, "##{@tag_card}-list-editing")
      refute has_element?(b, "##{@tag_card}-advanced-editing")
      # Nobody sees themselves there.
      refute has_element?(a, "##{@tag_card}-meta-editing")

      # The step's settings: the plugin's Configuration line (a Rewrite
      # step's is `<card>-list`).
      focus(a, "tag", "settings")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-list-editing [data-editing-client]", "Ada")
      refute has_element?(b, "##{@tag_card}-meta-editing")

      focus(a, "tag", "on_error")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-advanced-editing [data-editing-client]", "Ada")
      refute has_element?(b, "##{@tag_card}-list-editing")

      # In the step, in no field: the card only.
      focus(a, "tag", nil)
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-editing-clients", "Ada")
      refute has_element?(b, "[id^='#{@tag_card}-'][id$='-editing']")
    end

    test "a branch shows who is in it or in a step inside it, and notes a change when folded",
         ctx do
      ctx = with_choice(ctx)
      choice_card = "pipeline-step-before-1"
      branch = "#{choice_card}-branch-0"
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      get_card = card_of(a, "get")

      focus(a, "get", "description")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{branch}-editing-inside [data-editing-client]", "Ada")
      refute has_element?(b, "##{branch}-meta-editing")

      # The branch's own Id: its part header and its Id & description.
      eid = editing_node_of(b, "##{branch}-id")
      focus(a, eid, "step_id")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{branch}-editing-inside", "Ada")
      assert has_element?(b, "##{branch}-meta-editing [data-editing-client]", "Ada")

      # Folded, a change inside it is noted on its header for a while.
      b |> element("##{branch}-collapse") |> render_click()
      assert has_element?(b, "##{branch}[data-collapsed]")

      type_description(a, get_card, "inside the branch")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{branch}-editing-note", "Ada changed")
      assert has_element?(b, "##{branch}-editing-note code", "get")
      # The unfolded card around it shows the step itself, no note.
      refute has_element?(b, "##{choice_card}-editing-note")
      refute has_element?(a, "##{branch}-editing-note")
    end

    test "a card's header shows the first of several and +N, and keeps its title", ctx do
      cy = create_user(%{name: "Cy", current_tenant_id: ctx.tenant.id})
      dee = create_user(%{name: "Dee", current_tenant_id: ctx.tenant.id})
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      c = open(log_in_user(build_conn(), cy), ctx)
      d = open(log_in_user(build_conn(), dee), ctx)

      for view <- [a, c, d], do: focus(view, "tag", nil)
      settle(ctx)
      _ = render(b)

      chips = "##{@tag_card}-editing-clients"
      assert has_element?(b, "#{chips}[data-editing-count='3']")
      assert b |> element(chips) |> render() |> count_matches(~r/data-editing-client=/) == 1
      assert has_element?(b, "#{chips}-more[data-editing-more='2']", "+2")
      # Everyone's name is in the row's tooltip.
      [title] =
        b
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(chips)
        |> LazyHTML.attribute("title")

      for name <- ["Ada", "Cy", "Dee"], do: assert(title =~ name)
      assert has_element?(b, "##{@tag_card}-title", "tag")

      # One other: one chip, no +N.
      for view <- [c, d], do: blur(view)
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "#{chips} [data-editing-client]", "Ada")
      refute has_element?(b, "#{chips}-more")
    end
  end

  defp count_matches(text, regex), do: length(Regex.scan(regex, text))

  # The DOM id of the card of the node `id`.
  defp card_of(view, id) do
    [card] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-pipeline-step][data-editing-node='#{id}']")
      |> LazyHTML.attribute("id")

    card
  end

  defp editing_node_of(view, selector) do
    [node] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("data-editing-node")

    node
  end

  # A pipeline of its own: `tag`, a choice `pick` with one branch holding
  # the step `get`, and `answer`.
  defp with_choice(ctx) do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        name: "Choice Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "choice.example.com",
        before: [
          @tag_step,
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "id" => "gets",
                "when" => [%{"type" => "method", "value" => "GET"}],
                "steps" => [Map.put(@tag_step, "id", "get")]
              }
            ]
          },
          @answer_step
        ]
      })
      |> Ash.create!(authorize?: false)

    key = Sessions.key(ctx.tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    %{ctx | pipeline: pipeline, key: key}
  end

  # The list key of the first branch of the choice in `card`.
  defp branch_list_key(view, card) do
    [_, key] =
      Regex.run(
        ~r/data-node-list="([^"]+)"/,
        view |> element("##{card}-card-body") |> render()
      )

    key
  end

  describe "presence never moves the page" do
    test "field chips are drawn over the page and the card keeps its size", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      focus(a, "tag", "description")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "#editing-in-tag-description.absolute")
      assert has_element?(b, "##{@tag_card}[data-editing-others]")
      refute has_element?(b, "##{@tag_card}[class*='border-l-4']")
      assert has_element?(b, "##{@tag_card}[class*='shadow-[inset']")

      # The draft note's line is there before the first change.
      refute has_element?(b, "#editing-draft-note")
      assert has_element?(b, "#editing-draft-note-space.invisible")
    end

    test "a step the other renames keeps its card, its key and its folding", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)

      before = node_key(b, @tag_card)
      b |> element("##{@tag_card}-collapse") |> render_click()

      key = node_key(a, @tag_card)

      a
      |> element("##{@tag_card}-id")
      |> render_change(%{"_target" => ["step_id", key], "step_id" => %{key => "tagged"}})

      settle(ctx)
      _ = render(b)

      assert node_key(b, @tag_card) == before
      assert has_element?(b, "##{@tag_card}[data-collapsed]")
      assert has_element?(b, "##{@tag_card}[data-editing-node='tagged']")
    end
  end

  describe "pointers and carets" do
    test "a pointer reaches the others, with name and colour, and not its sender", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      settle(ctx)

      cursor(a, "pointer", %{"node" => "tag", "field" => nil, "rx" => 0.5, "ry" => 0.25})
      settle(ctx)

      assert_push_event(b, "editing:cursor", %{
        client_id: client_id,
        name: "Ada",
        kind: :pointer,
        position: %{"node" => "tag", "field" => nil, "rx" => 0.5, "ry" => 0.25},
        color: "bg-" <> _
      })

      assert is_binary(client_id)
      assert has_element?(b, "#editing-presence [data-editing-client='#{client_id}']", "Ada")
      refute_push_event(a, "editing:cursor", %{})

      # Out of the form: no pointer. Fractions are kept to 0..1.
      cursor(a, "pointer", nil)
      settle(ctx)
      assert_push_event(b, "editing:cursor", %{kind: :pointer, position: nil})

      cursor(a, "pointer", %{"node" => "meta", "field" => "name", "rx" => 1.7, "ry" => -2})
      settle(ctx)

      assert_push_event(b, "editing:cursor", %{
        kind: :pointer,
        position: %{"node" => "meta", "field" => "name", "rx" => 1.0, "ry" => +0.0}
      })
    end

    test "a caret reaches the others at its offset, extra keys dropped", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      settle(ctx)

      cursor(b, "caret", %{
        "node" => "meta",
        "field" => "name",
        "input" => 0,
        "offset" => 3,
        "secret" => "x"
      })

      settle(ctx)

      assert_push_event(a, "editing:cursor", %{
        name: "Bob",
        kind: :caret,
        position: %{"node" => "meta", "field" => "name", "input" => 0, "offset" => 3} = position
      })

      refute Map.has_key?(position, "secret")
      refute_push_event(b, "editing:cursor", %{})

      # Without `input`, the field's first text input.
      cursor(b, "caret", %{"node" => "meta", "field" => "description", "offset" => 0})
      settle(ctx)
      assert_push_event(a, "editing:cursor", %{kind: :caret, position: %{"input" => 0}})

      cursor(b, "caret", nil)
      settle(ctx)
      assert_push_event(a, "editing:cursor", %{kind: :caret, position: nil})
    end

    test "a malformed cursor is logged and goes nowhere", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      settle(ctx)

      log =
        capture_log(fn ->
          cursor(a, "laser", %{"node" => "tag", "rx" => 0.5, "ry" => 0.5})
          cursor(a, "pointer", %{"node" => "tag", "rx" => "half", "ry" => 0.5})
          cursor(a, "caret", %{"node" => "tag", "field" => "x", "offset" => -1})
          cursor(a, "caret", %{"node" => 7, "offset" => 1})
          cursor(a, "pointer", "here")
          settle(ctx)
        end)

      assert log =~ "ignored editing_cursor (bad kind)"
      assert log =~ "ignored editing_cursor (bad pointer position)"
      assert log =~ "ignored editing_cursor (bad caret position)"
      refute_push_event(b, "editing:cursor", %{})
    end

    test "a watcher's pointer reaches an editor", ctx do
      a = open(ctx.ada, ctx)
      c = open(ctx.vic, ctx)
      settle(ctx)
      assert has_element?(c, "#pipeline-editor-fields[disabled]")

      cursor(c, "pointer", %{"node" => "tag", "field" => "settings", "rx" => 0.1, "ry" => 0.9})
      settle(ctx)

      assert_push_event(a, "editing:cursor", %{
        name: "Vic",
        kind: :pointer,
        position: %{"node" => "tag", "field" => "settings"}
      })
    end

    test "a presence change tells the hook who is still here", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      settle(ctx)

      # Ada alone first, then both.
      assert_push_event(a, "editing:clients", %{ids: [_, _]})
      assert has_element?(a, "#editing-cursors[phx-update='ignore']")

      GenServer.stop(b.pid)
      settle(ctx)
      render(a)
      assert_push_event(a, "editing:clients", %{ids: [_one]})
    end
  end

  describe "agents" do
    test "an agent shows by its key's name in the heading, the changes and the activity", ctx do
      a = open(ctx.ada, ctx)

      owner = create_user(%{name: "Key Owner"})
      create_membership(owner, ctx.tenant, "tenant_admin")

      agent = %{
        owner
        | __metadata__:
            Map.put(owner.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
      }

      session = Sessions.lookup(ctx.key)
      {:ok, id, _snap} = Session.join(session, agent, lease: true)
      settle(ctx)

      # The session has handled the join, but the presence reaches the view
      # by a message of its own, which a loaded CI runner can deliver later.
      assert eventually(fn ->
               has_element?(a, "#editing-presence [data-editing-client]", "dev-agent")
             end)

      assert has_element?(a, "#editing-presence .hero-cpu-chip")

      {:ok, _rev} =
        Session.apply(session, id, %{
          "type" => "set_node",
          "id" => "tag",
          "field" => "description",
          "value" => "from the agent"
        })

      settle(ctx)

      assert eventually(fn ->
               has_element?(a, "#editing-draft-changes", "dev-agent") and
                 has_element?(a, "#editing-activity", "dev-agent")
             end)

      assert step(ctx, "tag")["description"] == "from the agent"
      assert render(a) =~ "from the agent"

      :ok = Session.leave(session, id)
      settle(ctx)

      assert eventually(fn ->
               not has_element?(a, "#editing-presence [data-editing-client]", "dev-agent")
             end)
    end
  end

  describe "the page's user's own assistant (spec 057)" do
    # A super admin whose assistant sidebar is open: their own assistant's
    # changes are reported in the sidebar, so the editor raises no toast
    # for them. Every other agent's still do.
    setup ctx do
      %{sam: create_user(%{name: "Sam", is_super_admin: true, current_tenant_id: ctx.tenant.id})}
    end

    defp sidebar_open(user, open?) do
      user
      |> Ash.Changeset.for_update(:update_assistant_preferences, %{assistant_sidebar_open: open?},
        actor: user
      )
      |> Ash.update!()
    end

    defp key_actor(user, key) do
      %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}
    end

    defp agent_sets_description(ctx, actor, value) do
      session = Sessions.lookup(ctx.key)
      {:ok, agent_id, snap} = Session.join(session, actor, lease: true)

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_meta", "field" => "description", "value" => value}],
          snap.rev
        )

      settle(ctx)
      agent_id
    end

    # A conversation key's metadata, as CachedApiKeyAuth leaves it.
    defp assistant(_user),
      do: %{role: :tenant_admin, name: "assistant:c1", conversation_id: Ecto.UUID.generate()}

    test "with the sidebar open, the own assistant's change flashes but raises no toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      agent_id = agent_sets_description(ctx, key_actor(sam, assistant(sam)), "from the assistant")
      _ = render(page)

      assert_push_event(page, "editing:flash", %{name: "Assistant for Sam"})
      refute_push_event(page, "notification", %{id: "editing-changed-" <> ^agent_id})
    end

    test "another agent of the same user still raises a toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      other = key_actor(sam, %{role: :tenant_admin, name: "dev-agent"})
      agent_id = agent_sets_description(ctx, other, "from the other agent")
      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "dev-agent changed the description"
      })
    end

    test "with the sidebar closed, the own assistant's change raises a toast", ctx do
      sam = sidebar_open(ctx.sam, false)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      agent_id = agent_sets_description(ctx, key_actor(sam, assistant(sam)), "from the assistant")
      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "Assistant for Sam changed the description"
      })
    end

    test "someone else's assistant raises a toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      ada = Ash.get!(AlterneraProxy.Accounts.User, ctx.ada_user.id, authorize?: false)

      agent_id =
        agent_sets_description(ctx, key_actor(ada, assistant(ada)), "from Ada's assistant")

      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "Assistant for Ada changed the description"
      })
    end
  end
end
