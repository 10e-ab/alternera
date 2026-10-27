defmodule ReactiveProxyWeb.Workbench.TabsTest do
  @moduledoc """
  The Workbench's tabs as plain data (`Workbench.Tabs`): opening, closing
  and selecting in one pane, and the two panes: splitting, moving a tab
  within and between panes, the split closing when a pane empties, the
  focused pane, the tabs drawn, and what a reload keeps and gives back.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.Workbench.Tabs

  # An item type that pins nothing and draws as often as asked.
  defmodule Viewer do
    def title(state), do: "Viewer #{state}"
  end

  # An item type of which one tab is drawn at a time (an editor).
  defmodule OneAtATime do
    def title(state), do: "Editor #{state}"
    def drawn_once?, do: true
  end

  defp tab(key, type \\ Viewer),
    do: %{key: key, type: type, tenant_id: "t", title: key, state: key}

  defp with_tabs(keys), do: Enum.reduce(keys, Tabs.new(), &Tabs.open(&2, tab(&1)))

  defp keys(state), do: Enum.map(state.tabs, & &1.key)
  defp pane_keys(state), do: Enum.map(state.panes, & &1.keys)

  describe "one pane" do
    test "a new tab goes in after the selected one and is selected" do
      state = with_tabs(["a", "b"]) |> Tabs.select("a") |> Tabs.open(tab("c"))

      assert keys(state) == ["a", "c", "b"]
      assert state.selected == "c"
      refute Tabs.split?(state)
    end

    test "closing selects the right neighbour, else the left; the last empties it" do
      state = with_tabs(["a", "b", "c"]) |> Tabs.select("b") |> Tabs.close("b")
      assert state.selected == "c"
      assert state |> Tabs.close("c") |> Map.fetch!(:selected) == "a"
      assert state |> Tabs.close("a") |> Tabs.close("c") |> Tabs.empty?()
    end

    test "draws the selected tab, nothing while minimised" do
      state = with_tabs(["a", "b"])
      assert Tabs.drawn(state) == ["b"]
      assert Tabs.drawn(Tabs.minimise(state)) == []
    end
  end

  describe "splitting" do
    test "right or down moves the selected tab into a second pane, which takes the focus" do
      for orientation <- [:right, :down] do
        state = with_tabs(["a", "b", "c"]) |> Tabs.select("b") |> Tabs.split(orientation)

        assert state.split == orientation
        assert pane_keys(state) == [["a", "c"], ["b"]]
        assert Enum.map(state.panes, & &1.selected) == ["c", "b"]
        assert state.focused == 1
        assert state.selected == "b"
        assert keys(state) == ["a", "c", "b"]
        assert Tabs.drawn(state) == ["b", "c"]
      end
    end

    test "needs two tabs and no split yet" do
      one = with_tabs(["a"])
      assert Tabs.split(one, :right) == one

      split = with_tabs(["a", "b"]) |> Tabs.split(:right)
      assert Tabs.split(split, :down) == split
    end

    test "merging puts the second pane's tabs after the first's" do
      state =
        with_tabs(["a", "b", "c"])
        |> Tabs.select("a")
        |> Tabs.split(:right)
        |> Tabs.focus(0)
        |> Tabs.unsplit()

      refute Tabs.split?(state)
      assert pane_keys(state) == [["b", "c", "a"]]
      assert state.selected == "b"
      assert state.focused == 0
    end
  end

  describe "the focused pane" do
    setup do
      %{state: with_tabs(["a", "b", "c"]) |> Tabs.split(:right)}
    end

    test "a new tab opens there, after its selected tab", %{state: state} do
      state = state |> Tabs.focus(0) |> Tabs.open(tab("d"))
      assert pane_keys(state) == [["a", "b", "d"], ["c"]]
      assert state.selected == "d"

      state = state |> Tabs.focus(1) |> Tabs.open(tab("e"))
      assert pane_keys(state) == [["a", "b", "d"], ["c", "e"]]
    end

    test "opening an open tab selects it in its pane, which takes the focus",
         %{state: state} do
      state = state |> Tabs.open(tab("a"))
      assert state.focused == 0
      assert state.selected == "a"
      assert pane_keys(state) == [["a", "b"], ["c"]]
    end

    test "selecting a tab of the other pane focuses it", %{state: state} do
      state = Tabs.select(state, "a")
      assert state.focused == 0
      assert Tabs.drawn(state) == ["a", "c"]
    end

    test "a pane that is not there is not focused", %{state: state} do
      assert Tabs.focus(state, 2) == state
    end
  end

  describe "moving a tab" do
    setup do
      %{state: with_tabs(["a", "b", "c", "d"]) |> Tabs.split(:right)}
    end

    test "within its pane reorders it and selects it", %{state: state} do
      state = Tabs.move_tab(state, "a", 0, 2)
      assert pane_keys(state) == [["b", "c", "a"], ["d"]]
      assert state.selected == "a"
      assert state.focused == 0
    end

    test "to the other pane moves it there at the index, selected, that pane focused",
         %{state: state} do
      state = Tabs.move_tab(state, "b", 1, 0)
      assert pane_keys(state) == [["a", "c"], ["b", "d"]]
      assert state.focused == 1
      assert state.selected == "b"
      assert keys(state) == ["a", "c", "b", "d"]
    end

    test "an index past the end goes to the end", %{state: state} do
      assert state |> Tabs.move_tab("a", 1, 99) |> pane_keys() == [["b", "c"], ["d", "a"]]
    end

    test "the last tab of a pane dragged away closes the split", %{state: state} do
      state = Tabs.move_tab(state, "d", 0, 1)
      refute Tabs.split?(state)
      assert pane_keys(state) == [["a", "d", "b", "c"]]
      assert state.selected == "d"
      assert state.focused == 0
    end

    test "an unknown key or pane changes nothing", %{state: state} do
      assert Tabs.move_tab(state, "x", 0, 0) == state
      assert Tabs.move_tab(state, "a", 2, 0) == state
    end
  end

  describe "closing with two panes" do
    test "the last tab of a pane closes the split; the other pane has the frame" do
      state = with_tabs(["a", "b", "c"]) |> Tabs.split(:down) |> Tabs.close("c")

      refute Tabs.split?(state)
      assert pane_keys(state) == [["a", "b"]]
      assert state.selected == "b"
      assert state.focused == 0
    end

    test "closing in the unfocused pane keeps the focus where it is" do
      state =
        with_tabs(["a", "b", "c"]) |> Tabs.split(:right) |> Tabs.focus(1) |> Tabs.close("a")

      assert pane_keys(state) == [["b"], ["c"]]
      assert state.focused == 1
      assert state.selected == "c"
    end

    test "the focused pane emptied gives the focus to the other" do
      state = with_tabs(["a", "b", "c"]) |> Tabs.split(:right) |> Tabs.close("c")
      assert state.focused == 0
      assert state.selected == "b"
    end
  end

  describe "the tabs drawn" do
    test "two of a type drawn once: only the focused pane's" do
      state =
        Tabs.new()
        |> Tabs.open(tab("e1", OneAtATime))
        |> Tabs.open(tab("e2", OneAtATime))
        |> Tabs.split(:right)

      assert Tabs.drawn(state) == ["e2"]
      assert state |> Tabs.focus(0) |> Tabs.drawn() == ["e1"]
    end

    test "one of each type: both" do
      state =
        Tabs.new()
        |> Tabs.open(tab("e1", OneAtATime))
        |> Tabs.open(tab("v1"))
        |> Tabs.split(:right)

      assert Tabs.drawn(state) == ["v1", "e1"]
    end
  end

  test "rekey keeps the tab's pane and selection" do
    state = with_tabs(["a", "b", "c"]) |> Tabs.split(:right) |> Tabs.rekey("c", "z")
    assert pane_keys(state) == [["a", "b"], ["z"]]
    assert state.selected == "z"
  end

  describe "a reload" do
    test "to_storage and restored give back the panes, the selections and the focus" do
      state =
        with_tabs(["a", "b", "c", "d"])
        |> Tabs.select("b")
        |> Tabs.split(:down)
        |> Tabs.move_tab("d", 1, 1)
        |> Tabs.select("a")

      stored = Tabs.to_storage(state)

      assert stored.split == "down"
      assert stored.focused == 0
      assert stored.pane_selected == ["a", "d"]

      assert Enum.map(stored.items, &{&1.key, &1.pane}) == [
               {"a", 0},
               {"c", 0},
               {"b", 1},
               {"d", 1}
             ]

      # The hook hands the copy back as JSON.
      json = stored |> Jason.encode!() |> Jason.decode!()

      restored =
        Tabs.restored(Enum.map(json["items"], &{tab(&1["key"]), &1["pane"]}), %{
          selected: json["selected"],
          minimised?: json["minimised"],
          pinned?: json["pinned"],
          split: json["split"],
          focused: json["focused"],
          pane_selected: json["pane_selected"]
        })

      assert pane_keys(restored) == pane_keys(state)
      assert restored.split == :down
      assert restored.focused == 0
      assert restored.selected == "a"
      assert Enum.map(restored.panes, & &1.selected) == ["a", "d"]
    end

    test "a split whose second pane does not come back is one pane" do
      restored =
        Tabs.restored([{tab("a"), 0}, {tab("b"), 0}], %{
          selected: "b",
          split: "right",
          focused: 1,
          pane_selected: ["a", "x"]
        })

      refute Tabs.split?(restored)
      assert pane_keys(restored) == [["a", "b"]]
      assert restored.selected == "b"
      assert restored.focused == 0
    end

    test "restored/4 is one pane" do
      restored = Tabs.restored([tab("a"), tab("b")], "b", false, false)
      assert pane_keys(restored) == [["a", "b"]]
      assert restored.selected == "b"
      assert restored.pinned?
    end
  end
end
