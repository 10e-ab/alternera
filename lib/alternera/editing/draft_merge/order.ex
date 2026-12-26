defmodule Alternera.Editing.DraftMerge.Order do
  @moduledoc """
  The order of one list of a merge (`Editing.DraftMerge`): the names it
  keeps, in the order one side has them, with what only the other side has
  put in after the neighbour it stands behind there.

  The order is the pipeline's, unless only the draft changed the order of
  what both have. Changed on both, differently, it is an `:order` conflict.
  Where both put something new at the same place, the pipeline's comes
  first.
  """

  alias Alternera.Editing.DraftMerge.Conflicts

  @doc """
  The names of `members` in order, by `lists` (`base`, `theirs` and
  `mine`), and what both sides added at one place, `%{theirs: names, mine:
  names}` or nil. `name` names the list in a conflict.
  """
  @spec merge(map(), [term()], String.t(), Conflicts.t(), (term() -> String.t())) ::
          {[term()], map() | nil, Conflicts.t()}
  def merge(lists, members, name, acc, label \\ & &1) do
    members = MapSet.new(members)
    lists = Map.new(lists, fn {side, list} -> {side, Enum.filter(list, &(&1 in members))} end)
    both = MapSet.new(lists.theirs) |> MapSet.intersection(MapSet.new(lists.mine))

    {side, acc} = spine(lists, both, name, acc, label)
    {order, met} = insert(lists[side], lists[Conflicts.other(side)], both, side)
    {order, same_place(met, side), acc}
  end

  defp spine(lists, both, name, acc, label) do
    shared = Map.new(lists, fn {side, list} -> {side, Enum.filter(list, &(&1 in both))} end)
    old = MapSet.new(shared.base)
    kept = fn side -> Enum.filter(shared[side], &(&1 in old)) end

    cond do
      shared.theirs == shared.mine ->
        {:theirs, acc}

      kept.(:mine) == shared.base and kept.(:theirs) != shared.base ->
        {:theirs, acc}

      kept.(:theirs) == shared.base and kept.(:mine) != shared.base ->
        {:mine, acc}

      true ->
        values = Map.new(lists, fn {side, list} -> {side, Enum.map(list, label)} end)

        Conflicts.decide(
          acc,
          Map.merge(values, %{key: "order:#{name}", kind: :order, name: name})
        )
    end
  end

  # `list`'s own names put into `spine`, and those that met names only the
  # spine has at the same place: `{the spine's, list's}`.
  defp insert(spine, list, both, side) do
    {order, _previous, met} =
      Enum.reduce(list, {spine, nil, {[], [], false}}, fn name, {order, previous, met} ->
        if name in both do
          {order, name, put_elem(met, 2, false)}
        else
          at = if previous == nil, do: 0, else: Enum.find_index(order, &(&1 == previous)) + 1
          beside = order |> Enum.drop(at) |> Enum.take_while(&(&1 not in both))
          at = if side == :theirs, do: at + length(beside), else: at
          {List.insert_at(order, at, name), name, met(met, beside, name)}
        end
      end)

    {order, met}
  end

  # The third says that the name before met one, and this one with it.
  defp met({_spine, _own, false} = met, [], _name), do: met

  defp met({spine, own, _met?}, beside, name),
    do: {Enum.uniq(spine ++ beside), own ++ [name], true}

  defp same_place({[], [], _met?}, _side), do: nil
  defp same_place({spine, own, _met?}, :theirs), do: %{theirs: spine, mine: own}
  defp same_place({spine, own, _met?}, :mine), do: %{theirs: own, mine: spine}
end
