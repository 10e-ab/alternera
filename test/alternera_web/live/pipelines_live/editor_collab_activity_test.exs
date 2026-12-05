defmodule AlterneraWeb.PipelinesLive.EditorCollabActivityTest do
  @moduledoc """
  Two pipeline editors on one editing session (feature 055, phase 2):
  the Activity panel and its shorter list, Discard draft (which a log
  viewer does not have), and the live save check.

  The rest is in
  `AlterneraWeb.PipelinesLive.EditorCollabTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabChangesTest` and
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
  import AlterneraWeb.EditorCollabHelpers

  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.Editor

  # Cards of the steps, in Before.
  @tag_card "pipeline-step-before-0"
  @answer_card "pipeline-step-before-2"

  setup :setup_editor_collab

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
      id: "flow-parallel-#{ctx.pipeline.id}",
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
end
