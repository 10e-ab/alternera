defmodule AlterneraWeb.PipelinesLive.EditorCollabTest do
  @moduledoc """
  Two (and three) pipeline editors on one editing session (feature 055,
  phase 2): who is here, edits that reach the others without a reload,
  who is in which step and field and who is typing in it (nothing is
  held: the last change wins), and watching: a log viewer always, a
  second editor without the `:collaborative_editing` gate.

  The rest is in
  `AlterneraWeb.PipelinesLive.EditorCollabChangesTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabActivityTest` and
  `AlterneraWeb.PipelinesLive.EditorCollabSignalsTest`; the four
  files share `AlterneraWeb.EditorCollabHelpers` and run side by side.
  Ada and Bob are tenant admins, Vic a log viewer.
  """

  # Each test's session is keyed by its own pipeline, and it carries its
  # opener's `$callers` (sandbox connection, gate override, settings-cache
  # instance), so the application's supervisor and registry are shared
  # without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ExUnit.CaptureLog
  import AlterneraWeb.EditorCollabHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.SystemActor

  # The cards of the three steps, in Before.
  @tag_card "pipeline-step-before-0"
  @script_card "pipeline-step-before-1"
  @answer_card "pipeline-step-before-2"

  setup :setup_editor_collab

  test "scenario 1: each is in the other's header; a rename and a label reach the other", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)
    settle(ctx)

    # Each header shows the others, never the viewer's own chip.
    assert has_element?(a, "#editing-presence [data-editing-participant]", "Bob")
    refute has_element?(a, "#editing-presence [data-editing-participant]", "Ada")
    assert has_element?(b, "#editing-presence [data-editing-participant]", "Ada")
    refute has_element?(b, "#editing-presence [data-editing-participant]", "Bob")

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

    assert has_element?(b, "#editing-in-tag-description [data-editing-participant]", "Ada")
    refute has_element?(b, "#editing-in-tag-description [data-editing-typing]")
    assert has_element?(b, "##{@tag_card}-editing-participants [data-editing-participant]", "Ada")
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
    assert has_element?(b, "#editing-in-script-1-settings [data-editing-participant]", "Ada")
    assert has_element?(b, "##{@script_card}-editing-participants", "Ada")
    refute has_element?(b, "##{@script_card}-step-settings[disabled]")
    refute has_element?(b, "##{@tag_card}-editing-participants")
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

    assert has_element?(b, "#editing-in-meta-over_limit [data-editing-participant]", "Ada")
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

    assert has_element?(b, "#editing-in-meta-failure_log_level [data-editing-participant]", "Ada")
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
    assert has_element?(b, "##{@tag_card}-editing-participants", "is typing")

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

  test "focus chips: a click anywhere in a step shows on its card, until elsewhere", ctx do
    a = open(ctx.ada, ctx)
    b = open(ctx.bob, ctx)

    # Not in a field: what the hook sends for a click in the card.
    a |> element("#pipeline-editor-form") |> render_hook("editing_focus", %{"node" => "answer"})
    settle(ctx)

    assert has_element?(
             b,
             "##{@answer_card}-editing-participants [data-editing-participant]",
             "Ada"
           )

    assert has_element?(b, "##{@answer_card}[data-editing-others]")
    refute has_element?(b, "##{@tag_card}-editing-participants")
    refute has_element?(b, "##{@tag_card}[data-editing-others]")
    # Nobody's own focus is shown back to them.
    refute has_element?(a, "##{@answer_card}-editing-participants")
    refute has_element?(a, "##{@answer_card}[data-editing-others]")

    # Out of a field into the rest of its step: still in the step.
    focus(a, "tag", "description")
    settle(ctx)
    assert has_element?(b, "#editing-in-tag-description", "Ada")
    focus(a, "tag", nil)
    settle(ctx)
    refute has_element?(b, "#editing-in-tag-description")
    assert has_element?(b, "##{@tag_card}-editing-participants", "Ada")
    refute has_element?(b, "##{@answer_card}-editing-participants")

    blur(a)
    settle(ctx)
    refute has_element?(b, "##{@tag_card}-editing-participants")
    refute has_element?(b, "[data-editing-others]")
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
    # The Lua editor reads this; a disabled fieldset does not stop CodeMirror.
    assert has_element?(b, "##{@script_card}-source[data-read-only='true']")
    assert has_element?(a, "##{@script_card}-source[data-read-only='false']")

    log = capture_log(fn -> push_description(b, @tag_card, "from bob") end)
    assert log =~ "refused set_step_description: watching"
    assert step(ctx, "tag")["description"] in [nil, ""]

    # Ada's page goes away (a closed browser tab), and with it her participant.
    Process.flag(:trap_exit, true)
    ref = Process.monitor(a.pid)
    Process.exit(a.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _pid, :killed}
    settle(ctx)

    # The session tells Bob's page, and the page its editor (a
    # `send_update`): the button can still be on its way after the settle.
    assert eventually(fn -> has_element?(b, "#editing-start-editing") end)
    b |> element("#editing-start-editing") |> render_click()
    refute has_element?(b, "#editing-watching")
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
    assert has_element?(c, "#editing-presence [data-editing-participant]", "Ada")
    assert has_element?(c, "#editing-presence [data-editing-participant]", "Bob")
    assert has_element?(a, "#editing-presence [data-editing-mode='watch']", "Vic")
    assert has_element?(b, "#editing-presence [data-editing-mode='watch']", "Vic")
    refute has_element?(a, "#editing-presence [data-editing-mode='watch']", "Bob")

    type_description(a, @tag_card, "seen by vic")
    settle(ctx)
    assert c |> element("##{@tag_card}-description") |> render() =~ "seen by vic"
  end
end
