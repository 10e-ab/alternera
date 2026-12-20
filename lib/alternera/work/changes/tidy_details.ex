defmodule Alternera.Work.Changes.TidyDetails do
  @moduledoc """
  Keeps a task's lists in their shape, whoever writes them (the page, an
  MCP tool, the import): `steps` as `%{"text", "done"}` with
  blank lines dropped, and `waits_on_ids` without
  the task itself or repeats. More than 50 of either is refused.
  """

  use Ash.Resource.Change

  @max 50
  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> tidy(:steps, &steps/1)
    |> tidy(:waits_on_ids, &waits_on(&1, changeset.data.id))
  end

  defp tidy(changeset, field, fun) do
    if Ash.Changeset.changing_attribute?(changeset, field) do
      value = (Ash.Changeset.get_attribute(changeset, field) || []) |> fun.()

      if length(value) > @max do
        Ash.Changeset.add_error(changeset, field: field, message: "can hold at most #{@max}")
      else
        Ash.Changeset.force_change_attribute(changeset, field, value)
      end
    else
      changeset
    end
  end

  defp steps(lines) do
    for line <- lines,
        text = line |> get("text") |> to_text(),
        text != "" do
      %{"text" => String.slice(text, 0, 500), "done" => get(line, "done") in [true, "true"]}
    end
  end

  defp waits_on(ids, own_id), do: ids |> Enum.reject(&(&1 == own_id)) |> Enum.uniq()

  defp get(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, String.to_existing_atom(key)))

  defp get(_other, _key), do: nil

  defp to_text(nil), do: ""
  defp to_text(text) when is_binary(text), do: String.trim(text)

  defp to_text(value) when is_number(value) or is_atom(value),
    do: value |> to_string() |> String.trim()

  # A map or a list is no step's text: the step is dropped like a blank one.
  defp to_text(_other), do: ""
end
