defmodule Alternera.Testing.CallPairing do
  @moduledoc """
  Says which backend call of one flow answers to which call of another.
  Takes two lists of requests (`RequestDiffer.read/1`) in the order they were
  made.

  Calls are paired by what they are, not by their place, so a call one side
  left out does not shift every pair after it:

    1. calls with the same method, URL and body, the query parameters and
       the keys of a JSON body in any order. A call that repeats is paired in
       order, and pairs never cross: the number below only says which of the
       repeats is left over;
    2. of the calls left, those with the same method, host and path, the
       closest first, so a changed parameter or field is a difference in a
       pair and not one missing and one extra call. Closeness is the share
       of query parameters and body fields two calls have in common;
    3. between calls that are otherwise equal, the sequence number the
       platform gave them (`ALTERNERA-MIGRATION-SEQ`) decides, and their order
       when there is none. The number is not looked at before that: parallel
       calls can share one, and a left-out call shifts it.

  What is left is missing (the old side's) or extra (the new side's).
  Headers take no part in the pairing. A body that could not be read is not
  the same as any other, so its call is paired by step 2.
  """

  alias Alternera.Testing.RequestDiffer

  # A call is compared with every other call to its endpoint, so a large body
  # is judged by a sample of its fields: those with the lowest hashes, which
  # are the same ones on both sides.
  @max_features 1_000

  @type match :: :same_content | :closest | :missing | :extra

  @typedoc "One pair, by the calls' positions in their lists (from 0)."
  @type pair :: %{
          old: non_neg_integer() | nil,
          new: non_neg_integer() | nil,
          match: match()
        }

  @doc """
  The pairs, those with an old call first, in the old calls' order, then
  the extra calls in the new calls' order. Every call is in one of them.
  """
  @spec pair([RequestDiffer.request()], [RequestDiffer.request()]) :: [pair()]
  def pair(old, new) do
    old = Enum.with_index(old)
    new = Enum.with_index(new)

    {same, old, new} = pair_groups(old, new, &content/1, &in_order/2)
    {closest, old, new} = pair_groups(old, new, &endpoint/1, &closest_first/2)

    paired =
      Enum.map(same, &paired(&1, :same_content)) ++
        Enum.map(closest, &paired(&1, :closest)) ++
        Enum.map(old, fn {_call, at} -> %{old: at, new: nil, match: :missing} end)

    Enum.sort_by(paired, & &1.old) ++
      Enum.map(new, fn {_call, at} -> %{old: nil, new: at, match: :extra} end)
  end

  defp paired({old, new}, match), do: %{old: old, new: new, match: match}

  # Pairs the calls whose key is the same with `pairs_of`, and returns the
  # position pairs and the calls left on each side. A nil key pairs with
  # nothing.
  defp pair_groups(old, new, key, pairs_of) do
    new_by_key = Enum.group_by(new, fn {call, _at} -> key.(call) end)

    pairs =
      old
      |> Enum.group_by(fn {call, _at} -> key.(call) end)
      |> Map.delete(nil)
      |> Enum.flat_map(fn {key, olds} -> pairs_of.(olds, Map.get(new_by_key, key, [])) end)

    {pairs, left(old, pairs, 0), left(new, pairs, 1)}
  end

  defp left(calls, pairs, side) do
    taken = MapSet.new(pairs, &elem(&1, side))
    Enum.reject(calls, fn {_call, at} -> MapSet.member?(taken, at) end)
  end

  defp content(call) do
    case body_content(call.body) do
      nil -> nil
      body -> {call.method, call.scheme, call.host, call.path, call.query, body}
    end
  end

  defp body_content(%{json: {:ok, json}}), do: {:json, json}
  defp body_content(%{read: {:ok, body}}), do: {:bytes, body}
  defp body_content(_unreadable), do: nil

  defp endpoint(call), do: {call.method, call.host, call.path}

  # Equal calls, in order. When one side has more of them, the number says
  # which are left over. It never makes two pairs cross: a call left out
  # before them shifts the numbers, and equal calls cannot have changed places.
  defp in_order(olds, news) when length(olds) < length(news),
    do: news |> in_order(olds) |> Enum.map(fn {new_at, old_at} -> {old_at, new_at} end)

  defp in_order(more, fewer), do: in_order(more, length(more), fewer, length(fewer))

  defp in_order(_more, _more_count, [], 0), do: []

  defp in_order(more, more_count, [{call, at} | fewer], fewer_count) do
    # How many can be passed over with enough left for the rest.
    spare = more_count - fewer_count

    skipped =
      more
      |> Enum.take(spare + 1)
      |> Enum.find_index(fn {other, _at} -> same_number?(other, call) end) || 0

    [{_call, more_at} | rest] = Enum.drop(more, skipped)
    [{more_at, at} | in_order(rest, more_count - skipped - 1, fewer, fewer_count - 1)]
  end

  defp same_number?(one, other), do: one.sequence != nil and one.sequence == other.sequence

  defp closest_first(olds, news) do
    olds = Enum.map(olds, fn {call, at} -> {Map.put(call, :features, features(call)), at} end)
    news = Enum.map(news, fn {call, at} -> {Map.put(call, :features, features(call)), at} end)
    greedy(olds, news, &closeness(&1.features, &2.features))
  end

  defp greedy(olds, news, score) do
    candidates =
      for {old, old_at} <- olds, {new, new_at} <- news do
        {-score.(old, new), if(same_number?(old, new), do: 0, else: 1), old_at, new_at}
      end

    candidates
    |> Enum.sort()
    |> Enum.reduce({[], MapSet.new(), MapSet.new()}, fn {_, _, old_at, new_at},
                                                        {pairs, olds, news} = acc ->
      if MapSet.member?(olds, old_at) or MapSet.member?(news, new_at),
        do: acc,
        else: {[{old_at, new_at} | pairs], MapSet.put(olds, old_at), MapSet.put(news, new_at)}
    end)
    |> elem(0)
  end

  defp closeness(old, new) do
    case MapSet.size(MapSet.union(old, new)) do
      0 -> 1.0
      all -> MapSet.size(MapSet.intersection(old, new)) / all
    end
  end

  defp features(call) do
    (Enum.map(call.query, &{:query, &1}) ++ body_features(call.body))
    |> Enum.map(&:erlang.phash2/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.take(@max_features)
    |> MapSet.new()
  end

  defp body_features(%{json: {:ok, json}}), do: fields(json, [])

  defp body_features(%{read: {:ok, body}}),
    do: body |> String.split(["\n", "&"], trim: true) |> Enum.map(&{:text, &1})

  defp body_features(_unreadable), do: []

  defp fields(map, path) when is_map(map) and map_size(map) > 0,
    do: Enum.flat_map(map, fn {key, value} -> fields(value, [key | path]) end)

  defp fields([_ | _] = list, path), do: Enum.flat_map(list, &fields(&1, [:item | path]))
  defp fields(value, path), do: [{:field, path, value}]
end
