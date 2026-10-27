defmodule ReactiveProxyWeb.Workbench.Tabs do
  @moduledoc """
  The Workbench's tabs as plain data, and the moves on them
  (`ReactiveProxyWeb.WorkbenchLive` holds one of these in its assigns).

  A tab is `%{key, type, tenant_id, title, state}`: `key` names the thing
  shown (`"trace:<exchange id>"`), `type` the item module that loads and
  draws it, `state` what that module loaded. The moves follow a browser's
  tabs rather than today's stack of dialogs:

    * opening a key that is open selects it where it is; a new one goes in
      after the selected tab and is selected. Either restores a minimised
      Workbench.
    * closing a tab selects its neighbour, the one to the right, else the
      one to the left; closing the last empties the Workbench.
    * Close all empties it.
    * minimising hides it with every tab kept; restoring shows it again.
    * a second tab, or an editor's tab (`Item.pins_frame?/0`), pins the
      frame (`pinned?`): from then until the Workbench is empty again its
      top-left corner stays where the frame was when that tab opened
      (`reactive_modal`'s `pin`), through switches, closes down to one
      tab, minimising and a reload; with an editor's tab open it is the
      top of the window (`at_top?/1`). A lone viewer's frame is centred, as
      any dialog.

  ## Panes

  The tabs sit in up to four panes (`@max_panes`), laid out as a tree
  (`layout`): a leaf is a pane's index in `panes`, a node is a split,
  `{:right | :down, ratio, [first, second]}`, side by side (`:right`) or
  stacked (`:down`), the first child's share of the node being `ratio`
  (the divider). `panes` lists the panes in tree order (depth first, the
  first child before the second), so a pane's index is its place in that
  order. Each pane has its own tabs (`%{keys, selected}`) and its own
  selected tab, and every pane's selected tab is drawn (`drawn/1`). A tab
  is in one pane only. One pane has the focus (`focused`, the one the user
  last worked in): a tab opens there, and Close, Escape and the close
  question act on its selected tab, which is also `selected`. `tabs` lists
  every tab in tree order, so a tab's place in it names the tab across the
  panes. `split` is the root's orientation (nil with one pane).

    * splitting (`split/2`, the focused pane with two tabs or more, fewer
      than four panes) moves the focused pane's selected tab into a new
      pane beside it or below it: the pane's leaf becomes a split of the
      two at half and half, and the new pane takes the focus;
    * a tab dragged within its pane moves there; dragged to another pane
      it moves into it, is selected there and the pane takes the focus
      (`move_tab/4`);
    * a pane that loses its last tab (closed or dragged away) goes, and
      its sibling takes the place of their split (the focus, when it was
      the gone pane's, goes to the sibling's first pane); with one pane
      left there is no split. Merging (`unsplit/1`) puts every pane's tabs
      in one, in tree order;
    * a divider moved (`resize/3`) changes its node's ratio, kept within
      `@min_ratio`..`@max_ratio`.
  """

  alias ReactiveProxyWeb.Workbench.Item

  @type tab :: %{
          key: String.t(),
          type: module(),
          tenant_id: String.t() | nil,
          title: String.t(),
          state: term()
        }

  @type pane :: %{keys: [String.t()], selected: String.t() | nil}

  @type orientation :: :right | :down

  @type split :: nil | orientation()

  @typedoc "A pane's index in `panes`, or a split of two layouts."
  @type layout :: non_neg_integer() | {orientation(), float(), [layout()]}

  @type t :: %{
          tabs: [tab()],
          panes: [pane()],
          layout: layout(),
          split: split(),
          focused: non_neg_integer(),
          selected: String.t() | nil,
          minimised?: boolean(),
          pinned?: boolean()
        }

  @max_panes 4
  @min_ratio 0.15
  @max_ratio 0.85
  @default_ratio 0.5

  @doc "No tabs."
  @spec new() :: t()
  def new do
    %{
      tabs: [],
      panes: [empty_pane()],
      layout: 0,
      split: nil,
      focused: 0,
      selected: nil,
      minimised?: false,
      pinned?: false
    }
  end

  defp empty_pane, do: %{keys: [], selected: nil}

  @doc "How many panes there can be at most."
  @spec max_panes() :: pos_integer()
  def max_panes, do: @max_panes

  @doc "Whether there is nothing to show."
  @spec empty?(t()) :: boolean()
  def empty?(%{tabs: tabs}), do: tabs == []

  @doc "Whether `key` is open."
  @spec open?(t(), String.t()) :: boolean()
  def open?(%{tabs: tabs}, key), do: Enum.any?(tabs, &(&1.key == key))

  @doc "The selected tab of the focused pane, or nil."
  @spec selected(t()) :: tab() | nil
  def selected(%{tabs: tabs, selected: key}), do: Enum.find(tabs, &(&1.key == key))

  @doc "Whether the tabs are in more than one pane."
  @spec split?(t()) :: boolean()
  def split?(%{panes: panes}), do: length(panes) > 1

  @doc """
  Whether the focused pane can be split (`split/2`): it has two tabs or
  more, and there are fewer than `max_panes/0` panes.
  """
  @spec can_split?(t()) :: boolean()
  def can_split?(%{panes: panes, focused: focused}) do
    length(panes) < @max_panes and
      length(panes |> Enum.at(focused, empty_pane()) |> Map.fetch!(:keys)) > 1
  end

  @doc "The index of the pane `key` is in, or nil."
  @spec pane_of(t(), String.t()) :: non_neg_integer() | nil
  def pane_of(%{panes: panes}, key), do: Enum.find_index(panes, &(key in &1.keys))

  @doc "The tabs of pane `index`, in their order, each with its place in `tabs`."
  @spec pane_tabs(t(), non_neg_integer()) :: [{tab(), non_neg_integer()}]
  def pane_tabs(%{tabs: tabs, panes: panes}, index) do
    keys = panes |> Enum.at(index, empty_pane()) |> Map.fetch!(:keys)

    tabs
    |> Enum.with_index()
    |> Enum.filter(fn {tab, _place} -> tab.key in keys end)
  end

  @doc """
  Opens `tab`: selects it in its pane when its key is open (that pane takes
  the focus), else inserts it in the focused pane after that pane's
  selected tab (at the end when none is) and selects it. Restores a
  minimised Workbench either way.
  """
  @spec open(t(), tab()) :: t()
  def open(state, %{key: key} = tab) do
    if open?(state, key) do
      state |> select(key) |> restore()
    else
      panes =
        List.update_at(state.panes, state.focused, fn pane ->
          index =
            case Enum.find_index(pane.keys, &(&1 == pane.selected)) do
              nil -> length(pane.keys)
              selected -> selected + 1
            end

          %{pane | keys: List.insert_at(pane.keys, index, key), selected: key}
        end)

      tabs = state.tabs ++ [tab]

      %{state | tabs: tabs, panes: panes, minimised?: false, pinned?: pinned?(state, tabs)}
      |> sync()
    end
  end

  # Pinned from the second tab on, or from an editor's first, until there
  # are none.
  defp pinned?(_state, []), do: false

  defp pinned?(state, tabs),
    do: Map.get(state, :pinned?, false) or length(tabs) > 1 or Enum.any?(tabs, &pins_frame?/1)

  @doc """
  Whether an editor's tab is open (`Item.pins_frame?/0`): the frame then
  sits at the top of the window rather than at a viewer's corner, so the
  editor gets the height.
  """
  @spec at_top?(t()) :: boolean()
  def at_top?(%{tabs: tabs}), do: Enum.any?(tabs, &pins_frame?/1)

  defp pins_frame?(%{type: type}) when is_atom(type),
    do: Item.implements?(type, :pins_frame?, 0) and type.pins_frame?()

  defp pins_frame?(_tab), do: false

  @doc """
  Selects `key` in its pane, which takes the focus; a key that is not open
  changes nothing.
  """
  @spec select(t(), String.t()) :: t()
  def select(state, key) do
    case pane_of(state, key) do
      nil ->
        state

      index ->
        panes = List.update_at(state.panes, index, &%{&1 | selected: key})
        sync(%{state | panes: panes, focused: index})
    end
  end

  @doc "Gives pane `index` the focus; a pane that is not there changes nothing."
  @spec focus(t(), non_neg_integer()) :: t()
  def focus(state, index) when is_integer(index) and index >= 0 do
    if index < length(state.panes), do: sync(%{state | focused: index}), else: state
  end

  def focus(state, _index), do: state

  @doc """
  Closes `key`. When it was its pane's selected tab, the one to its right
  is selected, else the one to its left. A pane left with no tab goes, its
  sibling taking their split's place; when it was the last tab, the
  Workbench is empty (and no longer minimised).
  """
  @spec close(t(), String.t()) :: t()
  def close(state, key) do
    case pane_of(state, key) do
      nil ->
        state

      index ->
        tabs = Enum.reject(state.tabs, &(&1.key == key))

        if tabs == [] do
          new()
        else
          panes = List.update_at(state.panes, index, &remove_key(&1, key))

          sync(%{state | tabs: tabs, panes: panes, pinned?: pinned?(state, tabs)})
        end
    end
  end

  # `key` out of `pane`; its neighbour is selected when it was.
  defp remove_key(%{keys: keys} = pane, key) do
    index = Enum.find_index(keys, &(&1 == key))
    keys = List.delete(keys, key)

    selected =
      cond do
        keys == [] -> nil
        pane.selected != key -> pane.selected
        index < length(keys) -> Enum.at(keys, index)
        true -> List.last(keys)
      end

    %{pane | keys: keys, selected: selected}
  end

  @doc "Closes every tab."
  @spec close_all(t()) :: t()
  def close_all(_state), do: new()

  @doc "Hides the Workbench, keeping its tabs. An empty one stays as it is."
  @spec minimise(t()) :: t()
  def minimise(%{tabs: []} = state), do: state
  def minimise(state), do: %{state | minimised?: true}

  @doc "Shows a minimised Workbench again."
  @spec restore(t()) :: t()
  def restore(state), do: %{state | minimised?: false}

  @doc """
  Splits the focused pane in two, `:right` (side by side) or `:down`
  (stacked): its selected tab moves into a new pane beside it or below it,
  which takes the focus, and the pane selects that tab's neighbour. The
  pane's leaf in the layout becomes a split of the two at half and half.
  Needs `can_split?/1`; otherwise nothing changes.
  """
  @spec split(t(), orientation()) :: t()
  def split(%{selected: key} = state, orientation)
      when orientation in [:right, :down] and is_binary(key) do
    if can_split?(state) do
      new_index = length(state.panes)
      focused = state.focused

      panes =
        state.panes
        |> List.update_at(focused, &remove_key(&1, key))
        |> Kernel.++([%{keys: [key], selected: key}])

      layout =
        replace_leaf(state.layout, focused, {orientation, @default_ratio, [focused, new_index]})

      sync(%{state | panes: panes, layout: layout, focused: new_index})
    else
      state
    end
  end

  def split(state, _orientation), do: state

  @doc """
  Merges every pane into one: their tabs in tree order, the focused pane's
  selected tab selected.
  """
  @spec unsplit(t()) :: t()
  def unsplit(%{panes: [_one]} = state), do: state

  def unsplit(state) do
    pane = %{keys: Enum.flat_map(state.panes, & &1.keys), selected: state.selected}
    sync(%{state | panes: [pane], layout: 0, focused: 0})
  end

  @doc """
  Gives the split at `path` (the children taken from the root, `0` the
  first and `1` the second; `[]` the root) the ratio `ratio`, its first
  child's share, kept within bounds. A path that names no split, or a
  ratio that is not a number, changes nothing.
  """
  @spec resize(t(), [0 | 1], number()) :: t()
  def resize(state, path, ratio) when is_list(path) and is_number(ratio) do
    case update_node(state.layout, path, normalize_ratio(ratio)) do
      {:ok, layout} -> %{state | layout: layout}
      :error -> state
    end
  end

  def resize(state, _path, _ratio), do: state

  defp update_node({orientation, _ratio, children}, [], ratio),
    do: {:ok, {orientation, ratio, children}}

  defp update_node({orientation, own, children}, [index | rest], ratio) when index in [0, 1] do
    with {:ok, child} <- update_node(Enum.at(children, index), rest, ratio) do
      {:ok, {orientation, own, List.replace_at(children, index, child)}}
    end
  end

  defp update_node(_layout, _path, _ratio), do: :error

  @doc "A divider's ratio as kept: rounded to three decimals, within bounds."
  @spec normalize_ratio(number()) :: float()
  def normalize_ratio(ratio) when is_number(ratio) do
    ratio |> max(@min_ratio) |> min(@max_ratio) |> Kernel.*(1.0) |> Float.round(3)
  end

  # `layout` with leaf `index` replaced by `replacement`.
  defp replace_leaf(index, index, replacement), do: replacement
  defp replace_leaf(leaf, _index, _replacement) when is_integer(leaf), do: leaf

  defp replace_leaf({orientation, ratio, children}, index, replacement),
    do: {orientation, ratio, Enum.map(children, &replace_leaf(&1, index, replacement))}

  @doc "The pane indexes of `layout`'s leaves, in tree order."
  @spec leaves(layout()) :: [non_neg_integer()]
  def leaves(leaf) when is_integer(leaf), do: [leaf]
  def leaves({_orientation, _ratio, children}), do: Enum.flat_map(children, &leaves/1)

  @doc """
  Moves tab `key` into pane `to` at `index` (its place among that pane's
  tabs without it, clamped to them): a reorder within its pane, or a move
  into another one. It is selected there and that pane takes the focus;
  the pane it left selects a neighbour, and goes when it is left with no
  tab (`sync/1`). A key that is not open, or a pane that is not there,
  changes nothing.
  """
  @spec move_tab(t(), String.t(), non_neg_integer(), non_neg_integer()) :: t()
  def move_tab(state, key, to, index)
      when is_integer(to) and to >= 0 and is_integer(index) do
    from = pane_of(state, key)

    if is_nil(from) or to >= length(state.panes) do
      state
    else
      panes =
        state.panes
        |> List.update_at(from, &remove_key(&1, key))
        |> List.update_at(to, fn pane ->
          at = index |> max(0) |> min(length(pane.keys))
          %{pane | keys: List.insert_at(pane.keys, at, key), selected: key}
        end)

      sync(%{state | panes: panes, focused: to})
    end
  end

  def move_tab(state, _key, _to, _index), do: state

  @doc """
  Gives tab `old` the key `new`, in place: its position stays, and so does
  the selection when it was selected. When `new` is open already, `old`
  closes and `new` is selected instead.
  """
  @spec rekey(t(), String.t(), String.t()) :: t()
  def rekey(state, old, new) when old == new, do: state

  def rekey(state, old, new) do
    cond do
      not open?(state, old) ->
        state

      open?(state, new) ->
        state |> close(old) |> select(new)

      true ->
        tabs =
          Enum.map(state.tabs, fn tab -> if tab.key == old, do: %{tab | key: new}, else: tab end)

        swap = fn key -> if key == old, do: new, else: key end

        panes =
          Enum.map(state.panes, fn pane ->
            %{pane | keys: Enum.map(pane.keys, swap), selected: swap.(pane.selected)}
          end)

        sync(%{state | tabs: tabs, panes: panes})
    end
  end

  # The invariants after a move: a pane with no tab goes and its sibling
  # takes their split's place (`prune/3`); the panes are numbered in tree
  # order; the focus stays on its pane, else (its pane gone) goes to the
  # first pane of the sibling that took its place; each pane's selected
  # key is one of its own; `tabs` follows the panes' order; `split` is the
  # root's orientation and `selected` the focused pane's.
  defp sync(state) do
    {layout, focus} =
      case prune(state.layout, state.panes, state.focused) do
        {nil, _focus} -> {0, nil}
        pruned -> pruned
      end

    order = leaves(layout)

    panes =
      case Enum.map(order, &Enum.at(state.panes, &1, empty_pane())) do
        [] -> [empty_pane()]
        panes -> panes
      end

    renumber = order |> Enum.with_index() |> Map.new()
    layout = relabel(layout, renumber)
    focused = Map.get(renumber, focus, 0)

    panes =
      Enum.map(panes, fn pane ->
        if pane.selected in pane.keys, do: pane, else: %{pane | selected: List.first(pane.keys)}
      end)

    tab_order = panes |> Enum.flat_map(& &1.keys) |> Enum.with_index() |> Map.new()
    tabs = Enum.sort_by(state.tabs, &Map.get(tab_order, &1.key, map_size(tab_order)))

    %{
      state
      | tabs: tabs,
        panes: panes,
        layout: layout,
        split: root_orientation(layout),
        focused: focused,
        selected: Enum.at(panes, focused).selected
    }
  end

  defp root_orientation({orientation, _ratio, _children}), do: orientation
  defp root_orientation(_leaf), do: nil

  # `layout` without its empty panes: a split that loses a child is
  # replaced by the other. Gives the layout (nil when no pane is left) and
  # the pane to focus within it: `focused` when it is still there, the
  # first pane of the sibling that took a gone focused pane's place, nil
  # when the focused pane was never in this part, `:lost` when it went with
  # all of this part.
  defp prune(leaf, panes, focused) when is_integer(leaf) do
    case Enum.at(panes, leaf) do
      %{keys: [_ | _]} -> {leaf, if(leaf == focused, do: leaf)}
      _empty -> {nil, if(leaf == focused, do: :lost)}
    end
  end

  defp prune({orientation, ratio, [first, second]}, panes, focused) do
    {kept_first, focus_first} = prune(first, panes, focused)
    {kept_second, focus_second} = prune(second, panes, focused)

    case {kept_first, kept_second} do
      {nil, nil} -> {nil, focus_first || focus_second}
      {nil, kept} -> {kept, take_focus(focus_first, focus_second, kept)}
      {kept, nil} -> {kept, take_focus(focus_second, focus_first, kept)}
      _both -> {{orientation, ratio, [kept_first, kept_second]}, focus_first || focus_second}
    end
  end

  defp take_focus(:lost, _kept_focus, kept), do: kept |> leaves() |> List.first()
  defp take_focus(_gone_focus, kept_focus, _kept), do: kept_focus

  defp relabel(leaf, renumber) when is_integer(leaf), do: Map.fetch!(renumber, leaf)

  defp relabel({orientation, ratio, children}, renumber),
    do: {orientation, ratio, Enum.map(children, &relabel(&1, renumber))}

  defp storage_key(%{type: module, state: item_state, key: key}) do
    if Item.implements?(module, :storage_key, 1),
      do: module.storage_key(item_state),
      else: key
  end

  @doc "The tab of `key`, or nil."
  @spec get(t(), String.t()) :: tab() | nil
  def get(%{tabs: tabs}, key), do: Enum.find(tabs, &(&1.key == key))

  @doc "The key of the focused pane's tab that is drawn: its selected one, unless minimised."
  @spec shown(t()) :: String.t() | nil
  def shown(%{minimised?: true}), do: nil
  def shown(%{selected: key}), do: key

  @doc """
  The keys of the tabs that are drawn, the focused pane's first, then the
  others in tree order: each pane's selected tab, none while minimised.
  Two tabs of a type that draws the same DOM ids for every tab
  (`Item.drawn_once?/0`, the editors) are never drawn at once: then the
  focused pane's is (else the first in tree order), and the other panes
  say so in its place.
  """
  @spec drawn(t()) :: [String.t()]
  def drawn(%{minimised?: true}), do: []

  def drawn(state) do
    candidates =
      [state.selected | Enum.map(state.panes, & &1.selected)]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    candidates
    |> Enum.reduce([], fn key, drawn ->
      if Enum.any?(drawn, &clashes?(state, key, &1)), do: drawn, else: [key | drawn]
    end)
    |> Enum.reverse()
  end

  defp clashes?(state, key, other) do
    with %{type: type} <- get(state, key),
         %{type: ^type} <- get(state, other) do
      Item.implements?(type, :drawn_once?, 0) and type.drawn_once?()
    else
      _different_types -> false
    end
  end

  @doc "Replaces the state of tab `key` with `item_state`."
  @spec put_state(t(), String.t(), term()) :: t()
  def put_state(state, key, item_state) do
    tabs =
      Enum.map(state.tabs, fn
        %{key: ^key} = tab -> %{tab | state: item_state, title: tab.type.title(item_state)}
        tab -> tab
      end)

    %{state | tabs: tabs}
  end

  @doc """
  What the browser keeps of the tabs across a reload (sessionStorage, the
  `Workbench` hook): each tab's key (or what its item asks a reload to open
  instead, `Item.storage_key/1`), tenant and pane, the focused pane's
  selected key, whether it is minimised or pinned, the layout (a pane's
  index, or `%{split: "right" | "down", ratio, children: [two layouts]}`),
  the root's orientation (`split`), the focused pane and each pane's
  selected key. No content.
  """
  @spec to_storage(t()) :: map()
  def to_storage(state) do
    %{
      items:
        Enum.map(
          state.tabs,
          &%{key: storage_key(&1), tenant_id: &1.tenant_id, pane: pane_of(state, &1.key)}
        ),
      selected: state.selected,
      minimised: state.minimised?,
      pinned: state.pinned?,
      layout: layout_to_storage(state.layout),
      split: state.split && Atom.to_string(state.split),
      focused: state.focused,
      pane_selected: Enum.map(state.panes, & &1.selected)
    }
  end

  defp layout_to_storage(leaf) when is_integer(leaf), do: leaf

  defp layout_to_storage({orientation, ratio, children}) do
    %{
      split: Atom.to_string(orientation),
      ratio: ratio,
      children: Enum.map(children, &layout_to_storage/1)
    }
  end

  @doc """
  The tabs a reload read again, `tabs`, with what the browser kept: the
  selected key, whether minimised and whether pinned (`to_storage/1`), all
  in one pane. A Workbench that comes back with two or more tabs is pinned
  whatever was kept.
  """
  @spec restored([tab()], String.t() | nil, boolean(), boolean()) :: t()
  def restored(tabs, selected, minimised?, pinned?) do
    restored(Enum.map(tabs, &{&1, 0}), %{
      selected: selected,
      minimised?: minimised?,
      pinned?: pinned?
    })
  end

  @doc """
  `restored/4` with the panes: `tabs` as `{tab, pane}`, and in `layout`
  beside `:selected`, `:minimised?` and `:pinned?` the layout as stored
  (`:layout`), the focused pane (`:focused`) and each pane's selected key
  (`:pane_selected`).

  A copy from before the layout was a tree has no `:layout` but the split
  (`:split`, `"right"`, `"down"` or nil) and the divider's ratio
  (`:ratio`): two panes, or one. A layout that does not read (not a tree
  of at most four distinct panes) is taken as that older copy, so as one
  pane when it has no split either. A tab whose pane is not in the layout
  goes in its first pane; a pane that comes back with no tab goes, its
  sibling taking its split's place.
  """
  @spec restored([{tab(), term()}], map()) :: t()
  def restored(tabs_in_panes, layout) do
    tree = parse_layout(layout[:layout]) || legacy_layout(layout[:split], layout[:ratio])
    order = leaves(tree)
    renumber = order |> Enum.with_index() |> Map.new()
    first = List.first(order)
    tabs = Enum.map(tabs_in_panes, &elem(&1, 0))

    keys_by_pane =
      Enum.group_by(
        tabs_in_panes,
        fn {_tab, pane} -> if pane in order, do: pane, else: first end,
        fn {tab, _pane} -> tab.key end
      )

    groups = Enum.map(order, &Map.get(keys_by_pane, &1, []))
    focused = restored_focus(Map.get(renumber, layout[:focused], 0), groups, layout[:selected])

    panes =
      order
      |> Enum.zip(groups)
      |> Enum.with_index()
      |> Enum.map(fn {{stored_index, keys}, index} ->
        restored_pane(keys, stored_index, index == focused, length(order) == 1, layout)
      end)

    sync(%{
      tabs: tabs,
      panes: panes,
      layout: relabel(tree, renumber),
      split: nil,
      focused: focused,
      selected: nil,
      minimised?: tabs != [] and layout[:minimised?] == true,
      pinned?: pinned?(%{pinned?: layout[:pinned?] == true}, tabs)
    })
  end

  # The focused pane kept, unless it comes back with no tab: then the one
  # with the Workbench's selected key, so that key stays selected.
  defp restored_focus(focused, groups, selected) do
    if Enum.at(groups, focused, []) == [],
      do: Enum.find_index(groups, &(selected in &1)) || focused,
      else: focused
  end

  # A restored pane: its keys and the selected one it kept; the focused
  # pane (or the only one) selects the Workbench's selected key when it
  # has it.
  defp restored_pane(keys, stored_index, focused?, alone?, layout) do
    wanted =
      if (focused? or alone?) and layout[:selected] in keys,
        do: layout[:selected],
        else: Enum.at(List.wrap(layout[:pane_selected]), stored_index)

    %{keys: keys, selected: if(wanted in keys, do: wanted, else: List.first(keys))}
  end

  # The two-pane copy: a split of panes 0 and 1, or pane 0 alone.
  defp legacy_layout(split, ratio) do
    case parse_split(split) do
      nil -> 0
      orientation -> {orientation, stored_ratio(ratio), [0, 1]}
    end
  end

  # A stored layout (JSON, so string keys), or nil when it is not a tree
  # of at most `@max_panes` distinct panes.
  defp parse_layout(raw) do
    with {:ok, tree} <- read_layout(raw, 0),
         panes = leaves(tree),
         true <- length(panes) <= @max_panes and panes == Enum.uniq(panes) do
      tree
    else
      _not_a_layout -> nil
    end
  end

  defp read_layout(leaf, _depth) when is_integer(leaf) and leaf >= 0 and leaf < @max_panes,
    do: {:ok, leaf}

  defp read_layout(%{} = node, depth) when depth < @max_panes - 1 do
    with orientation when not is_nil(orientation) <- parse_split(field(node, :split)),
         [first, second] <- field(node, :children),
         {:ok, first} <- read_layout(first, depth + 1),
         {:ok, second} <- read_layout(second, depth + 1) do
      {:ok, {orientation, stored_ratio(field(node, :ratio)), [first, second]}}
    else
      _not_a_split -> :error
    end
  end

  defp read_layout(_raw, _depth), do: :error

  defp field(map, name), do: Map.get(map, Atom.to_string(name), Map.get(map, name))

  defp stored_ratio(ratio) when is_number(ratio), do: normalize_ratio(ratio)
  defp stored_ratio(_ratio), do: @default_ratio

  @doc "The split a stored or pushed value names: `:right`, `:down` or nil."
  @spec parse_split(term()) :: split()
  def parse_split(split) when split in [:right, "right"], do: :right
  def parse_split(split) when split in [:down, "down"], do: :down
  def parse_split(_split), do: nil
end
