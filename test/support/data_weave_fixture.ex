defmodule ReactiveProxy.DataWeaveFixture do
  @moduledoc """
  The DataWeave acceptance fixture of the Map and Script plugins: the Mule
  mapping in `test/support/fixtures/dataweave/item_mapping.dwl`, a
  generated `resultSet1` input, and the output DataWeave gives for it.

  The expected output is built here independently of both plugins, by the
  rules DataWeave's `payload.resultSet1 map (item) -> { … }` follows: one
  object per item, keys in the mapping's order, and a field the item does
  not have (or holds null) written as null with its key kept. A one-element
  array maps to a one-element array.

  The input is deterministic. Every seventh item lacks some fields, every
  eleventh holds an explicit null, every thirteenth carries a key the
  mapping ignores; values mix integers, floats, booleans and non-ASCII
  strings.
  """

  alias Jason.OrderedObject

  @dwl Path.expand("fixtures/dataweave/item_mapping.dwl", __DIR__)
  @external_resource @dwl

  @mapping @dwl
           |> File.read!()
           |> then(&Regex.scan(~r/^\s*(\w+): item\.(\w+),?$/m, &1))
           |> Enum.map(fn [_line, to, from] -> {to, from} end)

  @doc "The mapping's `{to, from}` pairs in order (30 of them)."
  @spec mapping() :: [{String.t(), String.t()}]
  def mapping, do: @mapping

  @doc "The DataWeave source, as Mule would run it."
  @spec dataweave() :: String.t()
  def dataweave, do: File.read!(@dwl)

  @doc "The mapping as Map step settings."
  @spec map_settings(String.t()) :: map()
  def map_settings(direction \\ "response") do
    %{
      "direction" => direction,
      "each" => "resultSet1",
      "fields" => Enum.map(@mapping, fn {to, from} -> %{"to" => to, "from" => from} end)
    }
  end

  @doc "The mapping as a Script step's Lua source."
  @spec lua_source() :: String.t()
  def lua_source do
    pairs = Enum.map_join(@mapping, ",\n", fn {to, from} -> ~s(    "#{to}", item.#{from}) end)

    """
    return map(payload.resultSet1, function(item)
      return obj(
    #{pairs})
    end)
    """
  end

  @doc "The mapping as Script step settings."
  @spec script_settings(String.t()) :: map()
  def script_settings(direction \\ "response"),
    do: %{"direction" => direction, "language" => "lua", "source" => lua_source()}

  @doc "`count` generated items under `resultSet1`, as JSON text."
  @spec input(pos_integer()) :: binary()
  def input(count) do
    Jason.encode!(%OrderedObject{
      values: [
        {"status", "OK"},
        {"resultSet1", Enum.map(1..count, &item/1)},
        {"count", count}
      ]
    })
  end

  @doc "What DataWeave returns for `input(count)`, decoded."
  @spec expected(pos_integer()) :: [OrderedObject.t()]
  def expected(count) do
    count
    |> input()
    |> Jason.decode!(objects: :ordered_objects)
    |> then(&field(&1, "resultSet1"))
    |> Enum.map(fn item ->
      %OrderedObject{values: Enum.map(@mapping, fn {to, from} -> {to, field(item, from)} end)}
    end)
  end

  defp field(%OrderedObject{values: values}, key) do
    case List.keyfind(values, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp item(i) do
    values =
      @mapping
      |> Enum.with_index()
      |> Enum.map(fn {{_to, from}, j} -> {from, value(i, j, from)} end)

    values =
      cond do
        rem(i, 7) == 0 ->
          Enum.reject(values, fn {from, _v} -> from in ~w(ItemDescriptionLong Vat Weight) end)

        rem(i, 11) == 0 ->
          List.keyreplace(values, "SupplierId", 0, {"SupplierId", nil})

        rem(i, 13) == 0 ->
          [{"Ignored", "not mapped"} | values]

        true ->
          values
      end

    %OrderedObject{values: values}
  end

  defp value(i, j, from) do
    case rem(j, 5) do
      0 -> i * 100 + j
      1 -> "#{from} #{i} – åäö ✓"
      2 -> (i + j) / 8
      3 -> rem(i + j, 2) == 0
      4 -> "#{String.slice(from, 0, 3)}-#{i}"
    end
  end
end
