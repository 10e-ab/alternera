defmodule Alternera.Conversations.Changes.NormalizeSuggestions do
  @moduledoc """
  Keeps `suggestions` in their stored shape: string keys `id`, `answer`,
  `value`, `reason`, `starts_on` (an ISO date the change starts on, or nil
  for now), `state` (`open`, `applied`, `dismissed`) and `version`, the
  request's version it was suggested against (nil on one from before it
  was kept), an id on each, and
  no entry without an answer key.
  """

  use Ash.Resource.Change

  @states ~w(open applied dismissed)

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :suggestions) do
      list when is_list(list) ->
        Ash.Changeset.force_change_attribute(changeset, :suggestions, normalize(list))

      _ ->
        changeset
    end
  end

  @doc "The suggestions in their stored shape."
  @spec normalize([map()]) :: [map()]
  def normalize(list) do
    list
    |> Enum.map(fn raw -> Map.new(raw, fn {key, value} -> {to_string(key), value} end) end)
    |> Enum.filter(&(is_binary(&1["answer"]) and &1["answer"] != ""))
    |> Enum.map(fn s ->
      %{
        "id" => text(s["id"]) || Ecto.UUID.generate(),
        "answer" => s["answer"],
        "value" => s["value"],
        "reason" => text(s["reason"]),
        "starts_on" => day(s["starts_on"]),
        "state" => if(to_string(s["state"]) in @states, do: to_string(s["state"]), else: "open"),
        "version" => if(is_integer(s["version"]), do: s["version"])
      }
    end)
  end

  defp day(%Date{} = date), do: Date.to_iso8601(date)

  defp day(value) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> Date.to_iso8601(date)
      {:error, _} -> nil
    end
  end

  defp day(_value), do: nil

  defp text(nil), do: nil

  defp text(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp text(value), do: to_string(value)
end
