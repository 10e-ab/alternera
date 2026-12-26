defmodule Alternera.Editing.DraftMerge.Implementation do
  @moduledoc """
  The one rule of a merge (`Editing.DraftMerge`) that is about a whole
  section: a Continue or an Upstream stands alone in Implementation, or
  alone in a Try or a cache there (`Pipelines.FlowCheck`), so what one side
  put in its place cannot be merged with it. One side's Implementation is
  taken whole, and `set_aside/2` takes the other's out of the merge.
  """

  alias Alternera.Editing.DraftMerge.Tree
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node

  @section {:section, "implementation"}

  @doc "Whether Implementation holds a pivot with steps beside it, in a Try or a cache too."
  @spec pivot_beside_steps?(map()) :: boolean()
  def pivot_beside_steps?(sections), do: beside?(sections["implementation"] || [])

  defp beside?(nodes) do
    (match?([_one, _more | _rest], nodes) and Enum.any?(nodes, &holds_pivot?/1)) or
      Enum.any?(nodes, &beside?(wrapped(&1)))
  end

  defp holds_pivot?(node), do: Flow.pivot?(node) or Enum.any?(wrapped(node), &holds_pivot?/1)

  defp wrapped(node), do: if(Node.type(node) in [:try, :cache], do: node["steps"] || [], else: [])

  @doc """
  `trees` with `side` as if it had not touched the Implementation: what it
  put there is gone, what the base has there is back. A step it moved out
  of there stays where it went. One it moved in stands where the base has
  it, with the changes `side` made to it, and holds what the base has in
  it: what was removed from it may stand there under a new id.
  """
  @spec set_aside(%{base: Tree.t(), theirs: Tree.t(), mine: Tree.t()}, :theirs | :mine) :: map()
  def set_aside(trees, side) do
    %{^side => tree, base: base} = trees
    {aside, kept} = Map.split_with(tree.entries, fn {key, _entry} -> inside?(tree, key) end)

    back =
      for {key, entry} <- aside, was = base.entries[key], into: %{} do
        if inside?(base, key) or form(entry) != form(was),
          do: {key, was},
          else: {key, %{entry | list: was.list}}
      end

    # What it took out of there, or out of a container it moved in.
    taken_out =
      Map.filter(base.entries, fn {key, _entry} ->
        not is_map_key(tree.entries, key) and
          base
          |> Tree.ancestors(key)
          |> Enum.find(&(&1 == @section or is_map_key(tree.entries, &1)))
          |> then(&(&1 == @section or is_map_key(aside, &1)))
      end)

    entries = kept |> Map.merge(back) |> Map.merge(taken_out)
    %{trees | side => %{entries: entries, lists: lists(entries, tree, base, aside)}}
  end

  defp inside?(tree, key), do: @section in Tree.ancestors(tree, key)

  # What decides which lists a node holds.
  defp form(%{raw: raw}), do: {Node.type(raw), Node.inline_scope?(raw)}

  # Each list in the order `tree` had it, with what is back in it after the
  # step it follows in the base; the lists set aside as the base has them.
  defp lists(entries, tree, base, aside) do
    entries
    |> Enum.group_by(fn {_key, entry} -> entry.list end, fn {key, _entry} -> key end)
    |> Map.new(fn {{parent, _slot} = list, keys} ->
      own =
        if parent == @section or is_map_key(aside, parent),
          do: [],
          else: Enum.filter(Map.get(tree.lists, list, []), &(&1 in keys))

      {order, _previous} =
        base.lists
        |> Map.get(list, [])
        |> Enum.filter(&(&1 in keys))
        |> Enum.reduce({own, nil}, fn key, {order, previous} ->
          if key in order, do: {order, key}, else: {put_after(order, previous, key), key}
        end)

      {list, order}
    end)
  end

  defp put_after(order, nil, key), do: [key | order]

  defp put_after(order, previous, key),
    do: List.insert_at(order, Enum.find_index(order, &(&1 == previous)) + 1, key)
end
