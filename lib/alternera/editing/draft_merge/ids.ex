defmodule Alternera.Editing.DraftMerge.Ids do
  @moduledoc """
  Makes the step ids of a merge's three versions (`Editing.DraftMerge`)
  mean the same step, so that the merge can match steps by id.

  **Renamed.** Nothing records that a step was renamed: one side holds an
  id the base does not, and lacks one it does. The two are one step when
  they stand in the same list of the same container, after the same step of
  those both have, with the same own fields, and no other step there could
  be either. The new id then goes
  into the other two versions, with everything that reads the step
  (`Pipelines.StepRefs`). A step renamed and changed at once is not
  recognised: it is a step removed and another added. One step renamed on
  both sides, differently, is a `:renamed` conflict.

  **Renumbered.** Two copies edited apart both call their next Rewrite
  `rewrite-2`. Where both sides added a step under one id, it is one step
  only if they agree about it. Else the draft's takes the next free id,
  its readers in the draft with it, when the id is one the editor gives
  (`<kind>-<n>`), when the two are of different kinds, or when the ids
  differ in case alone. An id somebody chose stays shared: the same step
  added twice, which the merge then reports as changed on both sides.
  """

  alias Alternera.Editing.DraftMerge.Conflicts
  alias Alternera.Editing.DraftMerge.Tree
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Step
  alias Alternera.Pipelines.StepRefs

  @doc "Every step and container id of `sections` (or of a whole definition)."
  @spec ids(map()) :: [String.t()]
  def ids(sections), do: Enum.flat_map(Flow.names(), &Node.ids(sections[&1] || []))

  @doc """
  The three versions' sections with their ids aligned, and the draft's
  steps that took a new id, `%{id before => id now}`.
  """
  @spec align(map(), Conflicts.t()) :: {map(), map(), Conflicts.t()}
  def align(sections, acc) do
    {sections, acc} = follow_renames(sections, acc)
    {sections, renumbered} = renumber(sections, %{})
    {sections, renumbered, acc}
  end

  # ── renames ─────────────────────────────────────────────────────────────

  # One rename at a time: what reads a renamed step, or stands in it, looks
  # changed until the base has the new id too.
  defp follow_renames(sections, acc) do
    theirs = renames(sections.base, sections.theirs)
    mine = renames(sections.base, sections.mine)

    case Enum.min(Map.keys(theirs) ++ Map.keys(mine), fn -> nil end) do
      nil ->
        {sections, acc}

      old ->
        {sections, acc} = follow(sections, old, theirs[old], mine[old], acc)
        follow_renames(sections, acc)
    end
  end

  defp follow(sections, old, theirs, mine, acc)
       when is_binary(theirs) and is_binary(mine) and theirs != mine do
    {side, acc} =
      Conflicts.decide(acc, %{
        key: "renamed:#{old}",
        kind: :renamed,
        name: old,
        base: old,
        theirs: theirs,
        mine: mine
      })

    id = if side == :theirs, do: theirs, else: mine

    sections =
      sections
      |> Map.update!(:base, &rename(&1, old, id))
      |> Map.update!(:theirs, &rename(&1, theirs, id))
      |> Map.update!(:mine, &rename(&1, mine, id))

    {sections, acc}
  end

  defp follow(sections, old, theirs, mine, acc) do
    new = theirs || mine
    {Map.new(sections, fn {side, version} -> {side, rename(version, old, new)} end), acc}
  end

  # The steps `side` renamed: `%{old => new}`.
  defp renames(base, side) do
    shared = MapSet.intersection(MapSet.new(ids(base)), MapSet.new(ids(side)))
    base_places = places(base, shared)
    side_places = places(side, shared)

    gone = by_place(base_places, side_places)
    new = by_place(side_places, base_places)

    for {place, [old]} <- gone, [new] <- [Map.get(new, place)], into: %{}, do: {old, new}
  end

  defp by_place(places, other) do
    places
    |> Enum.reject(fn {id, _place} -> Map.has_key?(other, id) end)
    |> Enum.group_by(fn {_id, place} -> place end, fn {id, _place} -> id end)
  end

  # Every node by id: the container and list it stands in (a branch or a
  # catch without its number, which a new one before it changes), the
  # nearest of the ids `after_ids` before it there, and its own fields.
  defp places(sections, after_ids \\ MapSet.new()) do
    Enum.reduce(Flow.names(), %{}, &places(sections[&1] || [], {&1, nil}, after_ids, &2))
  end

  defp places(nodes, list, after_ids, acc) do
    {acc, _previous} =
      Enum.reduce(nodes, {acc, nil}, fn node, {acc, previous} ->
        id = Node.id(node)
        acc = Map.put(acc, id, {list, previous, Tree.shape(node)})

        acc =
          node
          |> Node.children()
          |> Enum.reduce(acc, fn {segment, steps}, acc ->
            places(steps, {id, segment |> String.split(":") |> hd()}, after_ids, acc)
          end)

        {acc, if(id in after_ids, do: id, else: previous)}
      end)

    acc
  end

  # ── two steps under one id ──────────────────────────────────────────────

  defp renumber(sections, renumbered) do
    case clash(sections) do
      nil ->
        {sections, renumbered}

      {side, id} ->
        taken = sections |> Map.values() |> Enum.flat_map(&ids/1)
        new = Step.default_id(base_name(id), taken)
        sections = Map.update!(sections, side, &rename(&1, id, new))
        renumber(sections, Map.put(renumbered, id, new))
    end
  end

  # The first step, in walk order, whose id stands for another step on the
  # other side.
  defp clash(sections) do
    base = places(sections.base)
    theirs = places(sections.theirs)
    mine = places(sections.mine)
    nodes = Map.new(sections, fn {side, version} -> {side, nodes(version)} end)
    folded = Map.new(theirs, fn {id, _place} -> {String.downcase(id), id} end)

    Enum.find_value(ids(sections.mine), fn id ->
      cond do
        Map.has_key?(base, id) ->
          other_kind(id, nodes)

        Map.has_key?(theirs, id) ->
          if theirs[id] != mine[id] and
               (minted?(nodes.mine[id]) or kind(nodes.theirs[id]) != kind(nodes.mine[id])),
             do: {:mine, id}

        Map.has_key?(folded, String.downcase(id)) ->
          {:mine, id}

        true ->
          nil
      end
    end)
  end

  # An id of the base given to a node of another kind (a Try where a step
  # was): the side that did it holds another node.
  defp other_kind(id, nodes) do
    base = kind(nodes.base[id])
    mine = kind(nodes.mine[id])
    theirs = nodes.theirs[id] && kind(nodes.theirs[id])

    cond do
      mine == theirs -> nil
      mine != base -> {:mine, id}
      theirs != nil -> {:theirs, id}
      true -> nil
    end
  end

  defp nodes(sections) do
    for name <- Flow.names(),
        {node, _path} <- Node.flatten(sections[name] || [], name),
        into: %{},
        do: {Node.id(node), node}
  end

  # What lists a node holds; a step is a step whatever its plugin.
  defp kind(node), do: Node.type(node)

  # Whether the node's id is one the editor gave it: `rewrite-2`, `try-1`.
  defp minted?(node) do
    name =
      case Node.type(node) do
        :step -> Node.step_kind(node)
        type -> Atom.to_string(type)
      end

    id = Node.id(node)
    base_name(id) != id and Step.default_id(name, []) == base_name(id) <> "-1"
  end

  defp base_name(id), do: Regex.replace(~r/-\d+$/, id, "")

  # ── renaming ────────────────────────────────────────────────────────────

  # Step `old` of `sections`, and everything that reads it, under `new`.
  defp rename(sections, same, same), do: sections

  defp rename(sections, old, new) do
    if old in ids(sections) do
      sections
      |> StepRefs.rename(old, new)
      |> Map.new(fn {name, nodes} ->
        {name,
         Node.map_tree(nodes, name, fn node, _path ->
           if Node.id(node) == old, do: Map.put(node, "id", new), else: node
         end)}
      end)
    else
      StepRefs.rename(sections, old, new)
    end
  end
end
