defmodule AlterneraProxy.Editing.TestDiff do
  @moduledoc """
  The operations that turn one test document into another
  (`Editing.TestDocument`): what the tests editor sends its session after
  a change, by comparing what it shows with what the session holds. Pure;
  the test counterpart of `Editing.Diff`.

  Field by field, so an editor never sends a value it did not change: a
  condition or a response header row changes by `set_condition` /
  `set_header` per field (a condition losing a field is one
  `replace_condition`), never as a whole. That is what keeps a value the
  viewer sees masked from being written back as its mask.

  Rows are matched by their editing id (`"_eid"` of a condition, `"id"`
  of a header row), entries by name. One entry gone and one new in the
  same list is a rename (`rename_entry`, then `set_entry` if its value
  changed too): the editor renames one at a time.
  """

  alias AlterneraProxy.Editing.TestDocument

  @doc "The operations that make `current` into `wanted`, in order."
  @spec diff(TestDocument.t(), TestDocument.t()) :: [TestDocument.op()]
  def diff(current, wanted) do
    field_ops(current, wanted) ++
      row_ops(current["conditions"] || [], wanted["conditions"] || [], condition_kind()) ++
      row_ops(current["response_headers"] || [], wanted["response_headers"] || [], header_kind()) ++
      Enum.flat_map(
        TestDocument.entry_lists(),
        &entry_ops(&1, current[&1] || %{}, wanted[&1] || %{})
      ) ++
      label_ops(current["labels"] || %{}, wanted["labels"] || %{})
  end

  defp field_ops(current, wanted) do
    for field <- TestDocument.fields(), current[field] != wanted[field] do
      %{"type" => "set_field", "field" => field, "value" => wanted[field]}
    end
  end

  defp condition_kind do
    %{
      key: "_eid",
      # The key a condition is stored under is the document's own.
      ignore: ["_key"],
      add: fn row, index -> %{"type" => "add_condition", "condition" => row, "index" => index} end,
      remove: fn id -> %{"type" => "remove_condition", "id" => id} end,
      set: fn id, field, value ->
        %{"type" => "set_condition", "id" => id, "field" => field, "value" => value}
      end,
      replace: fn id, row -> %{"type" => "replace_condition", "id" => id, "condition" => row} end
    }
  end

  defp header_kind do
    %{
      key: "id",
      ignore: [],
      add: fn row, index -> %{"type" => "add_header", "row" => row, "index" => index} end,
      remove: fn id -> %{"type" => "remove_header", "id" => id} end,
      set: fn id, field, value ->
        %{"type" => "set_header", "id" => id, "field" => field, "value" => value}
      end,
      # A header row always has its three fields: never replaced whole.
      replace: nil
    }
  end

  defp row_ops(current, wanted, kind) do
    key = kind.key
    current = Enum.map(current, &Map.drop(&1, kind.ignore))
    wanted = Enum.map(wanted, &Map.drop(&1, kind.ignore))
    current_by = Map.new(current, &{&1[key], &1})
    wanted_ids = MapSet.new(wanted, & &1[key])

    removals =
      for row <- current, not MapSet.member?(wanted_ids, row[key]), do: kind.remove.(row[key])

    changes =
      wanted
      |> Enum.with_index()
      |> Enum.flat_map(fn {row, index} ->
        case Map.fetch(current_by, row[key]) do
          :error -> [kind.add.(row, index)]
          {:ok, ^row} -> []
          {:ok, before} -> row_changes(before, row, kind)
        end
      end)

    removals ++ changes
  end

  defp row_changes(before, row, kind) do
    id = row[kind.key]
    dropped = Map.keys(before) -- Map.keys(row)

    if dropped != [] and kind.replace do
      [kind.replace.(id, row)]
    else
      for {field, value} <- Enum.sort(row), field != kind.key, Map.get(before, field) != value do
        kind.set.(id, field, value)
      end
    end
  end

  defp entry_ops(list, current, wanted) do
    gone = Map.keys(current) -- Map.keys(wanted)
    new = Map.keys(wanted) -- Map.keys(current)

    {renames, gone, new} =
      case {gone, new} do
        {[from], [to]} ->
          rename = %{"type" => "rename_entry", "list" => list, "from" => from, "to" => to}
          {[rename], [], []}

        _ ->
          {[], gone, new}
      end

    renamed = for %{"from" => from, "to" => to} <- renames, into: %{}, do: {to, from}

    removals =
      for name <- Enum.sort(gone),
          do: %{"type" => "remove_entry", "list" => list, "name" => name}

    sets =
      for {name, value} <- Enum.sort(wanted),
          name in new or Map.get(current, Map.get(renamed, name, name)) != value do
        %{"type" => "set_entry", "list" => list, "name" => name, "value" => value}
      end

    renames ++ removals ++ sets
  end

  defp label_ops(current, wanted) do
    removals =
      for key <- Enum.sort(Map.keys(current) -- Map.keys(wanted)),
          do: %{"type" => "remove_label", "key" => key}

    sets =
      for {key, value} <- Enum.sort(wanted),
          Map.get(current, key) != value,
          do: %{"type" => "set_label", "key" => key, "value" => value}

    removals ++ sets
  end
end
