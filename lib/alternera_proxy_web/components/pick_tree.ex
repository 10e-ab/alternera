defmodule AlterneraProxyWeb.Components.PickTree do
  @moduledoc """
  A list of things to tick, grouped into a tree by label keys, as the
  Pipelines and Tests trees group them: one level per key, the groups in
  order of their value and a last `(no key)` group for the items without
  one. The import's pipelines (`ImportLive.PipelinePick`) and the Export
  page (`ExportLive`) tick through it, a group ticking every item under it.

  Pure: the caller gives a function that reads an item's value for a key
  (`nil` when it has none) and keeps which groups the user opened or
  closed. A group that is the only one at its level starts open, the
  others closed; `flipped` holds the paths whose state is the other one.

  A group's `path` names it by its keys and values (`host=a.test > app=x`,
  `host=` for the items without a host), so a group keeps its path, and
  its open state, when the items around it change. `dom_id` is the path
  made safe for a DOM id.
  """

  use AlterneraProxyWeb, :html

  @type value_fun :: (term(), String.t() -> String.t() | nil)
  @type group :: %{
          key: String.t(),
          value: String.t(),
          missing?: boolean(),
          path: String.t(),
          dom_id: String.t(),
          items: [term()],
          open?: boolean(),
          children: [tree_node()]
        }
  @type tree_node :: {:group, group()} | {:item, term()}

  @doc """
  The keys of `wanted` that some item carries; without one, `fallback`
  (`"host"`, say) when some item carries it, else nothing.
  """
  @spec keys([String.t()] | nil, [term()], value_fun(), String.t() | nil) :: [String.t()]
  def keys(wanted, items, value, fallback) do
    carried = Enum.filter(Enum.uniq(wanted || []), &carried?(items, value, &1))

    cond do
      carried != [] -> carried
      fallback && carried?(items, value, fallback) -> [fallback]
      true -> []
    end
  end

  defp carried?(items, value, key), do: Enum.any?(items, &(value.(&1, key) not in [nil, ""]))

  @doc "`items` as a tree by `keys`, in their order within each group; flat without keys."
  @spec build([term()], [String.t()], value_fun()) :: [tree_node()]
  def build(items, keys, value), do: level(items, keys, value, [])

  defp level(items, [], _value, _path), do: Enum.map(items, &{:item, &1})

  defp level(items, [key | rest], value, path) do
    {with_key, without_key} = Enum.split_with(items, &(value.(&1, key) not in [nil, ""]))

    grouped =
      with_key
      |> Enum.group_by(&to_string(value.(&1, key)))
      |> Enum.sort_by(fn {group_value, _items} -> group_value end)
      |> Enum.map(fn {group_value, group} -> {group_value, group, false} end)

    missing = if without_key == [], do: [], else: [{"(no #{key})", without_key, true}]
    all = grouped ++ missing
    sole? = length(all) == 1

    all
    |> Enum.map(fn {group_value, group, missing?} ->
      node_path = path ++ [if(missing?, do: "#{key}=", else: "#{key}=#{group_value}")]
      joined = Enum.join(node_path, " > ")

      {:group,
       %{
         key: key,
         value: group_value,
         missing?: missing?,
         path: joined,
         dom_id: dom_id(joined),
         items: group,
         open?: sole?,
         children: level(group, rest, value, node_path)
       }}
    end)
  end

  # Two paths can read alike once made safe, hence the hash beside it.
  defp dom_id(path),
    do: "#{String.replace(path, ~r/[^A-Za-z0-9_-]+/, "-")}-#{:erlang.phash2(path)}"

  @doc "Every group of `nodes`, at any depth."
  @spec groups([tree_node()]) :: [group()]
  def groups(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> [group | groups(group.children)]
      {:item, _item} -> []
    end)
  end

  @doc "The group at `path`, or nil."
  @spec find([tree_node()], String.t()) :: group() | nil
  def find(nodes, path), do: Enum.find(groups(nodes), &(&1.path == path))

  @doc "Whether `group` is open, given the paths flipped from how they start."
  @spec open?(group(), MapSet.t()) :: boolean()
  def open?(group, flipped), do: group.open? != MapSet.member?(flipped, group.path)

  @doc "The flipped paths that open (`true`) or close every group of `nodes`."
  @spec flip_all([tree_node()], boolean()) :: MapSet.t()
  def flip_all(nodes, open) do
    for group <- groups(nodes), group.open? != open, into: MapSet.new(), do: group.path
  end

  @doc """
  `set` with every key in `keys` taken out when all of them are in it,
  else with all of them put in: what ticking a group does when `set`
  holds what is ticked.
  """
  @spec flip_group(MapSet.t(), [term()]) :: MapSet.t()
  def flip_group(set, keys) do
    keys = MapSet.new(keys)

    if MapSet.size(keys) > 0 and MapSet.subset?(keys, set),
      do: MapSet.difference(set, keys),
      else: MapSet.union(set, keys)
  end

  @doc """
  `flip_group/2` for a `set` that holds what is left out, not what is
  ticked: every key of `keys` taken back in when some is out, else all
  of them left out.
  """
  @spec flip_group_out(MapSet.t(), [term()]) :: MapSet.t()
  def flip_group_out(left_out, keys) do
    keys = MapSet.new(keys)

    cond do
      MapSet.size(keys) == 0 -> left_out
      MapSet.disjoint?(keys, left_out) -> MapSet.union(left_out, keys)
      true -> MapSet.difference(left_out, keys)
    end
  end

  # ---- Components ----------------------------------------------------------

  attr :id, :string, required: true, doc: "the bar's DOM id; its buttons' ids start with it"
  attr :view, :atom, required: true, doc: ":tree or :list"
  attr :grouped, :boolean, required: true, doc: "whether the tree has groups"
  attr :keys, :list, default: []
  attr :view_event, :string, required: true
  attr :open_event, :string, required: true
  attr :target, :any, default: nil

  @doc """
  The Tree / List switch, the keys the tree groups by, and Expand all and
  Collapse all. The view arrives as `phx-value-view` (`"tree"`, `"list"`),
  the open state as `phx-value-open` (`"true"`, `"false"`).
  """
  def view_bar(assigns) do
    ~H"""
    <div id={@id} class="mb-2 flex flex-wrap items-center gap-2">
      <div class="alternera-segmented" role="radiogroup" aria-label="Show as">
        <button
          :for={{view, label} <- [tree: "Tree", list: "List"]}
          type="button"
          id={"#{@id}-#{view}"}
          role="radio"
          aria-checked={to_string(@view == view)}
          phx-click={@view_event}
          phx-value-view={view}
          phx-target={@target}
          class="alternera-segment px-3"
        >
          {label}
        </button>
      </div>
      <span :if={@view == :tree and @grouped} class="text-xs text-gray-500 dark:text-gray-400">
        Grouped by {Enum.join(@keys, ", then ")}.
      </span>
      <span class="flex-1"></span>
      <button
        :if={@view == :tree and @grouped}
        type="button"
        id={"#{@id}-expand"}
        phx-click={@open_event}
        phx-value-open="true"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        Expand all
      </button>
      <button
        :if={@view == :tree and @grouped}
        type="button"
        id={"#{@id}-collapse"}
        phx-click={@open_event}
        phx-value-open="false"
        phx-target={@target}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        Collapse all
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :group, :map, required: true
  attr :open, :boolean, required: true
  attr :tickable, :integer, required: true, doc: "how many items under it may be ticked"
  attr :ticked, :integer, required: true, doc: "how many of those are ticked"
  attr :tick_label, :string, required: true
  attr :tick_event, :string, required: true
  attr :toggle_event, :string, required: true
  attr :ticked_word, :string, default: "ticked", doc: "\"left out\", \"exported\""
  attr :target, :any, default: nil
  slot :badges, doc: "what the group holds, after its name"
  slot :inner_block, required: true, doc: "the group's children, drawn while it is open"

  @doc """
  A group's row: its tick (all of it ticked, or none), its chevron, key,
  value and count, "n of m <ticked_word>" when only some are, and its
  children while open. The path arrives as `phx-value-path`.
  """
  def group_row(assigns) do
    ~H"""
    <div id={@id} class="py-1">
      <div class="flex items-center gap-2 py-1">
        <input
          :if={@tickable > 0}
          type="checkbox"
          id={"#{@id}-pick"}
          checked={@ticked == @tickable}
          phx-click={@tick_event}
          phx-value-path={@group.path}
          phx-target={@target}
          aria-label={@tick_label}
          class="alternera-check"
        />
        <button
          type="button"
          id={"#{@id}-toggle"}
          phx-click={@toggle_event}
          phx-value-path={@group.path}
          phx-target={@target}
          aria-expanded={to_string(@open)}
          class="flex min-w-0 flex-1 flex-wrap items-center gap-2 text-left"
        >
          <.disclosure_chevron open={@open} size={:sm} class="text-gray-400" />
          <span class="text-xs text-gray-500 dark:text-gray-400">{@group.key}</span>
          <span class={[
            "font-medium",
            if(@group.missing?,
              do: "italic text-gray-500 dark:text-gray-400",
              else: "text-gray-900 dark:text-gray-100"
            )
          ]}>
            {@group.value}
          </span>
          <span class="text-xs text-gray-500 dark:text-gray-400">{length(@group.items)}</span>
          <span class="flex-1"></span>
          <span
            :if={@ticked > 0 and @ticked < @tickable}
            id={"#{@id}-ticked"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            {@ticked} of {@tickable} {@ticked_word}
          </span>
          {render_slot(@badges)}
        </button>
      </div>
      <div
        :if={@open}
        id={"#{@id}-children"}
        class="ml-6 border-l border-gray-200 dark:border-gray-700 pl-3 divide-y divide-gray-200 dark:divide-gray-700"
      >
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end
end
