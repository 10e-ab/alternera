defmodule Alternera.Editing.DraftDiff do
  @moduledoc """
  What a draft changed against the saved pipeline, item by item, and who
  changed each item. Pure.

  `diff/3` compares two documents (`Editing.Document`: the saved one the
  draft started from, and the draft) and names each difference: a
  pipeline field, a label, the declared parameters, the match
  conditions, or a node added, removed, moved, renamed or changed (a field
  of it, or one setting of a step). Nodes are matched by id, through the renames the log records, so
  a renamed step is one item, not a removal and an addition.

  `agent` names the agent whose entry touched the item last (the log's
  `"participant_kind"`), nil when that was a person: what the editors mark
  until their user has seen it (`AlterneraWeb.EditingFeedback`).

  Who: the entries of the draft's log since its last save (the
  `Editing.Session` log, `"type"`, `"target"`, `"field"`, `"by"`, `"at"`),
  matched to each item by what they touched. `by` lists every name, the
  last one to touch the item last. An item no entry explains (a change
  that came from a resync with another instance's log, say) has `by: []`.

  Items carry values (`from`, `to`), as the version history does; the log
  itself never holds one.
  """

  require Logger

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node

  @type item :: %{
          key: String.t(),
          kind: :changed | :added | :removed | :moved | :renamed,
          node: String.t(),
          field: String.t() | nil,
          section: String.t() | nil,
          from: term(),
          to: term(),
          by: [String.t()],
          at: String.t() | nil,
          agent: String.t() | nil
        }

  # A save, *Take theirs* or a discard puts the draft back on the saved
  # pipeline: entries before the last of them are not part of the draft.
  @rebases [
    "save",
    "take theirs",
    "discard",
    "followed the stored pipeline",
    "followed the stored test",
    "followed the stored request's draft"
  ]

  @container_ops ~w(add_branch remove_branch move_branch set_branch add_otherwise remove_otherwise
                    add_catch remove_catch set_catch add_condition remove_condition set_condition
                    replace_condition)

  @editing_keys ["_eid", "_seq"]

  @doc "The entries of a log that belong to the current draft (after its last save)."
  @spec since_rebase([map()]) :: [map()]
  def since_rebase(log) do
    log
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] not in @rebases))
    |> Enum.reverse()
  end

  @doc """
  When the draft last stood on the saved document: the time of its log's
  last save, *Take theirs* or discard. What was done for the draft since
  is this round's; a draft row outlives saves and discards. A log that
  holds none started the round with the draft row (`fallback`, its
  `inserted_at`), unless it is full (`Draft.log_cap/0`): its oldest
  entries were dropped, the last rebase among them, so the round started
  no later than its oldest kept entry, which is what is given then.
  """
  @spec round_started_at([map()], DateTime.t() | nil) :: DateTime.t() | nil
  def round_started_at(log, fallback) do
    case Enum.find(Enum.reverse(log), &(&1["type"] in @rebases)) do
      %{} = rebase -> entry_time(rebase, fallback)
      nil -> if length(log) >= Draft.log_cap(), do: entry_time(hd(log), fallback), else: fallback
    end
  end

  defp entry_time(%{"at" => at} = entry, fallback) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} ->
        time

      {:error, reason} ->
        Logger.warning("Draft log entry #{inspect(entry)} has no readable time: #{reason}")
        fallback
    end
  end

  defp entry_time(entry, fallback) do
    Logger.warning("Draft log entry #{inspect(entry)} has no time")
    fallback
  end

  @doc """
  The draft's changes against `base`, in pipeline order, each with who made
  it. Of two documents with no log between them, `log` is the steps' renames,
  old id to new, all made at once: a new id may be another's old one.
  """
  @spec diff(Document.t(), Document.t(), [map()] | %{String.t() => String.t()}) :: [item()]
  def diff(base, draft, %{} = renames), do: diff(base, draft, [], {:at_once, renames})

  def diff(base, draft, log) do
    log = since_rebase(log)
    diff(base, draft, log, renames(log))
  end

  defp diff(base, draft, log, renames) do
    (meta_items(base, draft) ++
       label_items(base, draft) ++
       parameter_items(base, draft) ++
       context_items(base, draft) ++
       condition_items(base, draft) ++ node_items(base, draft, renames))
    |> Enum.map(&attribute(&1, log, renames))
  end

  # ── pipeline fields, labels, conditions ─────────────────────────────────

  defp meta_items(base, draft) do
    for field <- Document.meta_fields() ++ ["source_exchange_id"],
        base[field] != draft[field] do
      item(:changed, "meta", field, nil, base[field], draft[field])
    end
  end

  defp label_items(base, draft) do
    from = base["labels"] || %{}
    to = draft["labels"] || %{}

    for key <- Enum.sort(Enum.uniq(Map.keys(from) ++ Map.keys(to))),
        Map.get(from, key) != Map.get(to, key) do
      item(:changed, "labels", key, nil, Map.get(from, key), Map.get(to, key))
    end
  end

  defp parameter_items(base, draft) do
    from = base["parameters"] || []
    to = draft["parameters"] || []
    if from == to, do: [], else: [item(:changed, "meta", "parameters", nil, from, to)]
  end

  defp context_items(base, draft) do
    from = base["context"] || []
    to = draft["context"] || []
    if from == to, do: [], else: [item(:changed, "meta", "context", nil, from, to)]
  end

  defp condition_items(base, draft) do
    from = strip(base["conditions"] || [])
    to = strip(draft["conditions"] || [])
    if from == to, do: [], else: [item(:changed, "match", "conditions", nil, from, to)]
  end

  # ── nodes ───────────────────────────────────────────────────────────────

  defp node_items(base, draft, renames) do
    before = index(base)
    now = index(draft)

    # The saved nodes under the ids the draft knows them by now.
    before =
      Map.new(before, fn {id, place} -> {final_id(id, renames), Map.put(place, :was, id)} end)

    changed =
      now
      |> Enum.sort_by(fn {_id, place} -> place.order end)
      |> Enum.flat_map(fn {id, place} ->
        case Map.fetch(before, id) do
          :error -> [item(:added, id, nil, place.section, nil, where(place))]
          {:ok, old} -> node_changes(id, old, place, renames)
        end
      end)

    removed =
      before
      |> Enum.reject(fn {id, _place} -> Map.has_key?(now, id) end)
      |> Enum.sort_by(fn {_id, place} -> place.order end)
      |> Enum.map(fn {_id, place} ->
        item(:removed, place.was, nil, place.section, where(place), nil)
      end)

    changed ++ removed
  end

  defp node_changes(id, old, place, renames) do
    renamed =
      if old.was != id, do: [item(:renamed, id, "id", place.section, old.was, id)], else: []

    moved =
      if {old.section, final_id(old.parent, renames), old.list} !=
           {place.section, place.parent, place.list},
         do: [item(:moved, id, nil, place.section, where(old), where(place))],
         else: []

    renamed ++ moved ++ field_changes(id, own(old.node), own(place.node), place.section)
  end

  defp field_changes(id, from, to, section) do
    for field <- Enum.sort(Enum.uniq(Map.keys(from) ++ Map.keys(to))),
        Map.get(from, field) != Map.get(to, field),
        change <- field_change(id, field, Map.get(from, field), Map.get(to, field), section),
        do: change
  end

  # A step's settings, one item per setting.
  defp field_change(id, "settings", from, to, section) when is_map(from) or is_map(to) do
    from = from || %{}
    to = to || %{}

    for key <- Enum.sort(Enum.uniq(Map.keys(from) ++ Map.keys(to))),
        Map.get(from, key) != Map.get(to, key) do
      item(:changed, id, "settings." <> key, section, Map.get(from, key), Map.get(to, key))
    end
  end

  defp field_change(id, field, from, to, section),
    do: [item(:changed, id, field, section, from, to)]

  # A node's own fields: no id, no editing ids, and a container's lists
  # without the nodes in them (those are items of their own).
  defp own(node) do
    node = Map.drop(node, ["id" | @editing_keys])

    case Node.type(node) do
      # An inline For each's nodes are items of their own too.
      :step ->
        Map.delete(node, "steps")

      :choice ->
        node
        |> Map.update("branches", [], fn branches ->
          Enum.map(List.wrap(branches), &(&1 |> Map.delete("steps") |> strip()))
        end)
        |> Map.update("otherwise", nil, &(&1 && true))

      :try ->
        node
        |> Map.delete("steps")
        |> Map.update("catches", [], fn catches ->
          Enum.map(List.wrap(catches), &(&1 |> Map.delete("steps") |> strip()))
        end)

      # An around naming no holding plugin too: a draft is not checked.
      type when type in [:cache, :throttle, :circuit_breaker, :around] ->
        Map.delete(node, "steps")
    end
    |> strip()
  end

  # Where every node is: its section, the container and list it sits in,
  # and its place in walk order.
  defp index(doc) do
    {index, _order} =
      Enum.reduce(Flow.names(), {%{}, 0}, fn section, acc ->
        index_list(Document.without_parked(doc[section]), section, nil, section, acc)
      end)

    index
  end

  defp index_list(nodes, section, parent, list, acc) when is_list(nodes) do
    Enum.reduce(nodes, acc, fn node, {index, order} ->
      id = Node.id(node)

      place = %{node: node, section: section, parent: parent, list: list, order: order}
      acc = {if(id, do: Map.put(index, id, place), else: index), order + 1}

      node
      |> Node.children()
      |> Enum.reduce(acc, fn {segment, kids}, acc ->
        index_list(kids, section, id, segment, acc)
      end)
    end)
  end

  defp index_list(_nodes, _section, _parent, _list, acc), do: acc

  defp where(%{parent: nil, section: section}), do: section
  defp where(%{parent: parent, list: list}), do: "#{parent} / #{list}"

  # ── renames ─────────────────────────────────────────────────────────────

  @doc """
  The step ids the current draft renamed (its log since the last save),
  as `%{id before => id now}`: a rename of a rename counts once, a swap
  (`a` to `t`, `b` to `a`, `t` to `b`) as both, and an id renamed back
  not at all. A save takes what names a step elsewhere (its pipeline
  tests) along with it (`Editing.Kinds.Pipeline.saved/3`).
  """
  @spec step_renames([map()]) :: %{String.t() => String.t()}
  def step_renames(log) do
    log
    |> since_rebase()
    |> Enum.reduce(%{}, fn
      %{"type" => "set_node", "field" => "step_id", "target" => old, "to" => new}, origins
      when is_binary(old) and is_binary(new) and old != new ->
        origin = Map.get(origins, old, old)
        origins |> Map.delete(old) |> Map.put(new, origin)

      _entry, origins ->
        origins
    end)
    |> Enum.reject(fn {now, origin} -> now == origin end)
    |> Map.new(fn {now, origin} -> {origin, now} end)
  end

  # Old id → new id, from the log's step-id changes, oldest first.
  defp renames(log) do
    for %{"type" => "set_node", "field" => "step_id", "target" => old, "to" => new} <- log,
        is_binary(old) and is_binary(new),
        reduce: %{} do
      acc -> Map.put(acc, old, new)
    end
  end

  defp final_id(nil, _renames), do: nil

  # A step whose id another one took, itself not renamed, is gone.
  defp final_id(id, {:at_once, renames}) do
    case renames do
      %{^id => new} -> new
      _not_renamed -> if id in Map.values(renames), do: {:gone, id}, else: id
    end
  end

  defp final_id(id, renames), do: final_id(id, renames, 0)

  defp final_id(id, renames, depth) when depth < 50 do
    case Map.fetch(renames, id) do
      {:ok, next} when next != id -> final_id(next, renames, depth + 1)
      _ -> id
    end
  end

  defp final_id(id, _renames, _depth), do: id

  # Every id a node went by in this draft, ending with `id`.
  defp aliases(id, {:at_once, _renames}), do: [id]

  defp aliases(id, renames) do
    earlier = for {old, _new} <- renames, final_id(old, renames) == id, do: old
    [id | earlier]
  end

  # ── who ─────────────────────────────────────────────────────────────────

  defp attribute(item, log, renames) do
    entries = Enum.filter(log, &touches?(&1, item, aliases(item.node, renames)))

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
        agent: if(last && last["participant_kind"] == "agent", do: last["by"])
    }
  end

  defp touches?(entry, %{node: "meta", field: "source_exchange_id"}, _ids),
    do: entry["type"] == "set_linked_exchange"

  defp touches?(entry, %{node: "meta", field: "parameters"}, _ids),
    do: entry["type"] == "set_parameters"

  defp touches?(entry, %{node: "meta", field: "context"}, _ids),
    do: entry["type"] == "set_context"

  defp touches?(entry, %{node: "meta", field: field}, _ids),
    do: entry["type"] == "set_meta" and entry["field"] == field

  defp touches?(entry, %{node: "labels", field: key}, _ids),
    do: entry["type"] in ["set_label", "remove_label"] and entry["target"] == key

  defp touches?(entry, %{node: "match"}, _ids),
    do:
      entry["type"] in ["add_condition", "remove_condition", "set_condition", "replace_condition"]

  defp touches?(entry, %{kind: :added}, ids),
    do: entry["type"] == "insert_node" and entry["node"] in ids

  defp touches?(entry, %{kind: :removed, node: id}, _ids),
    do: entry["type"] == "remove_node" and entry["target"] == id

  defp touches?(entry, %{kind: :moved}, ids),
    do: entry["type"] == "move_node" and entry["target"] in ids

  defp touches?(entry, %{kind: :renamed}, ids),
    do: entry["type"] == "set_node" and entry["field"] == "step_id" and entry["target"] in ids

  defp touches?(entry, %{field: "settings." <> _}, ids),
    do: entry["type"] == "set_settings" and entry["target"] in ids

  defp touches?(entry, %{field: field}, ids) do
    entry["target"] in ids and
      ((entry["type"] == "set_node" and entry["field"] == field) or
         entry["type"] in @container_ops)
  end

  # ── helpers ─────────────────────────────────────────────────────────────

  defp item(kind, node, field, section, from, to) do
    %{
      key: Enum.join([kind, node, field || ""], ":"),
      kind: kind,
      node: node,
      field: field,
      section: section,
      from: from,
      to: to,
      by: [],
      at: nil,
      agent: nil
    }
  end

  # The editing ids are the draft's own, not the pipeline's.
  defp strip(%{} = map),
    do: map |> Map.drop(@editing_keys) |> Map.new(fn {k, v} -> {k, strip(v)} end)

  defp strip(list) when is_list(list), do: Enum.map(list, &strip/1)
  defp strip(value), do: value
end
