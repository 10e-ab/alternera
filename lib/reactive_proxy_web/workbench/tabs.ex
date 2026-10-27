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

  The tabs sit in one pane, or in two side by side (`split: :right`) or
  stacked (`split: :down`). Each pane has its own tabs (`panes`, each
  `%{keys, selected}`) and its own selected tab, and both panes' selected
  tabs are drawn (`drawn/1`). A tab is in one pane only. One pane has the
  focus (`focused`, the one the user last worked in): a tab opens there,
  and Close, Escape and the close question act on its selected tab, which
  is also `selected`. `tabs` lists every tab, the first pane's then the
  second's, so a tab's place in it names the tab across both panes.

    * splitting (`split/2`, two tabs or more, one pane) moves the selected
      tab into a new second pane, which takes the focus;
    * a tab dragged within its pane moves there; dragged to the other pane
      it moves into it, is selected there and the pane takes the focus
      (`move_tab/4`);
    * a pane that loses its last tab (closed or dragged away) closes the
      split, and the other pane has the whole frame; merging (`unsplit/1`)
      puts the second pane's tabs after the first's.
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

  @type split :: nil | :right | :down

  @type t :: %{
          tabs: [tab()],
          panes: [pane()],
          split: split(),
          focused: non_neg_integer(),
          selected: String.t() | nil,
          minimised?: boolean(),
          pinned?: boolean()
        }

  @doc "No tabs."
  @spec new() :: t()
  def new do
    %{
      tabs: [],
      panes: [empty_pane()],
      split: nil,
      focused: 0,
      selected: nil,
      minimised?: false,
      pinned?: false
    }
  end

  defp empty_pane, do: %{keys: [], selected: nil}

  @doc "Whether there is nothing to show."
  @spec empty?(t()) :: boolean()
  def empty?(%{tabs: tabs}), do: tabs == []

  @doc "Whether `key` is open."
  @spec open?(t(), String.t()) :: boolean()
  def open?(%{tabs: tabs}, key), do: Enum.any?(tabs, &(&1.key == key))

  @doc "The selected tab of the focused pane, or nil."
  @spec selected(t()) :: tab() | nil
  def selected(%{tabs: tabs, selected: key}), do: Enum.find(tabs, &(&1.key == key))

  @doc "Whether the tabs are in two panes."
  @spec split?(t()) :: boolean()
  def split?(%{split: split}), do: not is_nil(split)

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
  is selected, else the one to its left. A pane left with no tab closes the
  split; when it was the last tab, the Workbench is empty (and no longer
  minimised).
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
  Splits one pane into two, `:right` (side by side) or `:down` (stacked):
  the focused pane's selected tab moves into the new second pane, which
  takes the focus, and the first selects that tab's neighbour. Needs two
  tabs or more and no split yet; otherwise nothing changes.
  """
  @spec split(t(), :right | :down) :: t()
  def split(%{split: nil, panes: [pane], selected: key} = state, orientation)
      when orientation in [:right, :down] and is_binary(key) do
    if length(pane.keys) < 2 do
      state
    else
      panes = [remove_key(pane, key), %{keys: [key], selected: key}]
      sync(%{state | panes: panes, split: orientation, focused: 1})
    end
  end

  def split(state, _orientation), do: state

  @doc """
  Merges two panes into one: the second pane's tabs after the first's, the
  focused pane's selected tab selected.
  """
  @spec unsplit(t()) :: t()
  def unsplit(%{panes: [first, second]} = state) do
    pane = %{keys: first.keys ++ second.keys, selected: state.selected}
    sync(%{state | panes: [pane], split: nil, focused: 0})
  end

  def unsplit(state), do: state

  @doc """
  Moves tab `key` into pane `to` at `index` (its place among that pane's
  tabs without it, clamped to them): a reorder within its pane, or a move
  into the other one. It is selected there and that pane takes the focus;
  the pane it left selects a neighbour, and closes the split when it is
  left with no tab. A key that is not open, or a pane that is not there,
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

  # The invariants after a move: a pane with no tab closes the split (the
  # other pane keeps the focus it had, else the first takes it), each pane's
  # selected key is one of its own, `tabs` follows the panes' order and
  # `selected` is the focused pane's.
  defp sync(state) do
    focused_keys = state.panes |> Enum.at(state.focused, empty_pane()) |> Map.fetch!(:keys)

    panes =
      case Enum.reject(state.panes, &(&1.keys == [])) do
        [] -> [empty_pane()]
        panes -> panes
      end

    panes =
      Enum.map(panes, fn pane ->
        if pane.selected in pane.keys, do: pane, else: %{pane | selected: List.first(pane.keys)}
      end)

    focused = Enum.find_index(panes, &(&1.keys == focused_keys and &1.keys != [])) || 0
    split = if length(panes) == 2, do: state.split || :right, else: nil
    order = panes |> Enum.flat_map(& &1.keys) |> Enum.with_index() |> Map.new()
    tabs = Enum.sort_by(state.tabs, &Map.get(order, &1.key, map_size(order)))

    %{
      state
      | tabs: tabs,
        panes: panes,
        split: split,
        focused: focused,
        selected: Enum.at(panes, focused).selected
    }
  end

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
  The keys of the tabs that are drawn, the focused pane's first: each
  pane's selected tab, none while minimised. Two tabs of a type that draws
  the same DOM ids for every tab (`Item.drawn_once?/0`, the editors) are
  never drawn at once: then only the focused pane's is, and the other pane
  says so in its place.
  """
  @spec drawn(t()) :: [String.t()]
  def drawn(%{minimised?: true}), do: []

  def drawn(state) do
    focused = state.selected

    others =
      state.panes
      |> Enum.map(& &1.selected)
      |> Enum.reject(&(is_nil(&1) or &1 == focused or clashes?(state, &1, focused)))

    if focused, do: [focused | others], else: others
  end

  defp clashes?(state, key, focused) do
    with %{type: type} <- get(state, key),
         %{type: ^type} <- get(state, focused) do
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
  selected key, whether it is minimised or pinned, the split (`"right"`,
  `"down"` or nil), the focused pane and each pane's selected key. No
  content.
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
      split: state.split && Atom.to_string(state.split),
      focused: state.focused,
      pane_selected: Enum.map(state.panes, & &1.selected)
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
  beside `:selected`, `:minimised?` and `:pinned?` the split (`:split`,
  `"right"`, `"down"` or nil), the focused pane (`:focused`) and each
  pane's selected key (`:pane_selected`). A split whose panes do not both
  come back is one pane.
  """
  @spec restored([{tab(), non_neg_integer()}], map()) :: t()
  def restored(tabs_in_panes, layout) do
    tabs = Enum.map(tabs_in_panes, &elem(&1, 0))
    split = parse_split(layout[:split])
    groups = restored_groups(tabs_in_panes, tabs, split)
    focused = restored_focus(layout[:focused], groups)

    panes =
      groups
      |> Enum.with_index()
      |> Enum.map(fn {keys, index} -> restored_pane(keys, index, groups, focused, layout) end)

    sync(%{
      tabs: tabs,
      panes: panes,
      split: if(length(panes) == 2, do: split),
      focused: focused,
      selected: nil,
      minimised?: tabs != [] and layout[:minimised?] == true,
      pinned?: pinned?(%{pinned?: layout[:pinned?] == true}, tabs)
    })
  end

  # The tab keys of each restored pane: two groups for a split whose panes
  # both come back, else one.
  defp restored_groups(tabs_in_panes, tabs, split) do
    groups =
      if split do
        tabs_in_panes
        |> Enum.split_with(fn {_tab, pane} -> pane != 1 end)
        |> Tuple.to_list()
        |> Enum.map(fn group -> Enum.map(group, &elem(&1, 0).key) end)
      else
        [Enum.map(tabs, & &1.key)]
      end

    if Enum.any?(groups, &(&1 == [])), do: [Enum.flat_map(groups, & &1)], else: groups
  end

  defp restored_focus(focused, groups) when is_integer(focused) do
    if focused in 0..(length(groups) - 1), do: focused, else: 0
  end

  defp restored_focus(_focused, _groups), do: 0

  # A restored pane: its keys and the selected one it kept, the focused
  # pane falling back on the Workbench's selected key.
  defp restored_pane(keys, index, groups, focused, layout) do
    wanted =
      if length(groups) == 1,
        do: layout[:selected],
        else: Enum.at(List.wrap(layout[:pane_selected]), index)

    wanted = if index == focused and wanted not in keys, do: layout[:selected], else: wanted
    %{keys: keys, selected: if(wanted in keys, do: wanted, else: List.first(keys))}
  end

  @doc "The split a stored or pushed value names: `:right`, `:down` or nil."
  @spec parse_split(term()) :: split()
  def parse_split(split) when split in [:right, "right"], do: :right
  def parse_split(split) when split in [:down, "down"], do: :down
  def parse_split(_split), do: nil
end
