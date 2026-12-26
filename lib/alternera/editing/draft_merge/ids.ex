defmodule Alternera.Editing.DraftMerge.Ids do
  @moduledoc """
  Makes the step ids of a merge's three versions (`Editing.DraftMerge`)
  mean the same step, so that the merge can match steps by id.

  **Renamed.** Nothing records that a step was renamed: one side holds an
  id the base does not, and lacks one it does. The two are one step when
  they stand in the same list of the same container, after the same step of
  those both have, with the same own fields, and no other step there could
  be either. The new id then goes into the other two versions, with
  everything that reads the step. A step renamed and changed or moved at
  once is not recognised: it is a step removed and another added. One step
  renamed on both sides, differently, is a `:renamed` conflict.

  Where the other side has another step under the new id already, one of
  the two has to give way first, or both would end up as one: the draft's
  step under that id takes a free one.

  **Renumbered.** Two copies edited apart both call their next Rewrite
  `rewrite-2`. Where both sides added a step under one id, it is one step
  only if they agree about it, and about the steps in it. Else the draft's
  takes the next free id, its readers in the draft with it, when the id is
  one the editor gives (`<kind>-<n>`, `<step>-close`), when the two are of
  different kinds, or when the ids differ in case alone. An id somebody
  chose stays shared: the same step added twice, which the merge then
  reports as changed on both sides.

  An id of the base is shared too, unless one side gave it to a node of
  another kind (a Try where a step was) while the other changed the node
  that had it: again it is the draft's that takes a new id. It is never the
  pipeline's.

  **What names a step.** A Close (`Pipelines.Constructs.Close`) names its
  step in its settings and follows it. A script that cannot be rewritten
  safely (`Pipelines.Refs.rename/5`) is left as it was and told to the
  caller (`left`).
  """

  alias Alternera.Editing.DraftMerge.Conflicts
  alias Alternera.Editing.DraftMerge.Tree
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Refs
  alias Alternera.Pipelines.Step

  @doc "Every step and container id of `sections` (or of a whole definition)."
  @spec ids(map()) :: [String.t()]
  def ids(sections), do: Enum.flat_map(Flow.names(), &Node.ids(sections[&1] || []))

  @typedoc "`reader` may still read step `step` of its own version, which is `now` now."
  @type left :: %{
          side: :theirs | :mine,
          step: String.t(),
          now: String.t(),
          reader: String.t() | nil
        }

  @doc """
  The three versions' sections with their ids aligned, the draft's steps
  that took a new id (`renumbered`, `%{id before => id now}`), and the
  steps whose text could not follow a new id (`left`).
  """
  @spec align(map(), Conflicts.t()) ::
          {map(), %{renumbered: map(), left: [left()]}, Conflicts.t()}
  def align(sections, acc) do
    state =
      %{sections: sections, renumbered: %{}, left: [], acc: acc}
      |> follow_renames()
      |> renumber()

    {state.sections, Map.take(state, [:renumbered, :left]), state.acc}
  end

  # ── renames ─────────────────────────────────────────────────────────────

  # One rename at a time: what reads a renamed step, or stands in it, looks
  # changed until the base has the new id too.
  defp follow_renames(%{sections: sections} = state) do
    theirs = renames(sections.base, sections.theirs)
    mine = renames(sections.base, sections.mine)
    old = Enum.min(Map.keys(theirs) ++ Map.keys(mine), fn -> nil end)

    cond do
      id = in_the_way(sections, theirs, mine) -> state |> give_way(id) |> follow_renames()
      old == nil -> state
      true -> state |> follow(old, theirs[old], mine[old]) |> follow_renames()
    end
  end

  defp follow(state, old, theirs, mine)
       when is_binary(theirs) and is_binary(mine) and theirs != mine do
    {side, acc} =
      Conflicts.decide(state.acc, %{
        key: "renamed:#{old}",
        kind: :renamed,
        name: old,
        base: old,
        theirs: theirs,
        mine: mine
      })

    id = if side == :theirs, do: theirs, else: mine

    %{state | acc: acc}
    |> rename([:base], old, id)
    |> rename([:theirs], theirs, id)
    |> rename([:mine], mine, id)
  end

  defp follow(state, old, theirs, mine),
    do: rename(state, [:base, :theirs, :mine], old, theirs || mine)

  # The draft's step that keeps a rename from being followed: another step
  # under the id the pipeline's rename gives, or its own renamed step, when
  # the pipeline has another under that id.
  defp in_the_way(sections, theirs, mine) do
    Enum.find_value(theirs, fn {old, new} -> another(sections.mine, mine, old, new) end) ||
      Enum.find_value(mine, fn {old, new} -> another(sections.theirs, theirs, old, new) && new end)
  end

  # The id in `version` that `new` would meet once step `old` had it. Where
  # `version` no longer has the step at all, a step of that id is taken for
  # it: renamed, and changed too.
  defp another(version, renames, old, new) do
    ids = ids(version)

    met =
      Enum.find(ids, fn id ->
        String.downcase(id) == String.downcase(new) and id not in [old, renames[old]]
      end)

    if met != nil and (old in ids or renames[old] != nil or met in Map.values(renames)),
      do: met
  end

  defp give_way(state, id) do
    sides = if id in ids(state.sections.base), do: [:base, :mine], else: [:mine]
    take_free_id(state, sides, id)
  end

  @doc "The steps `side` renamed of `base` (their sections): `%{old id => new id}`."
  @spec renames(map(), map()) :: %{String.t() => String.t()}
  def renames(base, side) do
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

  defp renumber(state) do
    case clash(state.sections) do
      nil -> state
      {sides, id} -> state |> take_free_id(sides, id) |> renumber()
    end
  end

  # The first step of the draft, in walk order, whose id stands for another
  # step in the pipeline, with the versions it is renumbered in: the base's
  # too, when it is the base's step.
  defp clash(sections) do
    theirs = places(sections.theirs)
    mine = places(sections.mine)
    nodes = Map.new(sections, fn {side, version} -> {side, nodes(version)} end)
    folded = MapSet.new(Map.keys(theirs), &String.downcase/1)

    Enum.find_value(ids(sections.mine), fn id ->
      base? = Map.has_key?(nodes.base, id)

      cond do
        not Map.has_key?(theirs, id) ->
          if String.downcase(id) in folded,
            do: {if(base?, do: [:base, :mine], else: [:mine]), id}

        base? ->
          replaced(id, nodes)

        {theirs[id], nodes.theirs[id]} != {mine[id], nodes.mine[id]} and apart?(id, nodes) ->
          {[:mine], id}

        true ->
          nil
      end
    end)
  end

  # Whether two steps added under `id` are two whatever they hold.
  defp apart?(id, nodes) do
    minted?(nodes.mine[id]) or minted?(nodes.theirs[id]) or
      kind(nodes.theirs[id]) != kind(nodes.mine[id])
  end

  # An id of the base given to a node of another kind on one side, while the
  # other changed the node that had it.
  defp replaced(id, nodes) do
    base = kind(nodes.base[id])
    theirs = kind(nodes.theirs[id])
    mine = kind(nodes.mine[id])

    cond do
      theirs == mine -> nil
      nodes.base[id] in [nodes.theirs[id], nodes.mine[id]] -> nil
      mine != base -> {[:mine], id}
      true -> {[:base, :mine], id}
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

  # Whether the node's id is one the editor gave it: `rewrite-2`, `try-1`,
  # `throttle-1-close`.
  defp minted?(node) do
    id = Node.id(node)

    case Node.type(node) do
      :step ->
        case closes(node) do
          nil -> numbered?(id, Node.step_kind(node))
          of -> String.starts_with?(id, "#{of}-close")
        end

      type ->
        numbered?(id, Atom.to_string(type))
    end
  end

  defp numbered?(id, name),
    do: base_name(id) != id and Step.default_id(name, []) == base_name(id) <> "-1"

  defp base_name(id), do: Regex.replace(~r/-\d+$/, id, "")

  # The id of the step a Close closes; nil for any other node.
  defp closes(node) do
    if Node.step_kind(node) == "close" do
      case node["settings"] do
        %{"of" => of} when is_binary(of) and of != "" -> of
        _other -> nil
      end
    end
  end

  # ── renaming ────────────────────────────────────────────────────────────

  # The draft's step `id` under an id none of the versions has.
  defp take_free_id(state, sides, id) do
    taken = state.sections |> Map.values() |> Enum.flat_map(&ids/1)

    new =
      case closes(nodes(state.sections.mine)[id]) do
        nil -> Step.default_id(base_name(id), taken)
        of -> close_id("#{of}-close", taken)
      end

    # A step that gave way before keeps the id it had at first.
    state =
      if id in Map.values(state.renumbered),
        do: state,
        else: put_in(state.renumbered[id], id)

    rename(state, sides, id, new)
  end

  defp close_id(id, taken),
    do: if(Step.id_taken?(id, taken), do: Step.default_id(id, taken), else: id)

  # Step `old` of the versions `sides`, and everything that reads it, under
  # `new`.
  defp rename(state, _sides, same, same), do: state

  defp rename(state, sides, old, new) do
    Enum.reduce(sides, state, fn side, state ->
      {version, left} = rename_in(state.sections[side], old, new)

      left =
        for reader <- left, side != :base, do: %{side: side, step: old, now: new, reader: reader}

      %{
        state
        | sections: %{state.sections | side => version},
          renumbered:
            if(side == :mine, do: now(state.renumbered, old, new), else: state.renumbered),
          left:
            Enum.map(state.left, &if(&1.side == side, do: now(&1, old, new), else: &1)) ++ left
      }
    end)
  end

  # What was already renamed to `old` is `new` now.
  defp now(%{reader: _reader} = left, old, new),
    do: %{left | now: follows(left.now, old, new), reader: follows(left.reader, old, new)}

  defp now(renumbered, old, new),
    do: Map.new(renumbered, fn {before, id} -> {before, follows(id, old, new)} end)

  defp follows(old, old, new), do: new
  defp follows(id, _old, _new), do: id

  defp rename_in(version, old, new) do
    {version, left} =
      case Refs.rename(version, :step, old, new) do
        {:ok, version, _renamed} ->
          {version, []}

        {:partial, version, _renamed, left} ->
          {version, left |> Enum.map(& &1.node) |> Enum.uniq()}
      end

    {Map.new(version, fn {name, nodes} ->
       {name, Node.map_tree(nodes, name, fn node, _path -> rename_node(node, old, new) end)}
     end), left}
  end

  defp rename_node(node, old, new) do
    cond do
      Node.id(node) == old -> Map.put(node, "id", new)
      closes(node) == old -> put_in(node["settings"]["of"], new)
      true -> node
    end
  end
end
