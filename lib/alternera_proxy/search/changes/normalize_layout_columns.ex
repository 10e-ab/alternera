defmodule AlterneraProxy.Search.Changes.NormalizeLayoutColumns do
  @moduledoc """
  Puts a `TableLayout`'s `columns` into the one shape it is stored in,
  `%{"key" => key, "width" => pixels | nil}`, and refuses a list that is not
  that: no columns, a key that is not a short slug, a key named twice, or a
  width that is not a whole number of pixels between 20 and 4000.
  """

  use Ash.Resource.Change

  @max_columns 50
  @min_width 20
  @max_width 4000

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :columns) do
      {:ok, columns} when is_list(columns) ->
        case normalize(columns) do
          {:ok, normalized} ->
            Ash.Changeset.force_change_attribute(changeset, :columns, normalized)

          {:error, message} ->
            Ash.Changeset.add_error(changeset, field: :columns, message: message)
        end

      _ ->
        changeset
    end
  end

  defp normalize([]), do: {:error, "must show at least one column"}

  defp normalize(columns) when length(columns) > @max_columns,
    do: {:error, "can have at most #{@max_columns} columns"}

  defp normalize(columns) do
    with {:ok, normalized} <- normalize_each(columns),
         :ok <- unique_keys(normalized) do
      {:ok, normalized}
    end
  end

  defp normalize_each(columns) do
    Enum.reduce_while(columns, {:ok, []}, fn column, {:ok, acc} ->
      case normalize_column(column) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp normalize_column(column) when is_map(column) do
    key = Map.get(column, "key", Map.get(column, :key))
    width = Map.get(column, "width", Map.get(column, :width))

    cond do
      not (is_binary(key) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,63}\z/, key)) ->
        {:error, "has a column key that is not a lowercase slug: #{inspect(key)}"}

      not (is_nil(width) or (is_integer(width) and width in @min_width..@max_width)) ->
        {:error,
         "has a width for #{key} that is not a whole number from #{@min_width} to #{@max_width}"}

      true ->
        {:ok, %{"key" => key, "width" => width}}
    end
  end

  defp normalize_column(column),
    do: {:error, "has a column that is not a map: #{inspect(column)}"}

  defp unique_keys(columns) do
    keys = Enum.map(columns, & &1["key"])

    case keys -- Enum.uniq(keys) do
      [] -> :ok
      [dup | _] -> {:error, "names the column #{dup} more than once"}
    end
  end
end
