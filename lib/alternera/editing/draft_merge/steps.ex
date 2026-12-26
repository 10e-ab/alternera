defmodule Alternera.Editing.DraftMerge.Steps do
  @moduledoc """
  The three-way merge of a pipeline's steps (`Editing.DraftMerge`), over
  the versions `DraftMerge.Ids` aligned and `DraftMerge.Tree` indexed.

  Every node and lane is decided on three counts, each by itself: whether
  it is there, its own fields, and the list it stands in. Then each list
  is put in order (`DraftMerge.Order`) and the tree is built again.

  A node one side removed goes with all it held, unless the other side
  changed any of that, moved a step into it or out of its place, or added
  one: then the whole of it is one `:removed` conflict, so that nobody has
  to pick step by step in a container that is itself in question.
  """

  alias Alternera.Editing.DraftMerge.Conflicts
  alias Alternera.Editing.DraftMerge.Implementation
  alias Alternera.Editing.DraftMerge.Order
  alias Alternera.Editing.DraftMerge.Tree
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node

  @doc "The merged sections, and what was met on the way."
  @spec merge(map(), Conflicts.t()) :: {map(), Conflicts.t()}
  def merge(sections, acc) do
    trees = Tree.build(sections)
    {merged, met} = merge_trees(trees, acc)

    {merged, acc} =
      if Implementation.pivot_beside_steps?(merged) and
           not Enum.any?([sections.theirs, sections.mine], &Implementation.pivot_beside_steps?/1),
         do: one_implementation(sections, trees, acc),
         else: {merged, met}

    {order_closes(merged, sections), acc}
  end

  # Merged again with the side not picked as if it had not touched the
  # Implementation, but for what it moved out of it.
  defp one_implementation(sections, trees, acc) do
    values = Map.new(sections, fn {side, version} -> {side, version["implementation"]} end)

    {side, acc} =
      Conflicts.decide(
        acc,
        Map.merge(values, %{
          key: "implementation",
          kind: :implementation,
          name: "implementation"
        })
      )

    trees |> Implementation.set_aside(Conflicts.other(side)) |> merge_trees(acc)
  end

  # Closes stand in the reverse order of their steps in Before (`FlowCheck`).
  # Where each side had that right, steps both added may not: the Closes
  # keep the places they have in After and are dealt out over them again.
  defp order_closes(merged, sections) do
    if Enum.all?([sections.theirs, sections.mine], &(closes_in_order(&1) == &1)),
      do: closes_in_order(merged),
      else: merged
  end

  defp closes_in_order(%{"before" => [_ | _] = before, "after" => [_ | _] = nodes} = sections) do
    opened = before |> Node.ids() |> Enum.with_index() |> Map.new()

    rank = fn node ->
      if Node.step_kind(node) == "close", do: opened[get_in(node, ["settings", "of"])]
    end

    closes = nodes |> Enum.filter(rank) |> Enum.sort_by(rank, :desc)

    {nodes, []} =
      Enum.map_reduce(nodes, closes, fn node, closes ->
        if rank.(node), do: {hd(closes), tl(closes)}, else: {node, closes}
      end)

    %{sections | "after" => nodes}
  end

  defp closes_in_order(sections), do: sections

  # ── the tree ────────────────────────────────────────────────────────────

  # `gone` holds the keys left out; `own` the side a key's own fields come
  # from and `place` the side its list comes from, or `:kept` for one kept
  # against its removal, where a pick for something around it said so.
  defp merge_trees(trees, acc) do
    settled = %{gone: MapSet.new(), own: %{}, place: %{}}

    {settled, acc} = loops(trees, settled, acc)
    {settled, acc} = removals(trees, :theirs, settled, acc)
    {settled, acc} = removals(trees, :mine, settled, acc)

    present =
      for tree <- [trees.theirs, trees.mine],
          key <- in_order(tree, Map.keys(tree.entries)),
          not MapSet.member?(settled.gone, key),
          uniq: true,
          do: key

    {own, acc} = Enum.map_reduce(present, acc, &own(&1, trees, settled, &2))
    {places, acc} = Enum.map_reduce(present, acc, &place(&1, trees, settled, &2))
    {places, acc} = places |> Map.new() |> uncross(trees, [], acc)
    {lists, acc} = lists(settle(places, trees), trees, acc)

    build = %{own: Map.new(own), lists: lists, trees: trees}
    {Map.new(Flow.names(), &{&1, nodes(build, {{:section, &1}, "steps"})}), acc}
  end

  defp entry(trees, side, key), do: trees[side].entries[key]
  defp there?(trees, side, key), do: Map.has_key?(trees[side].entries, key)
  defp in_order(tree, keys), do: Enum.sort_by(keys, &tree.entries[&1].order)

  # ── what is there ───────────────────────────────────────────────────────

  # A For each or an Async that runs its own steps on one side and calls a
  # pipeline on the other: its steps and its settings go together, so both
  # come from one side.
  defp loops(trees, settled, acc) do
    for {{:lane, id, "each"} = lane, _entry} <- Enum.sort(both_entries(trees)),
        there?(trees, :theirs, {:node, id}) and there?(trees, :mine, {:node, id}),
        there?(trees, :theirs, lane) != there?(trees, :mine, lane),
        reduce: {settled, acc} do
      {settled, acc} -> loop(trees, id, lane, settled, acc)
    end
  end

  defp both_entries(trees), do: Map.merge(trees.mine.entries, trees.theirs.entries)

  defp loop(trees, id, lane, settled, acc) do
    holder = if there?(trees, :theirs, lane), do: :theirs, else: :mine
    other = Conflicts.other(holder)
    values = own_values(trees, {:node, id})
    inside = if there?(trees, :base, lane), do: changed_inside(trees, lane, holder), else: []

    if inside != [] or Conflicts.three_way(values) == :conflict do
      raw = Map.new(trees, fn {side, tree} -> {side, raw(tree, {:node, id})} end)

      {side, acc} =
        Conflicts.decide(
          acc,
          Map.merge(raw, %{
            key: "step:#{id}",
            kind: :step,
            name: id,
            fields: field_list(values),
            holder: holder,
            inside: inside
          })
        )

      settled = put_in(settled.own[{:node, id}], side)

      {if(side == other,
         do: drop(settled, trees, lane, holder),
         else: keep(settled, trees, lane, holder)
       ), acc}
    else
      {if(there?(trees, :base, lane), do: drop(settled, trees, lane, holder), else: settled), acc}
    end
  end

  # What `side` removed and the other has.
  defp removals(trees, side, settled, acc) do
    other = Conflicts.other(side)
    tree = trees[other]

    removed =
      for {key, _entry} <- tree.entries,
          there?(trees, :base, key) and not there?(trees, side, key),
          into: MapSet.new(),
          do: key

    tree
    |> in_order(removed)
    |> Enum.reject(fn key ->
      Enum.any?(Tree.ancestors(tree, key), &(&1 in removed)) or decided?(settled, tree, key)
    end)
    |> Enum.reduce({settled, acc}, fn top, {settled, acc} ->
      case changed_inside(trees, top, other) do
        [] ->
          {drop(settled, trees, top, other), acc}

        inside ->
          raw = Map.new(trees, fn {name, tree} -> {name, raw(tree, top)} end)

          {pick, acc} =
            Conflicts.decide(
              acc,
              Map.merge(raw, %{
                key: "removed:#{Tree.name(top)}",
                kind: :removed,
                name: Tree.name(top),
                removed_by: side,
                inside: inside
              })
            )

          {if(pick == side,
             do: drop(settled, trees, top, other),
             else: keep(settled, trees, top, other)
           ), acc}
      end
    end)
  end

  # A step in a loop `loops/3` settled.
  defp decided?(settled, tree, key) do
    MapSet.member?(settled.gone, key) or
      Enum.any?([key | Tree.ancestors(tree, key)], &(settled.place[&1] == :kept))
  end

  # What `side` changed of `top` and in it, by name: fields, a step put
  # there from elsewhere or moved within, a step added.
  defp changed_inside(trees, top, side) do
    for key <- Tree.subtree(trees[side], top), changed?(trees, key, side), do: Tree.name(key)
  end

  defp changed?(trees, key, side) do
    now = entry(trees, side, key)

    case entry(trees, :base, key) do
      nil ->
        true

      was ->
        now.list != was.list or
          (now.own != was.own and not there?(trees, Conflicts.other(side), key))
    end
  end

  # Without `top`, which `side` has: what the other side does not have goes,
  # what it does stands where it has it.
  defp drop(settled, trees, top, side) do
    other = Conflicts.other(side)

    trees[side]
    |> Tree.subtree(top)
    |> Enum.reduce(settled, fn key, settled ->
      if there?(trees, other, key),
        do: put_in(settled.place[key], other),
        else: Map.update!(settled, :gone, &MapSet.put(&1, key))
    end)
  end

  defp keep(settled, trees, top, side) do
    trees[side]
    |> Tree.subtree(top)
    |> Enum.reject(&there?(trees, Conflicts.other(side), &1))
    |> Enum.reduce(settled, &put_in(&2.place[&1], :kept))
  end

  # ── own fields ──────────────────────────────────────────────────────────

  defp own(key, trees, settled, acc) do
    values = own_values(trees, key)
    theirs? = there?(trees, :theirs, key)
    mine? = there?(trees, :mine, key)

    cond do
      side = settled.own[key] -> {{key, values[side]}, acc}
      not mine? -> {{key, values.theirs}, acc}
      not theirs? -> {{key, values.mine}, acc}
      true -> both_own(key, trees, values, acc)
    end
  end

  defp own_values(trees, key) do
    Map.new(trees, fn {side, tree} ->
      entry = tree.entries[key]
      {side, entry && entry.own}
    end)
  end

  defp both_own(key, trees, values, acc) do
    case Conflicts.three_way(values) do
      {:ok, own} ->
        {{key, own}, acc}

      :conflict ->
        fields = field_list(values)
        clash? = Enum.any?(fields, & &1.clash)

        {pick, acc} =
          Conflicts.decide(
            acc,
            Map.merge(Map.new(trees, fn {side, tree} -> {side, raw(tree, key)} end), %{
              key: "step:#{Tree.name(key)}",
              kind: :step,
              name: Tree.name(key),
              fields: fields,
              choices: if(clash?, do: [:mine, :theirs], else: [:mine, :theirs, :both])
            })
          )

        {{key, if(pick == :both, do: combine(values), else: values[pick])}, acc}
    end
  end

  defp raw(tree, key), do: tree.entries[key] && tree.entries[key].raw

  # The fields either side changed, a setting by itself (`settings.url`).
  defp field_list(values) do
    flat = Map.new(values, fn {side, own} -> {side, flat(own)} end)

    for field <- flat |> Map.values() |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort(),
        found = Map.new(flat, fn {side, own} -> {side, Map.get(own, field)} end),
        found.theirs != found.base or found.mine != found.base do
      Map.merge(found, %{
        field: Enum.join(field, "."),
        clash: Conflicts.three_way(found) == :conflict
      })
    end
  end

  # A step both changed, with the changes of both: no field clashes.
  defp combine(values) do
    base = flat(values.base)
    theirs = flat(values.theirs)

    changed =
      for field <- Enum.uniq(Map.keys(base) ++ Map.keys(theirs)),
          Map.fetch(base, field) != Map.fetch(theirs, field),
          do: field

    Enum.reduce(changed, values.mine, fn field, own ->
      case {field, Map.fetch(theirs, field)} do
        {["settings", key], {:ok, value}} ->
          Map.update(own, "settings", %{key => value}, &Map.put(&1, key, value))

        {["settings", key], :error} ->
          Map.update(own, "settings", %{}, &Map.delete(&1, key))

        {[key], {:ok, value}} ->
          Map.put(own, key, value)

        {[key], :error} ->
          Map.delete(own, key)
      end
    end)
  end

  defp flat(nil), do: %{}

  defp flat(own) do
    case Map.pop(own, "settings") do
      {%{} = settings, rest} ->
        Map.merge(single(rest), Map.new(settings, fn {k, v} -> {["settings", k], v} end))

      _none ->
        single(own)
    end
  end

  defp single(own), do: Map.new(own, fn {key, value} -> {[key], value} end)

  # ── where it stands ─────────────────────────────────────────────────────

  defp place(key, trees, settled, acc) do
    values =
      Map.new(trees, fn {side, tree} -> {side, tree.entries[key] && tree.entries[key].list} end)

    cond do
      settled.place[key] in [:theirs, :mine] -> {{key, values[settled.place[key]]}, acc}
      values.mine == nil -> {{key, values.theirs}, acc}
      values.theirs == nil -> {{key, values.mine}, acc}
      true -> both_place(key, values, acc)
    end
  end

  defp both_place(key, values, acc) do
    case Conflicts.three_way(values) do
      {:ok, list} ->
        {{key, list}, acc}

      :conflict ->
        {side, acc} = Conflicts.decide(acc, moved(key, values))
        {{key, values[side]}, acc}
    end
  end

  defp moved(key, values) do
    values
    |> Map.new(fn {side, list} -> {side, list && Tree.list_name(list)} end)
    |> Map.merge(%{key: "moved:#{Tree.name(key)}", kind: :moved, name: Tree.name(key)})
  end

  # The pipeline moved one container into another, the draft the other into
  # the one: each move is fine by itself, both together hold each other.
  # One side's places are taken for all of them, by a pick on the first.
  defp uncross(places, trees, met, acc) do
    case Enum.find(Enum.sort(Map.keys(places)), &(&1 in above(places, &1))) do
      nil ->
        {places, acc}

      key ->
        ring = Enum.filter([key | above(places, key)], &match?({:node, _id}, &1))

        values =
          Map.new(trees, fn {side, tree} ->
            {side, tree.entries[key] && tree.entries[key].list}
          end)

        {side, acc} = Conflicts.decide(acc, moved(key, values))
        # Picks that contradict each other could cross the same steps for
        # ever: the second time round the draft's places stand.
        side = if key in met, do: :mine, else: side

        ring
        |> Enum.reduce(places, fn key, places ->
          if there?(trees, side, key),
            do: Map.put(places, key, entry(trees, side, key).list),
            else: places
        end)
        |> uncross(trees, [key | met], acc)
    end
  end

  # What `key` stands in as merged, up to a section or to a key met twice.
  defp above(places, key), do: above(places, key, [])

  defp above(places, key, met) do
    case places[key] do
      nil -> met
      {parent, _slot} -> if parent in met, do: met, else: above(places, parent, [parent | met])
    end
  end

  # A step whose list is gone (picks that contradict each other) stands in
  # the nearest list around it that is there, so that none is lost.
  defp settle(places, trees) do
    Map.new(places, fn {key, list} -> {key, standing(list, places, trees)} end)
  end

  defp standing({{:section, _name}, _slot} = list, _places, _trees), do: list

  defp standing({parent, _slot} = list, places, trees) do
    if Map.has_key?(places, parent) do
      list
    else
      container = with {:lane, id, _lane} <- parent, do: {:node, id}

      around =
        places[container] ||
          Enum.find_value([:mine, :theirs, :base], &entry(trees, &1, container)).list

      standing(around, places, trees)
    end
  end

  # ── in what order ───────────────────────────────────────────────────────

  defp lists(places, trees, acc) do
    places
    |> Enum.group_by(fn {_key, list} -> list end, fn {key, _list} -> key end)
    |> Enum.sort()
    |> Enum.reduce({%{}, acc}, fn {list, keys}, {lists, acc} ->
      sides = Map.new(trees, fn {side, tree} -> {side, Map.get(tree.lists, list, [])} end)
      {order, same_place, acc} = Order.merge(sides, keys, Tree.list_name(list), acc, &Tree.name/1)
      acc = if same_place, do: Conflicts.note(acc, same_place(list, same_place)), else: acc
      {Map.put(lists, list, order ++ Enum.sort(keys -- order)), acc}
    end)
  end

  defp same_place(list, sides) do
    sides
    |> Map.new(fn {side, keys} -> {side, Enum.map(keys, &Tree.name/1)} end)
    |> Map.merge(%{kind: :same_place, list: Tree.list_name(list)})
  end

  # ── the sections again ──────────────────────────────────────────────────

  defp nodes(build, list), do: build.lists |> Map.get(list, []) |> Enum.map(&node(build, &1))

  defp node(build, {:node, id} = key) do
    node = Map.put(build.own[key], "id", id)

    case Node.type(node) do
      :step ->
        put_lane(node, build, key, "each", "steps")

      :choice ->
        node
        |> put_list(build, key, "branches", &lane/2)
        |> put_lane(build, key, "otherwise", "otherwise")

      :try ->
        node
        |> put_list(build, key, "steps", &node/2)
        |> put_list(build, key, "catches", &lane/2)

      _guard ->
        put_list(node, build, key, "steps", &node/2)
    end
  end

  defp lane(build, key), do: put_list(build.own[key], build, key, "steps", &node/2)

  # A list that is always there; left out when empty and neither side
  # writes it.
  defp put_list(map, build, key, slot, fun) do
    items = build.lists |> Map.get({key, slot}, []) |> Enum.map(&fun.(build, &1))

    written? =
      Enum.any?([:theirs, :mine], fn side ->
        found = raw(build.trees[side], key)
        found != nil and Map.has_key?(found, slot)
      end)

    if items != [] or written?, do: Map.put(map, slot, items), else: map
  end

  defp put_lane(node, build, {:node, id} = key, slot, field) do
    case Map.get(build.lists, {key, slot}, []) do
      [] -> node
      [_lane] -> Map.put(node, field, nodes(build, {{:lane, id, slot}, "steps"}))
    end
  end
end
