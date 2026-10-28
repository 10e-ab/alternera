defmodule AlterneraProxy.ExportImport.OrderedMap do
  @moduledoc """
  A map whose keys Ymlr writes in a given order.

  Ymlr writes a map's keys in the order the map enumerates them, which for
  a map of up to 32 keys is sorted. A pipeline export read that way puts a
  choice's `branches` before its `id` and a branch's `steps` before its
  `when`. `order/2` wraps every map in a document, at any depth, in this
  struct with its keys ranked by `rank`: the keys named in `:head` first,
  in that order, then every other key alphabetically, then the keys named
  in `:tail`. The value of a key named in `:plain` is data rather than
  structure (a step's configuration, the labels), so its maps keep every
  key alphabetical, at any depth. It changes only the YAML text; reading it
  back gives the same maps.

  It enumerates as its key-value pairs, which is all Ymlr's map encoder
  needs; both protocol implementations are under `ordered_map/`.
  """

  defstruct pairs: []

  @type rank :: %{head: [String.t()], tail: [String.t()], plain: [String.t()]}

  @doc "Wraps `data`'s maps, at every depth, so their keys come out ranked."
  @spec order(term(), rank()) :: term()
  def order(data, rank) do
    positions =
      Map.new(
        Enum.with_index(rank.head, &{&1, {0, &2}}) ++
          Enum.with_index(rank.tail, &{&1, {2, &2}})
      )

    wrap(data, positions, MapSet.new(rank.plain))
  end

  defp wrap(map, _positions, _plain) when map == %{}, do: map

  defp wrap(map, positions, plain) when is_map(map) and not is_struct(map) do
    pairs =
      map
      |> Enum.map(fn {key, value} ->
        if MapSet.member?(plain, to_string(key)),
          do: {key, wrap(value, %{}, MapSet.new())},
          else: {key, wrap(value, positions, plain)}
      end)
      |> Enum.sort_by(fn {key, _value} ->
        Map.get(positions, to_string(key), {1, to_string(key)})
      end)

    %__MODULE__{pairs: pairs}
  end

  defp wrap(list, positions, plain) when is_list(list),
    do: Enum.map(list, &wrap(&1, positions, plain))

  defp wrap(other, _positions, _plain), do: other
end
