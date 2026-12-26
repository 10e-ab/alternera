defmodule Alternera.Editing.DraftMerge.Tree do
  @moduledoc """
  One version of a pipeline's steps as a merge (`Editing.DraftMerge`)
  works on it: every node and every **lane** by a key, with its own fields
  and the list it stands in.

  A lane is a list of steps that comes and goes, or has fields, by itself:
  a choice's branch and its Otherwise, a try's catch, and the steps a For
  each or an Async holds. Keys:

    * `{:section, name}`, `{:node, id}`;
    * `{:lane, id, lane}`, `lane` one of `branch:<n>`, `catch:<n>`,
      `otherwise` and `each`.

  A branch or a catch has no id that lasts. `build/1` matches each side's
  with the base's, and then the two sides' new ones with each other, by an
  id of their own, else equal fields and steps, else the most steps in
  common or the same conditions, else, when as many are left on both, their
  order. A matched one has the base's key, `branch:0` for the base's first;
  one only the pipeline has is `branch:theirs-<n>`, one only the draft has
  `branch:mine-<n>`.
  """

  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node

  @type key ::
          {:section, String.t()} | {:node, String.t()} | {:lane, String.t(), String.t()}
  @type place :: {key(), String.t()}
  @type entry :: %{own: map(), list: place(), raw: map(), order: non_neg_integer()}
  @type t :: %{entries: %{key() => entry()}, lists: %{place() => [key()]}}

  @doc "The three versions, their lanes under the same keys."
  @spec build(map()) :: %{base: t(), theirs: t(), mine: t()}
  def build(sections) do
    containers = Map.new(sections, fn {side, version} -> {side, containers(version)} end)

    lanes =
      for {_id, slot} = at <- containers |> Map.values() |> Enum.flat_map(&Map.keys/1),
          uniq: true,
          into: %{},
          do:
            {at, lane_keys(slot, Map.new(containers, fn {side, found} -> {side, found[at]} end))}

    Map.new(sections, fn {side, version} ->
      {side, index(version, &get_in(lanes, [&1, side]))}
    end)
  end

  @doc "What `key` stands in, from its own container outwards."
  @spec ancestors(t(), key()) :: [key()]
  def ancestors(tree, key) do
    case tree.entries[key] do
      nil -> []
      %{list: {parent, _slot}} -> [parent | ancestors(tree, parent)]
    end
  end

  @doc "`key` and everything in it, in walk order."
  @spec subtree(t(), key()) :: [key()]
  def subtree(tree, key) do
    tree.entries
    |> Map.keys()
    |> Enum.filter(&(&1 == key or key in ancestors(tree, &1)))
    |> Enum.sort_by(&tree.entries[&1].order)
  end

  @doc "A key as a person can read it: a step's id, `choice-1/branch:0`."
  @spec name(key()) :: String.t()
  def name({:section, name}), do: name
  def name({:node, id}), do: id
  def name({:lane, id, lane}), do: "#{id}/#{lane}"

  @doc "A list's name: `before`, `try-1/steps`, `choice-1/branch:0`."
  @spec list_name(place()) :: String.t()
  def list_name({{:node, id}, slot}), do: "#{id}/#{slot}"
  def list_name({key, _slot}), do: name(key)

  @doc """
  A node's own fields: without its id and the steps in it, but with what
  its branches and catches say. What makes two nodes with different ids
  the same one (`DraftMerge.Ids`).
  """
  @spec shape(map()) :: map()
  def shape(node) do
    lanes = for {slot, lanes} <- lanes(node), do: {slot, Enum.map(lanes, &lane_own/1)}
    node |> own() |> Map.put(:lanes, lanes)
  end

  # ── reading a version ───────────────────────────────────────────────────

  defp index(sections, lane_keys) do
    {tree, _order} =
      Enum.reduce(Flow.names(), {%{entries: %{}, lists: %{}}, 0}, fn name, acc ->
        nodes(sections[name], {{:section, name}, "steps"}, lane_keys, acc)
      end)

    tree
  end

  defp nodes(nodes, list, lane_keys, acc) do
    keyed = Enum.map(List.wrap(nodes), &{{:node, Node.id(&1)}, &1})

    Enum.reduce(keyed, put_list(acc, list, keyed), fn {{:node, id} = key, node}, acc ->
      acc = put_entry(acc, key, own(node), list, node)

      acc =
        if holds_steps?(node), do: nodes(node["steps"], {key, "steps"}, lane_keys, acc), else: acc

      node
      |> lanes()
      |> Enum.reduce(acc, fn {slot, lanes}, acc ->
        lanes(id, slot, lanes, lane_keys, acc)
      end)
    end)
  end

  defp lanes(id, slot, lanes, lane_keys, acc) do
    names = if slot in ["branches", "catches"], do: lane_keys.({id, slot}), else: [slot]
    keyed = names |> Enum.map(&{:lane, id, &1}) |> Enum.zip(lanes)
    list = {{:node, id}, slot}

    Enum.reduce(keyed, put_list(acc, list, keyed), fn {key, lane}, acc ->
      nodes(
        lane["steps"],
        {key, "steps"},
        lane_keys,
        put_entry(acc, key, lane_own(lane), list, lane)
      )
    end)
  end

  defp put_list({tree, order}, list, keyed),
    do: {put_in(tree.lists[list], Enum.map(keyed, &elem(&1, 0))), order}

  defp put_entry({tree, order}, key, own, list, raw) do
    entry = %{own: own, list: list, raw: raw, order: order}
    {put_in(tree.entries[key], entry), order + 1}
  end

  # A container whose one list of steps is always there.
  defp holds_steps?(node), do: Node.type(node) not in [:step, :choice]

  # The lanes of a node, by the slot that holds them.
  defp lanes(node) do
    case Node.type(node) do
      :choice ->
        otherwise = if is_list(node["otherwise"]), do: [%{"steps" => node["otherwise"]}], else: []
        [{"branches", maps(node["branches"])}, {"otherwise", otherwise}]

      :try ->
        [{"catches", maps(node["catches"])}]

      :step ->
        [{"each", if(Node.inline_scope?(node), do: [%{"steps" => node["steps"]}], else: [])}]

      _guard ->
        []
    end
  end

  defp maps(list), do: list |> List.wrap() |> Enum.filter(&is_map/1)

  defp own(node) do
    held =
      case Node.type(node) do
        :choice -> ~w(branches otherwise)
        :try -> ~w(steps catches)
        _other -> ~w(steps)
      end

    Map.drop(node, ["id" | held])
  end

  defp lane_own(lane), do: Map.delete(lane, "steps")

  # ── matching branches and catches ───────────────────────────────────────

  # Every choice's branches and try's catches, by the container's id and the
  # list's name.
  defp containers(sections) do
    for name <- Flow.names(),
        {node, _path} <- Node.flatten(sections[name] || [], name),
        {slot, lanes} when slot in ["branches", "catches"] <- lanes(node),
        into: %{},
        do: {{Node.id(node), slot}, lanes}
  end

  defp lane_keys(slot, containers) do
    word = if slot == "branches", do: "branch", else: "catch"
    [base, theirs, mine] = Enum.map([:base, :theirs, :mine], &(containers[&1] || []))

    base_keys = keys(base, [], word, "")
    theirs_keys = keys(theirs, match(base, theirs, base_keys), word, "theirs-")
    found = match(base, mine, base_keys)

    # What the pipeline added too: the same container added on both sides
    # is matched as with a base, a branch added on both only when it is
    # the same or has the same id.
    added =
      for {lane, key} <- Enum.zip(theirs, theirs_keys), key not in base_keys, do: {lane, key}

    {added_lanes, added_keys} = Enum.unzip(added)

    left = for {lane, nil} <- Enum.zip(mine, found), do: lane

    again =
      if containers.base == nil,
        do: match(added_lanes, left, added_keys),
        else: pass(added_lanes, left, added_keys, &(same_id(&1, &2) + same_lane(&1, &2)))

    found = fill(found, again)

    %{
      base: base_keys,
      theirs: theirs_keys,
      mine: keys(mine, found, word, "mine-")
    }
  end

  # The key of each lane: the one found for it, or a new one by its place.
  defp keys(lanes, found, word, prefix) do
    lanes
    |> Enum.with_index()
    |> Enum.map(fn {_lane, index} -> Enum.at(found, index) || "#{word}:#{prefix}#{index}" end)
  end

  defp fill([nil | found], [key | again]), do: [key | fill(found, again)]
  defp fill([key | found], again), do: [key | fill(found, again)]
  defp fill([], _again), do: []

  # For each of `lanes` the key of the one of `known` it is, or nil.
  defp match(known, lanes, keys) do
    [&same_id/2, &same_lane/2, &likeness/2]
    |> Enum.reduce(List.duplicate(nil, length(lanes)), fn score, found ->
      again(known, lanes, keys, found, score)
    end)
    |> pair_rest(keys)
  end

  defp again(known, lanes, keys, found, score) do
    free = for {lane, key} <- Enum.zip(known, keys), key not in found, do: {lane, key}
    {free_lanes, free_keys} = Enum.unzip(free)
    left = for {lane, nil} <- Enum.zip(lanes, found), do: lane
    fill(found, pass(free_lanes, left, free_keys, score))
  end

  # Pairs the best scored first, each once; a score of 0 is no match. Equal
  # scores go to the pair closest in place.
  defp pass(known, lanes, keys, score) do
    pairs =
      for {a, i} <- Enum.with_index(known),
          {b, j} <- Enum.with_index(lanes),
          s = score.(a, b),
          s > 0,
          do: {{-s, abs(i - j), i, j}, i, j}

    taken =
      pairs
      |> Enum.sort()
      |> Enum.reduce(%{}, fn {_rank, i, j}, taken ->
        if Map.has_key?(taken, j) or i in Map.values(taken), do: taken, else: Map.put(taken, j, i)
      end)

    for {_lane, j} <- Enum.with_index(lanes), do: taken[j] && Enum.at(keys, taken[j])
  end

  defp pair_rest(found, keys) do
    free = keys -- found
    if length(free) == Enum.count(found, &is_nil/1), do: fill(found, free), else: found
  end

  defp same_id(%{"id" => id}, %{"id" => id}) when is_binary(id), do: 1
  defp same_id(_a, _b), do: 0

  defp same_lane(a, b),
    do: if(lane_own(a) == lane_own(b) and step_ids(a) == step_ids(b), do: 1, else: 0)

  defp likeness(a, b) do
    shared = Enum.count(step_ids(a), &(&1 in step_ids(b)))
    conditions = if a["when"] not in [nil, []] and a["when"] == b["when"], do: 1, else: 0
    2 * shared + conditions
  end

  defp step_ids(lane), do: Node.ids(List.wrap(lane["steps"]))
end
