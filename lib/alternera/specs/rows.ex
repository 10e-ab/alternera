defmodule Alternera.Specs.Rows do
  @moduledoc """
  A spec's landscape rows (`Spec.flows`, `Spec.data_rows`) as lists to
  work on: a row found, put or removed by its `"id"`, and which rows use
  a system.

  A flow uses a system when it names its id in `from`, `to`,
  `comes_through` or `goes_through`. A data row's `from` and `to` are
  words, so it uses a system when one of them is the system's name,
  whatever its case.
  """

  @flow_ends ~w(from comes_through goes_through to)

  @doc "The row with this id, or nil."
  @spec find([map()], String.t()) :: map() | nil
  def find(rows, id), do: Enum.find(rows, &(&1["id"] == id))

  @doc """
  `rows` with `row` in the place of the one that has its id, or added at
  `index` (from 0; nil: last) when none has. With an `index`, a row that
  is there moves to it.
  """
  @spec put([map()], map(), non_neg_integer() | nil) :: [map()]
  def put(rows, %{"id" => id} = row, index) do
    at = Enum.find_index(rows, &(&1["id"] == id))

    cond do
      is_nil(at) -> List.insert_at(rows, index || length(rows), row)
      is_nil(index) -> List.replace_at(rows, at, row)
      true -> rows |> List.delete_at(at) |> List.insert_at(index, row)
    end
  end

  @doc "`rows` without the one that has this id."
  @spec remove([map()], String.t()) :: [map()]
  def remove(rows, id), do: Enum.reject(rows, &(&1["id"] == id))

  @doc "The flows that name the system `id` at one of their ends."
  @spec flows_using([map()], String.t()) :: [map()]
  def flows_using(flows, id),
    do: Enum.filter(flows, fn flow -> Enum.any?(@flow_ends, &(id in List.wrap(flow[&1]))) end)

  @doc "The data rows whose `from` or `to` is one of the system's `names`, whatever its case."
  @spec data_using([map()], [String.t() | nil]) :: [map()]
  def data_using(data_rows, names) do
    names = for name <- names, is_binary(name), into: MapSet.new(), do: fold(name)

    Enum.filter(data_rows, fn row ->
      Enum.any?(["from", "to"], &(is_binary(row[&1]) and fold(row[&1]) in names))
    end)
  end

  defp fold(text), do: text |> String.trim() |> String.downcase()
end
