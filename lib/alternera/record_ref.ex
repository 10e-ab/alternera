defmodule Alternera.RecordRef do
  @moduledoc """
  Which record a caller means: by its id, or by its name (a system also by
  its key, a recipe by its slug). A script that works against several
  installations names a record the same way in each; its id differs.

  An id wins. A name is matched exactly, then ignoring case. A name that
  fits several is refused with their ids, never guessed at.
  """

  @typedoc "A row to choose among: an id, a name and for some kinds a key."
  @type row :: %{required(:id) => term(), required(:name) => term(), optional(:key) => term()}

  @doc """
  The one of `rows` that `value` names, or why none is: `:not_found` or
  `:ambiguous`, with a sentence that calls the record a `what`.
  """
  @spec pick([row()], String.t(), String.t()) ::
          {:ok, row()} | {:error, {:not_found | :ambiguous, String.t()}}
  def pick(rows, value, what) do
    value = String.trim(value)
    folded = String.downcase(value)

    [
      &(to_string(&1.id) == folded),
      &(value in names(&1)),
      &(folded in Enum.map(names(&1), fn name -> String.downcase(name) end))
    ]
    |> Enum.find_value([], fn match ->
      case Enum.filter(rows, match) do
        [] -> nil
        found -> found
      end
    end)
    |> one(value, what)
  end

  defp one([row], _value, _what), do: {:ok, row}

  defp one([], value, what),
    do: {:error, {:not_found, "No #{what} has the id or name #{inspect(value)}"}}

  defp one(rows, value, what) do
    {:error,
     {:ambiguous,
      "#{length(rows)} #{what}s are named #{inspect(value)}: name one by its id (" <>
        Enum.map_join(rows, ", ", &to_string(&1.id)) <> ")"}}
  end

  defp names(row),
    do: for(key <- [:name, :key], value = Map.get(row, key), do: to_string(value))
end
