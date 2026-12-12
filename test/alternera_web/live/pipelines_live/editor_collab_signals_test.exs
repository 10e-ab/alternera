defmodule AlterneraWeb.PipelinesLive.EditorCollabSignalsTest do
  @moduledoc """
  Two (and more) pipeline editors on one editing session (feature 055,
  phase 2): where presence shows when the step is out of sight (a folded
  section, card, container or branch, a subsection heading, a narrow
  header), that presence never moves the page, and the pointers and
  carets the `EditingFocus` hook sends.

  The rest is in
  `AlterneraWeb.PipelinesLive.EditorCollabTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabChangesTest` and
  `AlterneraWeb.PipelinesLive.EditorCollabActivityTest`; the four
  files share `AlterneraWeb.EditorCollabHelpers` and run side by side.
  Ada and Bob are tenant admins, Vic a log viewer.
  """

  # Each test's session is keyed by its own pipeline, and it carries its
  # opener's `$callers` (sandbox connection, gate override, settings-cache
  # instance), so the application's supervisor and registry are shared
  # without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraWeb.EditorCollabHelpers

  alias AlterneraWeb.PipelinesLive.Editor

  # Cards of the steps, in Before.
  @tag_card "pipeline-step-before-0"
  @script_card "pipeline-step-before-1"

  setup :setup_editor_collab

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
               "#pipeline-section-before-editing-inside [data-editing-participant]",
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
        id: "flow-parallel-#{ctx.pipeline.id}",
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

      assert has_element?(b, "##{choice_card}-editing-inside [data-editing-participant]", "Ada")
      # Ada is in a step of the choice, not in the choice itself.
      refute has_element?(b, "##{choice_card}-editing-participants")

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

      assert has_element?(b, "##{@tag_card}-meta-editing [data-editing-participant]", "Ada")
      refute has_element?(b, "##{@tag_card}-list-editing")
      refute has_element?(b, "##{@tag_card}-advanced-editing")
      # Nobody sees themselves there.
      refute has_element?(a, "##{@tag_card}-meta-editing")

      # The step's settings: the plugin's Configuration line (a Rewrite
      # step's is `<card>-list`).
      focus(a, "tag", "settings")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-list-editing [data-editing-participant]", "Ada")
      refute has_element?(b, "##{@tag_card}-meta-editing")

      focus(a, "tag", "on_error")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-advanced-editing [data-editing-participant]", "Ada")
      refute has_element?(b, "##{@tag_card}-list-editing")

      # In the step, in no field: the card only.
      focus(a, "tag", nil)
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{@tag_card}-editing-participants", "Ada")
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

      assert has_element?(b, "##{branch}-editing-inside [data-editing-participant]", "Ada")
      refute has_element?(b, "##{branch}-meta-editing")

      # The branch's own Id: its part header and its Id & description.
      eid = editing_node_of(b, "##{branch}-id")
      focus(a, eid, "step_id")
      settle(ctx)
      _ = render(b)

      assert has_element?(b, "##{branch}-editing-inside", "Ada")
      assert has_element?(b, "##{branch}-meta-editing [data-editing-participant]", "Ada")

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

      chips = "##{@tag_card}-editing-participants"
      assert has_element?(b, "#{chips}[data-editing-count='3']")
      assert b |> element(chips) |> render() |> count_matches(~r/data-editing-participant=/) == 1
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

      assert has_element?(b, "#{chips} [data-editing-participant]", "Ada")
      refute has_element?(b, "#{chips}-more")
    end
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
        participant_id: participant_id,
        name: "Ada",
        kind: :pointer,
        position: %{"node" => "tag", "field" => nil, "rx" => 0.5, "ry" => 0.25},
        color: "bg-" <> _
      })

      assert is_binary(participant_id)

      assert has_element?(
               b,
               "#editing-presence [data-editing-participant='#{participant_id}']",
               "Ada"
             )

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
      assert_push_event(a, "editing:participants", %{ids: [_, _]})
      assert has_element?(a, "#editing-cursors[phx-update='ignore']")

      GenServer.stop(b.pid)
      settle(ctx)
      render(a)
      assert_push_event(a, "editing:participants", %{ids: [_one]})
    end
  end
end
