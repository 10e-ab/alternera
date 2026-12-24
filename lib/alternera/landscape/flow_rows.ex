defmodule Alternera.Landscape.FlowRows do
  @moduledoc """
  The rows that say how systems take part in something and what moves
  between them: `systems` (`%{"id", "role"}`), `flows` and `data_rows`.
  A request holds them (`Alternera.Intakes.Intake`) and a spec holds its
  flows and data rows (`Alternera.Specs.Spec`), in one shape, so one
  picture and one set of tables serve both. The rules are here, in the
  registry's boundary, because both owners may depend on it and neither
  on the other.

  `normalize/3` keeps a list of rows to their own keys, all strings,
  trimmed, and drops a row without its main column (a system's `id`, a
  flow's `name`, a data row's `what`).

  A flow's `from` and `to` are lists of system ids (a single id is taken
  as a list of one; blanks and repeats go). Left out, they mean every
  sender and every system on the far side; an empty list means none: the
  flow starts or ends in Alternera itself. `no_caller` ("true") says
  nothing is known to start the flow. `comes_through` and `goes_through`
  are one system id each (`Alternera.Landscape.FlowPath` reads them all).
  A data row's `from` and `to` are words, not ids.

  With `ids: true` each row also carries a stable `"id"`: the one it came
  with, or a new UUID when it has none or repeats an earlier row's. With
  `held:` (the rows the owner holds now) a row that comes without an id
  takes the id of the held row it is: the one with the same content, else
  the one with the same main column, so a form or a tool that sends rows
  back without their ids does not renumber them.
  """

  require Ash.Query
  require Logger

  @roles ~w(sends receives sends_receives looked_up between other)
  @keys %{
    systems: {~w(id role), "id"},
    flows:
      {~w(starts_when name does pipeline_id from no_caller comes_through goes_through to), "name"},
    data_rows: {~w(what from to sensitivity note), "what"}
  }

  # The keys that hold lists of ids, per field.
  @lists %{flows: ~w(from to)}

  # A row may come with atom keys too; these are made here, at compile
  # time, so reading one never depends on the atom existing already.
  @atoms for {_field, {keys, _main}} <- @keys,
             key <- ["id" | keys],
             into: %{},
             do: {key, String.to_atom(key)}

  @type field :: :systems | :flows | :data_rows

  @doc "The roles a system plays in a request or a spec."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "The fields `normalize/3` knows."
  @spec fields() :: [field()]
  def fields, do: Map.keys(@keys)

  @doc "The keys a row of `field` may carry (without `\"id\"`, which `ids: true` adds)."
  @spec keys(field()) :: [String.t()]
  def keys(field), do: @keys |> Map.fetch!(field) |> elem(0)

  @doc "The rows of `field` cleaned (see the module doc); `ids: true` gives each a stable `\"id\"`."
  @spec normalize(field(), term(), keyword()) :: [map()]
  def normalize(field, rows, opts \\ []) do
    {keys, main} = Map.fetch!(@keys, field)
    lists = Map.get(@lists, field, [])

    rows =
      rows
      |> List.wrap()
      |> Enum.map(&{&1, row(&1, keys, lists)})
      |> Enum.reject(fn {_given, row} -> Map.get(row, main, "") == "" end)

    if Keyword.get(opts, :ids, false),
      do: with_ids(rows, held(opts[:held]), main),
      else: Enum.map(rows, &elem(&1, 1))
  end

  defp held(rows), do: for(%{"id" => id} = row when is_binary(id) <- List.wrap(rows), do: row)

  @doc "The first of the `systems` rows whose role is not one of `roles/0`, or nil."
  @spec bad_role([map()]) :: map() | nil
  def bad_role(systems), do: Enum.find(systems, &(&1["role"] not in [nil | @roles]))

  @doc """
  Which of the pipeline `ids` are not pipelines of the tenant: `{:ok,
  missing}`, or `:error` when they could not be read (logged).
  """
  @spec foreign_pipelines(String.t(), [String.t()]) :: {:ok, [String.t()]} | :error
  def foreign_pipelines(_tenant_id, []), do: {:ok, []}

  def foreign_pipelines(tenant_id, ids) do
    uuids = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    Alternera.Pipelines.Pipeline
    |> Ash.Query.filter(id in ^uuids)
    |> Ash.Query.select([:id])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        found = MapSet.new(pipelines, &to_string(&1.id))
        {:ok, Enum.reject(ids, &(&1 in found))}

      {:error, error} ->
        Logger.error("Reading the pipelines that flows name failed: #{inspect(error)}")
        :error
    end
  end

  defp with_ids(rows, held, main) do
    # The ids the rows came with are theirs: no other row is given one.
    named = for {given, _row} <- rows, id = given_id(given), into: MapSet.new(), do: id

    {rows, _seen} =
      Enum.map_reduce(rows, {MapSet.new(), named}, fn {given, row}, {seen, taken} ->
        id =
          case given_id(given) do
            id when is_binary(id) -> if id in seen, do: Ecto.UUID.generate(), else: id
            nil -> held_id(row, held, taken, main) || Ecto.UUID.generate()
          end

        {Map.put(row, "id", id), {MapSet.put(seen, id), MapSet.put(taken, id)}}
      end)

    rows
  end

  defp held_id(_row, [], _taken, _main), do: nil

  defp held_id(row, held, taken, main) do
    free = Enum.reject(held, &(&1["id"] in taken))

    case Enum.find(free, &(Map.delete(&1, "id") == row)) ||
           Enum.find(free, &(&1[main] == row[main])) do
      %{"id" => id} -> id
      nil -> nil
    end
  end

  defp given_id(row) do
    case row["id"] || row[:id] do
      id when is_binary(id) -> if String.trim(id) == "", do: nil, else: String.trim(id)
      _none -> nil
    end
  end

  defp row(row, keys, lists) when is_map(row) do
    for key <- keys,
        value = row[key] || row[Map.fetch!(@atoms, key)],
        value = clean(value, key in lists),
        value not in [nil, ""],
        into: %{},
        do: {key, value}
  end

  defp row(_row, _keys, _lists), do: %{}

  defp clean(value, false) when is_binary(value), do: String.trim(value)
  # One id is a list of one; a blank is left out (every system).
  defp clean(value, true) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> [id]
    end
  end

  # An empty list stays (none: Alternera itself); a list of blanks alone is
  # left out, as a blank is.
  defp clean([], true), do: []

  defp clean(values, true) when is_list(values) do
    case values
         |> Enum.filter(&is_binary/1)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
         |> Enum.uniq() do
      [] -> nil
      ids -> ids
    end
  end

  defp clean(_value, _list?), do: nil
end
