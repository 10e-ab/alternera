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
  """

  @type tab :: %{
          key: String.t(),
          type: module(),
          tenant_id: String.t() | nil,
          title: String.t(),
          state: term()
        }

  @type t :: %{
          tabs: [tab()],
          selected: String.t() | nil,
          minimised?: boolean(),
          pinned?: boolean()
        }

  @doc "No tabs."
  @spec new() :: t()
  def new, do: %{tabs: [], selected: nil, minimised?: false, pinned?: false}

  @doc "Whether there is nothing to show."
  @spec empty?(t()) :: boolean()
  def empty?(%{tabs: tabs}), do: tabs == []

  @doc "Whether `key` is open."
  @spec open?(t(), String.t()) :: boolean()
  def open?(%{tabs: tabs}, key), do: Enum.any?(tabs, &(&1.key == key))

  @doc "The selected tab, or nil."
  @spec selected(t()) :: tab() | nil
  def selected(%{tabs: tabs, selected: key}), do: Enum.find(tabs, &(&1.key == key))

  @doc """
  Opens `tab`: selects it in place when its key is open, else inserts it
  after the selected tab (at the end when none is) and selects it. Restores
  a minimised Workbench either way.
  """
  @spec open(t(), tab()) :: t()
  def open(state, %{key: key} = tab) do
    tabs =
      if open?(state, key) do
        state.tabs
      else
        index =
          case Enum.find_index(state.tabs, &(&1.key == state.selected)) do
            nil -> length(state.tabs)
            selected -> selected + 1
          end

        List.insert_at(state.tabs, index, tab)
      end

    %{state | tabs: tabs, selected: key, minimised?: false, pinned?: pinned?(state, tabs)}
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

  defp pins_frame?(%{type: type}) when is_atom(type) do
    Code.ensure_loaded?(type) and function_exported?(type, :pins_frame?, 0) and
      type.pins_frame?()
  end

  defp pins_frame?(_tab), do: false

  @doc "Selects `key`; a key that is not open changes nothing."
  @spec select(t(), String.t()) :: t()
  def select(state, key) do
    if open?(state, key), do: %{state | selected: key}, else: state
  end

  @doc """
  Closes `key`. When it was the selected tab, the one to its right is
  selected, else the one to its left; when it was the last, the Workbench
  is empty (and no longer minimised).
  """
  @spec close(t(), String.t()) :: t()
  def close(state, key) do
    case Enum.find_index(state.tabs, &(&1.key == key)) do
      nil ->
        state

      index ->
        tabs = List.delete_at(state.tabs, index)

        selected =
          cond do
            tabs == [] -> nil
            state.selected != key -> state.selected
            index < length(tabs) -> Enum.at(tabs, index).key
            true -> List.last(tabs).key
          end

        %{
          state
          | tabs: tabs,
            selected: selected,
            minimised?: state.minimised? and tabs != [],
            pinned?: pinned?(state, tabs)
        }
    end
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

        selected = if state.selected == old, do: new, else: state.selected
        %{state | tabs: tabs, selected: selected}
    end
  end

  defp storage_key(%{type: module, state: item_state, key: key}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :storage_key, 1),
      do: module.storage_key(item_state),
      else: key
  end

  @doc "The tab of `key`, or nil."
  @spec get(t(), String.t()) :: tab() | nil
  def get(%{tabs: tabs}, key), do: Enum.find(tabs, &(&1.key == key))

  @doc "The key of the tab that is drawn: the selected one, unless minimised."
  @spec shown(t()) :: String.t() | nil
  def shown(%{minimised?: true}), do: nil
  def shown(%{selected: key}), do: key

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
  instead, `Item.storage_key/1`) and tenant, the selected key and whether
  it is minimised or pinned. No content.
  """
  @spec to_storage(t()) :: map()
  def to_storage(state) do
    %{
      items: Enum.map(state.tabs, &%{key: storage_key(&1), tenant_id: &1.tenant_id}),
      selected: state.selected,
      minimised: state.minimised?,
      pinned: state.pinned?
    }
  end

  @doc """
  The tabs a reload read again, `tabs`, with what the browser kept: the
  selected key, whether minimised and whether pinned (`to_storage/1`). A
  Workbench that comes back with two or more tabs is pinned whatever was
  kept.
  """
  @spec restored([tab()], String.t() | nil, boolean(), boolean()) :: t()
  def restored(tabs, selected, minimised?, pinned?) do
    selected =
      if Enum.any?(tabs, &(&1.key == selected)),
        do: selected,
        else: tabs |> List.first() |> then(&(&1 && &1.key))

    %{
      tabs: tabs,
      selected: selected,
      minimised?: tabs != [] and minimised?,
      pinned?: pinned?(%{pinned?: pinned?}, tabs)
    }
  end
end
