defmodule AlterneraWeb.Components.SettingsPageComponentsTest do
  @moduledoc """
  The shared pieces of an edit-in-place settings page — the setting row, the
  save bar, the grouped side navigation, the stat line and the section-jump
  list. These pin the attributes and ids the pages, their CSS and their hooks
  depend on.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  import AlterneraWeb.Components.SettingRow
  import AlterneraWeb.Components.SaveBar
  import AlterneraWeb.Components.SideNav
  import AlterneraWeb.Components.StatLine
  import AlterneraWeb.Components.SectionJump

  defp doc(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()
  defp q(doc, selector), do: LazyHTML.query(doc, selector)
  defp attr(node, name), do: node |> LazyHTML.attribute(name) |> List.first()
  defp count(doc, selector), do: doc |> q(selector) |> Enum.count()
  defp text(node), do: node |> LazyHTML.text() |> String.trim()

  describe "setting_row" do
    test "marks the row changed only while its field is in the changed set" do
      assigns = %{changed: MapSet.new(["a"])}

      d =
        doc(~H"""
        <.setting_row id="row-a" field="a" changed={@changed} label="A" default="5">
          <input id="a" />
          <:help>Short help.</:help>
        </.setting_row>
        <.setting_row id="row-b" field="b" changed={@changed} label="B"><input id="b" /></.setting_row>
        """)

      assert attr(q(d, "#row-a"), "data-changed") != nil
      assert attr(q(d, "#row-b"), "data-changed") == nil
      assert text(q(d, "#row-a")) =~ "default 5"
      assert text(q(d, "#row-a")) =~ "Short help."
      assert count(d, "#row-b-more-toggle") == 0
    end

    test "a list of fields counts as changed when any of them is" do
      assert field_changed?(["x", "y"], ["y"])
      refute field_changed?(["x"], MapSet.new())
    end

    test "More folds the long text behind a toggle that the browser flips" do
      assigns = %{}

      d =
        doc(~H"""
        <.setting_row id="row" field="a" changed={[]} label="A">
          <input />
          <:help>One line.</:help>
          <:more>The long text.</:more>
        </.setting_row>
        """)

      toggle = q(d, "#row-more-toggle")
      assert attr(toggle, "aria-controls") == "row-more"
      assert attr(toggle, "aria-expanded") == "false"
      assert attr(toggle, "phx-click") =~ "toggle"
      assert attr(q(d, "#row-more"), "class") =~ "hidden"
      assert text(q(d, "#row-more")) == "The long text."
    end

    test "setting_check posts a hidden false before the box, unless disabled" do
      assigns = %{}

      d =
        doc(~H"""
        <.setting_check id="on" field="on" changed={[]} form_data={%{"on" => "true"}} label="On" />
        <.setting_check id="off" field="off" changed={[]} form_data={%{}} label="Off" disabled />
        """)

      assert count(d, ~s(input[type="hidden"][name="form[on]"][value="false"])) == 1
      assert attr(q(d, "#on"), "checked") != nil
      assert count(d, ~s(input[type="hidden"][name="form[off]"])) == 0
      assert attr(q(d, "#off"), "disabled") != nil
    end

    test "chip_group posts an empty value first and checks the selected chips" do
      assigns = %{}

      d =
        doc(~H"""
        <.chip_group
          id="protocols"
          field="protocols"
          changed={["protocols"]}
          label="Protocols"
          options={[{"http1", "HTTP/1.1"}, {"http2", "HTTP/2"}]}
          selected={["http2"]}
        />
        """)

      assert attr(q(d, "#protocols"), "data-changed") != nil
      inputs = q(d, ~s(input[name="form[protocols][]"]))
      assert Enum.map(inputs, &attr(&1, "value")) == ["", "http1", "http2"]
      assert count(d, ~s(input[value="http2"][checked])) == 1
      assert count(d, ~s(input[value="http1"][checked])) == 0
      assert attr(q(d, ~s([role="group"])), "aria-labelledby") == "protocols-label"
    end

    test "settings_section shows its error in a callout" do
      assigns = %{}

      d =
        doc(~H"""
        <.settings_section id="card" title="Card" error="Could not save" error_id="card-error">
          <p>Body</p>
        </.settings_section>
        """)

      assert text(q(d, "#card h3")) == "Card"
      assert text(q(d, "#card-error")) =~ "Could not save"
    end
  end

  describe "save_bar" do
    test "with nothing changed there is no bar and no guard" do
      assigns = %{}
      d = doc(~H|<div id="around"><.save_bar prefix="p" changed={0} discard="discard" /></div>|)

      assert count(d, "#around") == 1
      assert count(d, "#p-bar") == 0
      assert count(d, "#p-unsaved-guard") == 0
    end

    test "with changes to show, Review lists them; without, there is no Review" do
      assigns = %{}

      d =
        doc(~H"""
        <.save_bar
          prefix="p"
          changed={1}
          changes={[%{label: "Pool size", from: "16", to: "25"}]}
          discard="discard"
        />
        """)

      assert attr(q(d, "#p-review"), "class") =~ "hidden"
      assert attr(q(d, "#p-review-toggle"), "aria-controls") == "p-review"
      assert text(q(d, "#p-review tbody")) =~ ~r/Pool size\s+16\s+25/

      d = doc(~H|<.save_bar prefix="p" changed={1} discard="discard" />|)
      assert count(d, "#p-review-toggle") == 0

      # The question of leaving takes the toggle away, and the list with it.
      d =
        doc(~H"""
        <.save_bar
          prefix="p"
          changed={1}
          changes={[%{label: "Pool size", from: "16", to: "25"}]}
          leave_to="Privacy"
          discard="discard"
        />
        """)

      assert count(d, "#p-review") == 0
    end

    test "with changes: the guard is on, the bar sticks and counts" do
      assigns = %{}

      d =
        doc(~H"""
        <.save_bar prefix="p" changed={3} discard="discard" errors={["Pools"]} guard_message="Leave?" />
        """)

      guard = q(d, "#p-unsaved-guard")
      assert attr(guard, "phx-hook") == "UnsavedGuard"
      assert attr(guard, "data-message") == "Leave?"
      assert attr(q(d, "#p-bar"), "class") =~ "sticky"
      assert text(q(d, "#p-unsaved")) == "3 unsaved changes"
      assert attr(q(d, "#p-discard"), "phx-click") == "discard"
      assert attr(q(d, "#p-save"), "disabled") == nil
      assert text(q(d, "#p-bar-errors")) =~ "Not saved: Pools"
    end

    test "a pending leave asks first, in place of the counts" do
      assigns = %{}
      d = doc(~H|<.save_bar prefix="p" changed={1} discard="discard" leave_to="Members" />|)

      assert text(q(d, "#p-leave-question")) =~ "open Members?"
      assert attr(q(d, "#p-keep-editing"), "phx-click") == "keep_editing"
      assert attr(q(d, "#p-discard-leave"), "phx-click") == "discard_and_leave"
      assert count(d, "#p-save") == 0
    end

    test "unsaved_label/1" do
      assert unsaved_label(1) == "1 unsaved change"
      assert unsaved_label(2) == "2 unsaved changes"
    end
  end

  describe "side_nav" do
    test "groups the entries and marks the current one; each has an icon and its name as tooltip" do
      assigns = %{}

      d =
        doc(~H"""
        <.side_nav id="nav" active="b">
          <:tab id="a" label="Alpha" group="One" icon="hero-home" />
          <:tab id="b" label="Beta" group="One" icon="hero-home" count={4} />
          <:tab id="c" label="Gamma" group="Two" icon="hero-home" />
        </.side_nav>
        """)

      assert Enum.map(q(d, "#nav h2"), &text/1) == ["One", "Two"]
      assert attr(q(d, "#nav-b"), "aria-current") == "page"
      assert attr(q(d, "#nav-a"), "aria-current") == nil
      assert attr(q(d, "#nav-c"), "phx-click") == "switch_tab"
      assert attr(q(d, "#nav-c"), "phx-value-tab") == "c"
      assert text(q(d, "#nav-b")) =~ "4"

      assert attr(q(d, "#nav-c"), "title") == "Gamma"
      assert count(d, "#nav-c .hero-home") == 1
    end

    test "with groups, lists the open group's entries under its row" do
      groups = [
        %{id: "one", name: "One", icon: "hero-home"},
        %{id: "two", name: "Two", icon: "hero-beaker"},
        %{id: "none", name: "None", icon: "hero-lock-closed"}
      ]

      assigns = %{groups: groups}

      d =
        doc(~H"""
        <.side_nav id="nav" active="b" groups={@groups}>
          <:tab id="a" label="Alpha" group="One" icon="hero-home" />
          <:tab id="b" label="Beta" group="One" icon="hero-home" />
          <:tab id="c" label="Gamma" group="Two" icon="hero-home" />
        </.side_nav>
        """)

      assert attr(q(d, "#nav-group-one"), "aria-expanded") == "true"
      assert attr(q(d, "#nav-group-two"), "aria-expanded") == "false"
      assert attr(q(d, "#nav-group-two"), "phx-value-tab") == "c"
      assert count(d, "#nav-group-none") == 0

      assert count(d, "#nav-in-one:not([hidden]) #nav-b[aria-current=page]") == 1
      assert count(d, "#nav-in-two[hidden][data-palette-collapsed] #nav-c") == 1
    end
  end

  describe "stat_line" do
    test "renders links, buttons and plain text with separators between them" do
      assigns = %{}

      d =
        doc(~H"""
        <.stat_line id="stats">
          <:item id="s-link" navigate="/monitor">3 requests</:item>
          <:item id="s-btn" click="switch_tab" value="members">2 members</:item>
          <:item :if={false} id="s-gone">gone</:item>
          <:item id="s-text">5 tests</:item>
        </.stat_line>
        """)

      assert attr(q(d, "a#s-link"), "href") == "/monitor"
      assert attr(q(d, "button#s-btn"), "phx-value-tab") == "members"
      assert count(d, "span#s-text") == 1
      assert count(d, "#s-gone") == 0
      assert count(d, ~s(#stats span[aria-hidden="true"])) == 2
    end
  end

  describe "section_jump" do
    test "each entry scrolls its section into view, Delete in red" do
      assigns = %{}

      d =
        doc(~H"""
        <.section_jump id="jump">
          <:item id="jump-a" to="#a">A</:item>
          <:item id="jump-delete" to="#delete" danger>Delete</:item>
        </.section_jump>
        """)

      assert attr(q(d, "#jump"), "aria-label") == "Sections"
      click = attr(q(d, "#jump-a"), "phx-click")
      assert click =~ "alternera:scroll-into-view"
      assert click =~ "#a"
      assert attr(q(d, "#jump-delete"), "class") =~ "text-red-700"
      refute attr(q(d, "#jump-a"), "class") =~ "text-red-700"
    end
  end
end
