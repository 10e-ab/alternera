defmodule AlterneraProxy.Repo.Migrations.ConvertSavedSearchResponseTimeToMs do
  @moduledoc """
  Rewrites the response-time values stored in saved advanced searches from
  microseconds to milliseconds.

  The advanced search field was always labelled "Response Time (ms)", but the
  query builder compared the typed value against the microsecond column as
  it was. The builder now converts milliseconds, which makes the label true
  — and would silently change what every saved search containing that field
  returns, because its number would suddenly mean something a thousand times
  larger.

  What a saved search DID is not ambiguous even where what its author meant
  is: it compared the stored number as microseconds. So each stored value is
  divided by 1000, and the search keeps exactly the threshold it had, now
  expressed in the unit the field shows. A value that does not parse as a
  number is left alone; the builder already refuses it.

  Self-contained on purpose: a migration must not depend on application
  modules that can change after it ships.
  """

  use Ecto.Migration

  import Ecto.Query

  def up, do: rewrite(:up)
  def down, do: rewrite(:down)

  defp rewrite(direction) do
    rows =
      repo().all(
        from(s in "saved_searches",
          where: fragment("?::text LIKE ?", s.query_structure, "%response_time_us%"),
          select: {type(s.id, :binary_id), s.query_structure}
        )
      )

    for {id, structure} <- rows,
        converted = convert_structure(structure, direction),
        converted != structure do
      repo().update_all(
        from(s in "saved_searches", where: s.id == type(^id, :binary_id)),
        set: [query_structure: converted, updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  @doc false
  # Public so the conversion can be tested without a database.
  def convert_structure(structure, direction) when is_map(structure) do
    structure
    |> update_present("conditions", fn
      conditions when is_list(conditions) ->
        Enum.map(conditions, &convert_condition(&1, direction))

      other ->
        other
    end)
    |> update_present("groups", fn
      groups when is_list(groups) -> Enum.map(groups, &convert_structure(&1, direction))
      other -> other
    end)
  end

  def convert_structure(other, _direction), do: other

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  defp convert_condition(
         %{"field" => "response_time_us", "value" => value} = condition,
         direction
       ) do
    case number(value) do
      {:ok, n} -> Map.put(condition, "value", render(scale(n, direction), value))
      :error -> condition
    end
  end

  defp convert_condition(condition, _direction), do: condition

  defp scale(n, :up), do: n / 1000
  defp scale(n, :down), do: n * 1000

  defp number(value) when is_integer(value) or is_float(value), do: {:ok, value}

  defp number(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp number(_value), do: :error

  # Keep the kind the author stored (a string from the builder's input, a
  # number from the API) and a whole value whole: "500", not "500.0".
  defp render(n, original) do
    rounded = Float.round(n * 1.0, 3)
    whole? = rounded == trunc(rounded)

    cond do
      is_binary(original) and whole? -> rounded |> trunc() |> Integer.to_string()
      is_binary(original) -> :erlang.float_to_binary(rounded, [:compact, decimals: 3])
      whole? -> trunc(rounded)
      true -> rounded
    end
  end
end
