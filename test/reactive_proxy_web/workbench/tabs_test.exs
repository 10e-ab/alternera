defmodule ReactiveProxyWeb.Workbench.TabsTest do
  @moduledoc """
  The Workbench's tabs as plain data (`Workbench.Tabs`): opening, closing
  and selecting in one pane, and the panes: splitting (nested, up to
  four), moving a tab within and between panes, a pane's split collapsing
  when it empties, the dividers, the focused pane, the tabs drawn, and what
  a reload keeps and gives back (also from the two-pane copy).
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

  # What a reload gives back from `stored`, through JSON as the hook keeps it.
  defp round_trip(stored) do
    json = stored |> Jason.encode!() |> Jason.decode!()

    Tabs.restored(Enum.map(json["items"], &{tab(&1["key"]), &1["pane"]}), %{
      selected: json["selected"],
      minimised?: json["minimised"],
      pinned?: json["pinned"],
      layout: json["layout"],
      split: json["split"],
      focused: json["focused"],
      pane_selected: json["pane_selected"]
    })
  end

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

    test "needs two tabs in the focused pane" do
      one = with_tabs(["a"])
      assert Tabs.split(one, :right) == one

      split = with_tabs(["a", "b"]) |> Tabs.split(:right)
      refute Tabs.can_split?(split)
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

  describe "nested panes" do
    # a b c d e in one pane, then: split right (e to pane 1), focus back
    # and split down twice on the left.
    setup do
      %{state: with_tabs(["a", "b", "c", "d", "e"])}
    end

    test "splitting the right pane down nests a column beside the first", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)

      assert state.layout == {:right, 0.5, [0, {:down, 0.5, [1, 2]}]}
      assert pane_keys(state) == [["a", "b", "c"], ["e"], ["d"]]
      assert state.focused == 2
      assert state.selected == "d"
      assert state.split == :right
      assert Tabs.drawn(state) == ["d", "c", "e"]
    end

    test "four panes at most: a 2x2 grid, then no more splits", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)
        |> Tabs.focus(0)
        |> Tabs.split(:down)

      assert state.layout ==
               {:right, 0.5, [{:down, 0.5, [0, 1]}, {:down, 0.5, [2, 3]}]}

      assert pane_keys(state) == [["a", "b"], ["c"], ["e"], ["d"]]
      assert state.focused == 1
      assert keys(state) == ["a", "b", "c", "e", "d"]

      four = Tabs.focus(state, 0)
      refute Tabs.can_split?(four)
      assert Tabs.split(four, :right) == four
      assert length(Tabs.drawn(four)) == 4
    end

    test "a pane emptied goes and its sibling takes the split's place", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)

      # Pane 2 ("d") closes: the column collapses into pane 1.
      collapsed = Tabs.close(state, "d")
      assert collapsed.layout == {:right, 0.5, [0, 1]}
      assert pane_keys(collapsed) == [["a", "b", "c"], ["e"]]
      assert collapsed.focused == 1

      # Pane 0 emptied by drags: the column takes the root, renumbered.
      emptied =
        ["a", "b", "c"]
        |> Enum.reduce(Tabs.focus(state, 1), &Tabs.move_tab(&2, &1, 1, 0))

      assert emptied.layout == {:down, 0.5, [0, 1]}
      assert pane_keys(emptied) == [["c", "b", "a", "e"], ["d"]]
      assert emptied.focused == 0
      assert emptied.split == :down
    end

    test "the focused pane emptied gives the focus to its sibling's first pane",
         %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)
        |> Tabs.focus(0)
        |> Tabs.split(:down)
        |> Tabs.focus(2)

      # The right column (panes 2 and 3) loses pane 2: pane 3 takes its
      # place and the focus.
      state = Tabs.close(state, "e")
      assert state.layout == {:right, 0.5, [{:down, 0.5, [0, 1]}, 2]}
      assert state.focused == 2
      assert state.selected == "d"
    end

    test "a tab moves between panes that are not siblings", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)
        |> Tabs.focus(0)
        |> Tabs.split(:down)

      state = Tabs.move_tab(state, "a", 3, 1)
      assert pane_keys(state) == [["b"], ["c"], ["e"], ["d", "a"]]
      assert state.focused == 3
      assert state.selected == "a"
    end

    test "merging joins every pane in tree order", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)
        |> Tabs.unsplit()

      assert pane_keys(state) == [["a", "b", "c", "e", "d"]]
      assert state.layout == 0
      assert state.selected == "d"
      refute Tabs.split?(state)
    end

    test "a divider keeps its own ratio, within bounds", %{state: state} do
      state =
        state
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)

      state = state |> Tabs.resize([], 0.3) |> Tabs.resize([1], 0.99)
      assert state.layout == {:right, 0.3, [0, {:down, 0.85, [1, 2]}]}

      assert Tabs.resize(state, [0], 0.4) == state
      assert Tabs.resize(state, [1, 1], 0.4) == state
      assert Tabs.resize(state, [], "x") == state
    end

    test "of two editors in three panes only the focused one draws", %{state: _state} do
      state =
        Tabs.new()
        |> Tabs.open(tab("v1"))
        |> Tabs.open(tab("e1", OneAtATime))
        |> Tabs.open(tab("e2", OneAtATime))
        |> Tabs.split(:right)
        |> Tabs.focus(0)
        |> Tabs.split(:down)

      # Panes: ["v1"], ["e1"], ["e2"]; the focus on pane 1.
      assert pane_keys(state) == [["v1"], ["e1"], ["e2"]]
      assert Tabs.drawn(state) == ["e1", "v1"]
      assert state |> Tabs.focus(2) |> Tabs.drawn() == ["e2", "v1"]
      # The focus on the viewer: the first editor in tree order draws.
      assert state |> Tabs.focus(0) |> Tabs.drawn() == ["v1", "e1"]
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

    test "a nested layout and its ratios round trip" do
      state =
        with_tabs(["a", "b", "c", "d", "e"])
        |> Tabs.split(:right)
        |> Tabs.move_tab("d", 1, 0)
        |> Tabs.split(:down)
        |> Tabs.focus(0)
        |> Tabs.split(:down)
        |> Tabs.resize([], 0.4)
        |> Tabs.resize([1], 0.7)

      restored = state |> Tabs.to_storage() |> round_trip()

      assert restored.layout == state.layout
      assert pane_keys(restored) == pane_keys(state)
      assert restored.focused == state.focused
      assert restored.selected == state.selected
      assert Enum.map(restored.panes, & &1.selected) == Enum.map(state.panes, & &1.selected)
    end

    test "the two-pane copy comes back as a split of two, with its ratio" do
      restored =
        Tabs.restored([{tab("a"), 0}, {tab("b"), 1}, {tab("c"), 1}], %{
          selected: "b",
          split: "down",
          ratio: 0.3,
          focused: 1,
          pane_selected: ["a", "b"]
        })

      assert restored.layout == {:down, 0.3, [0, 1]}
      assert pane_keys(restored) == [["a"], ["b", "c"]]
      assert restored.focused == 1
      assert restored.selected == "b"
    end

    test "panes that come back empty go, and their splits collapse" do
      layout = %{
        "split" => "right",
        "ratio" => 0.6,
        "children" => [
          %{"split" => "down", "ratio" => 0.5, "children" => [0, 1]},
          %{"split" => "down", "ratio" => 0.5, "children" => [2, 3]}
        ]
      }

      # Panes 1 and 2 lost their tabs (no longer open).
      restored =
        Tabs.restored([{tab("a"), 0}, {tab("d"), 3}], %{
          layout: layout,
          focused: 2,
          selected: "x",
          pane_selected: ["a", nil, "x", "d"]
        })

      assert restored.layout == {:right, 0.6, [0, 1]}
      assert pane_keys(restored) == [["a"], ["d"]]
      assert restored.focused == 1
    end

    test "a malformed layout falls back on the split, else one pane" do
      for bad <- [
            %{"split" => "right", "children" => [0, 0]},
            %{"split" => "up", "children" => [0, 1]},
            %{"split" => "right", "children" => [0, 9]},
            "0",
            [0, 1]
          ] do
        restored =
          Tabs.restored([{tab("a"), 0}, {tab("b"), 1}, {tab("c"), 2}], %{
            layout: bad,
            selected: "a",
            focused: 3
          })

        assert restored.layout == 0
        assert pane_keys(restored) == [["a", "b", "c"]]
        assert restored.selected == "a"
      end

      with_split =
        Tabs.restored([{tab("a"), 0}, {tab("b"), 1}, {tab("c"), 2}], %{
          layout: %{"split" => "right"},
          split: "right",
          selected: "b",
          focused: 1
        })

      # Pane 2 is not in the two-pane layout: its tab goes in the first.
      assert with_split.layout == {:right, 0.5, [0, 1]}
      assert pane_keys(with_split) == [["a", "c"], ["b"]]
    end

    test "restored/4 is one pane" do
      restored = Tabs.restored([tab("a"), tab("b")], "b", false, false)
      assert pane_keys(restored) == [["a", "b"]]
      assert restored.selected == "b"
      assert restored.pinned?
    end
  end
end
