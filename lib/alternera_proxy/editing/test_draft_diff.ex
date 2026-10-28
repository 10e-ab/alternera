defmodule AlterneraProxy.Editing.TestDraftDiff do
  @moduledoc """
  What a draft changed against the saved test, item by item, and who
  changed each item. Pure; the test counterpart of `Editing.DraftDiff`,
  with the same item shape (`DraftDiff.item/0`):

    * a field of the test: node `"meta"`, field the field;
    * a label: node `"labels"`, field the key;
    * the conditions: node `"match"`, field `"conditions"`, one item;
    * a response header row: node `"response_headers"`, field the row's
      name, `:added`, `:removed` or `:changed`;
    * a request header or query parameter: node the list, field the name.

  Who: the session's log since the last save (`DraftDiff.since_rebase/1`),
  matched by what each entry touched. Items carry values, as the version
  history does; the log itself never holds one.
  """

  alias AlterneraProxy.Editing.DraftDiff
  alias AlterneraProxy.Editing.TestDocument

  @condition_ops ~w(add_condition remove_condition set_condition replace_condition)
  @header_ops ~w(add_header remove_header set_header)
  @entry_ops ~w(set_entry remove_entry rename_entry)

  @doc "The draft's changes against `base`, each with who made it."
  @spec diff(TestDocument.t(), TestDocument.t(), [map()]) :: [DraftDiff.item()]
  def diff(base, draft, log) do
    log = DraftDiff.since_rebase(log)

    (field_items(base, draft) ++
       map_items("labels", base, draft) ++
       condition_items(base, draft) ++
       header_items(base, draft) ++
       Enum.flat_map(TestDocument.entry_lists(), &map_items(&1, base, draft)))
    |> Enum.map(&attribute(&1, log))
  end

  defp field_items(base, draft) do
    for field <- TestDocument.fields(), base[field] != draft[field] do
      item(:changed, "meta", field, base[field], draft[field])
    end
  end

  defp map_items(node, base, draft) do
    from = base[node] || %{}
    to = draft[node] || %{}

    for key <- Enum.sort(Enum.uniq(Map.keys(from) ++ Map.keys(to))),
        Map.get(from, key) != Map.get(to, key) do
      item(:changed, node, key, Map.get(from, key), Map.get(to, key))
    end
  end

  defp condition_items(base, draft) do
    from = strip(base["conditions"] || [])
    to = strip(draft["conditions"] || [])
    if from == to, do: [], else: [item(:changed, "match", "conditions", from, to)]
  end

  defp header_items(base, draft) do
    from = Map.new(base["response_headers"] || [], &{&1["id"], &1})
    to = draft["response_headers"] || []
    to_ids = MapSet.new(to, & &1["id"])

    removed =
      for row <- base["response_headers"] || [], not MapSet.member?(to_ids, row["id"]) do
        header_item(:removed, row, row, nil)
      end

    changed =
      Enum.flat_map(to, fn row ->
        case Map.fetch(from, row["id"]) do
          :error -> [header_item(:added, row, nil, row)]
          {:ok, ^row} -> []
          {:ok, before} -> [header_item(:changed, row, before, row)]
        end
      end)

    removed ++ changed
  end

  defp header_item(kind, row, from, to) do
    "response_headers"
    |> then(&item(kind, &1, row["name"], header_value(from), header_value(to)))
    |> Map.put(:key, "#{kind}:response_headers:#{row["id"]}")
    |> Map.put(:row, row["id"])
  end

  defp header_value(nil), do: nil
  defp header_value(row), do: Map.take(row, ["name", "value", "enabled"])

  # ── who ─────────────────────────────────────────────────────────────────

  defp attribute(item, log) do
    entries = Enum.filter(log, &touches?(&1, item))

    by =
      entries
      |> Enum.map(& &1["by"])
      |> Enum.reject(&is_nil/1)
      |> Enum.reverse()
      |> Enum.uniq()
      |> Enum.reverse()

    last = List.last(entries)

    %{
      item
      | by: by,
        at: last && last["at"],
        agent: if(last && last["client_kind"] == "agent", do: last["by"])
    }
    |> Map.delete(:row)
  end

  defp touches?(entry, %{node: "meta", field: field}),
    do: entry["type"] == "set_field" and entry["field"] == field

  defp touches?(entry, %{node: "labels", field: key}),
    do: entry["type"] in ["set_label", "remove_label"] and entry["target"] == key

  defp touches?(entry, %{node: "match"}), do: entry["type"] in @condition_ops

  defp touches?(entry, %{node: "response_headers"} = item),
    do: entry["type"] in @header_ops and entry["target"] in [item[:row], nil]

  defp touches?(entry, %{node: list, field: name}),
    do: entry["type"] in @entry_ops and entry["target"] == list and name in entry_names(entry)

  defp entry_names(entry), do: Enum.reject([entry["name"], entry["to"]], &is_nil/1)

  defp item(kind, node, field, from, to) do
    %{
      key: Enum.join([kind, node, field || ""], ":"),
      kind: kind,
      node: node,
      field: field,
      section: nil,
      from: from,
      to: to,
      by: [],
      at: nil,
      agent: nil
    }
  end

  defp strip(list), do: Enum.map(list, &Map.drop(&1, ["_eid", "_key"]))
end
