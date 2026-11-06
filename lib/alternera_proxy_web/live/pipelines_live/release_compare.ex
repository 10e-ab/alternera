defmodule AlterneraProxyWeb.PipelinesLive.ReleaseCompare do
  @moduledoc """
  What changes between two sets of served pipelines (`Pipelines.Releases.served/2`):
  what is live and a ready release, two releases, what is live and what is
  saved. Pure: no socket, no database. The Workbench's release comparison
  (`Workbench.ReleaseCompareItem`) draws it in three layers, from the
  overview down:

    * `counts`: pipelines new to the set, changed, leaving it and the same;
    * `hosts`: for each host a pipeline matches, the pipelines that run on
      it before and after, in evaluation order (priority, then name), each
      marked; private pipelines, which only a Call runs, under `:called`.
      Only the hosts where something differs are listed, the others counted
      in `unchanged_hosts`. A host is the pattern as written: a request to
      `shop.example.com` also runs what `*.example.com` and `*` match;
    * `pipelines`: one entry per pipeline that differs, with what changed
      in it: its steps as the flow's History marks them
      (`FlowHistory.diff/3`, the same marks the canvas draws), the steps
      removed, its settings old and new, its host and conditions.

  The text diff of one pipeline is `FlowHistory.text_diff/2`, read when
  asked for: the YAML of a large set is too much to build for every one.
  """

  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory

  @type mark :: :added | :changed | :removed | nil
  @type chip :: %{id: String.t(), name: String.t(), revision: integer() | nil, mark: mark()}
  @type lane :: %{
          host: String.t() | :called,
          before: [chip()],
          after: [chip()],
          reordered?: boolean()
        }
  @type entry :: %{
          id: String.t(),
          name: String.t(),
          status: :added | :changed | :removed,
          from: map() | nil,
          to: map() | nil,
          from_revision: integer() | nil,
          to_revision: integer() | nil,
          host: String.t(),
          private?: boolean(),
          step_count: non_neg_integer(),
          steps: [map()],
          removed_steps: [map()],
          settings: [map()],
          host_change: {String.t(), String.t()} | nil,
          private_change: {boolean(), boolean()} | nil,
          conditions?: boolean(),
          same_content?: boolean(),
          pairs: %{String.t() => [String.t()]}
        }
  @type t :: %{
          counts: %{added: integer(), changed: integer(), removed: integer(), same: integer()},
          hosts: [lane()],
          unchanged_hosts: non_neg_integer(),
          pipelines: [entry()]
        }

  @status_order %{added: 0, changed: 1, removed: 2}

  @doc "What changes from the pipelines `from` serves to those `to` serves."
  @spec compare([map()], [map()]) :: t()
  def compare(from, to) do
    before = Map.new(from, &{id(&1), &1})
    now = Map.new(to, &{id(&1), &1})
    ids = Enum.uniq(Enum.map(from, &id/1) ++ Enum.map(to, &id/1))

    statuses = Map.new(ids, &{&1, status(Map.get(before, &1), Map.get(now, &1))})

    entries =
      for id <- ids,
          status = statuses[id],
          status != :same,
          do: entry(id, status, Map.get(before, id), Map.get(now, id))

    {hosts, unchanged} = hosts(from, to, statuses)

    %{
      counts:
        Map.merge(
          %{added: 0, changed: 0, removed: 0, same: 0},
          Enum.frequencies(Map.values(statuses))
        ),
      hosts: hosts,
      unchanged_hosts: unchanged,
      pipelines: Enum.sort_by(entries, &{@status_order[&1.status], String.downcase(&1.name)})
    }
  end

  defp id(pipeline), do: to_string(pipeline.id)

  defp status(nil, _now), do: :added
  defp status(_before, nil), do: :removed
  defp status(%{revision: same}, %{revision: same}), do: :same
  defp status(_before, _now), do: :changed

  # ── One pipeline ───────────────────────────────────────────────────────

  defp entry(id, status, old, new) do
    shown = new || old

    base = %{
      id: id,
      name: shown.name,
      status: status,
      from: old,
      to: new,
      from_revision: old && old.revision,
      to_revision: new && new.revision,
      host: shown.host_pattern,
      private?: shown.private == true,
      step_count: shown |> FlowGraph.build() |> FlowGraph.all_nodes() |> length(),
      steps: [],
      removed_steps: [],
      settings: [],
      host_change: nil,
      private_change: nil,
      conditions?: false,
      same_content?: false,
      pairs: %{}
    }

    if status == :changed, do: Map.merge(base, changes(old, new)), else: base
  end

  defp changes(old, new) do
    flow = FlowGraph.build(new)
    diff = FlowHistory.diff(old, new, flow)
    nodes = Map.new(FlowGraph.all_nodes(flow), &{&1.path, &1})

    steps =
      flow
      |> FlowGraph.all_nodes()
      |> Enum.filter(&Map.has_key?(diff.nodes, &1.path))
      |> Enum.map(fn node ->
        %{
          mark: diff.nodes[node.path],
          path: node.path,
          id: node.step_id || node.id,
          step_id: node.step_id,
          name: Map.get(nodes[node.path], :name) || to_string(node.kind),
          summary: node.summary
        }
      end)

    changes =
      Map.merge(match_changes(old, new), %{
        steps: steps,
        removed_steps: diff.removed,
        settings: Enum.map(diff.meta, &setting(&1, old, new)),
        pairs: pairs(old, flow, steps, diff.removed)
      })

    Map.put(changes, :same_content?, same_content?(changes))
  end

  # A step that opens the rest of the exchange and its Close are left out
  # together: a pipeline holding one without the other is refused on save.
  # Pick name => the picks that go with it, for the steps both changed
  # (`step:`) and both removed (`removed:`).
  defp pairs(old, flow, steps, removed) do
    listed = MapSet.new(for step <- steps, step.step_id, do: step.step_id)
    gone = MapSet.new(removed, & &1.id)

    (closes(FlowGraph.all_nodes(flow), listed, "step:") ++
       closes(old |> FlowGraph.build() |> FlowGraph.all_nodes(), gone, "removed:"))
    |> Enum.reduce(%{}, fn {a, b}, acc ->
      acc |> Map.update(a, [b], &[b | &1]) |> Map.update(b, [a], &[a | &1])
    end)
  end

  defp closes(nodes, ids, prefix) do
    for node <- nodes,
        Map.get(node, :plugin) == "close",
        of = get_in(Map.get(node, :settings) || %{}, ["of"]),
        MapSet.member?(ids, node.step_id) and MapSet.member?(ids, of),
        do: {prefix <> node.step_id, prefix <> of}
  end

  # The host, the private switch and the conditions.
  defp match_changes(old, new) do
    %{
      host_change:
        if(old.host_pattern != new.host_pattern, do: {old.host_pattern, new.host_pattern}),
      private_change:
        if(old.private != new.private, do: {old.private == true, new.private == true}),
      conditions?: (old.conditions || []) != (new.conditions || [])
    }
  end

  defp same_content?(changes) do
    changes.steps == [] and changes.removed_steps == [] and changes.settings == [] and
      is_nil(changes.host_change) and is_nil(changes.private_change) and not changes.conditions?
  end

  defp setting(field, old, new),
    do: %{field: field, from: value(Map.get(old, field)), to: value(Map.get(new, field))}

  @doc """
  A setting's value in a line: nil and an empty list as "none", a scalar as
  it is, a list of scalars joined; a map or a list holding one is nil, which
  the card shows as "changed".
  """
  @spec value(term()) :: String.t() | nil
  def value(nil), do: "none"

  def value(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: to_string(value)

  def value(value) when is_atom(value), do: to_string(value)
  def value([]), do: "none"

  def value(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) or is_number(&1) or is_atom(&1))),
      do: Enum.map_join(list, ", ", &to_string/1),
      else: nil
  end

  def value(_map), do: nil

  # ── By host ────────────────────────────────────────────────────────────

  defp hosts(from, to, statuses) do
    before = Enum.group_by(from, &lane_key/1)
    now = Enum.group_by(to, &lane_key/1)

    lanes =
      (Map.keys(before) ++ Map.keys(now))
      |> Enum.uniq()
      |> Enum.map(&lane(&1, Map.get(before, &1, []), Map.get(now, &1, []), statuses))

    {changed, same} = Enum.split_with(lanes, &lane_changed?/1)

    {Enum.sort_by(changed, &lane_sort/1), length(same)}
  end

  defp lane_key(%{private: true}), do: :called
  defp lane_key(pipeline), do: pipeline.host_pattern

  defp lane(host, before, now, statuses) do
    before = Enum.sort_by(before, &{&1.priority, &1.name})
    now = Enum.sort_by(now, &{&1.priority, &1.name})
    before_ids = Enum.map(before, &id/1)
    now_ids = Enum.map(now, &id/1)

    %{
      host: host,
      before: Enum.map(before, &chip(&1, if(id(&1) in now_ids, do: nil, else: :removed))),
      after: Enum.map(now, &chip(&1, after_mark(id(&1), before_ids, statuses))),
      reordered?:
        Enum.filter(before_ids, &(&1 in now_ids)) != Enum.filter(now_ids, &(&1 in before_ids))
    }
  end

  # Moved here from another host is new to this host.
  defp after_mark(id, before_ids, statuses) do
    cond do
      id not in before_ids -> :added
      statuses[id] == :changed -> :changed
      true -> nil
    end
  end

  defp chip(pipeline, mark),
    do: %{id: id(pipeline), name: pipeline.name, revision: pipeline.revision, mark: mark}

  # A chain longer than this is condensed (`condense/2`).
  @short_chain 8

  @doc """
  A host's chain (`before` or `after` of a lane) as drawn: a short one, or
  a lane whose order changed, whole; a long one as the pipelines marked in
  either row with one neighbour each side, every run of the others between
  them as `%{gap: count}`. `{items, condensed?}`.
  """
  @spec condense([chip()], lane()) :: {[chip() | %{gap: pos_integer()}], boolean()}
  def condense(chips, lane) do
    marked =
      MapSet.new(for chip <- lane.before ++ lane.after, chip.mark != nil, do: chip.id)

    if lane.reordered? or length(chips) <= @short_chain do
      {chips, false}
    else
      kept =
        chips
        |> Enum.with_index()
        |> Enum.filter(fn {chip, _index} -> MapSet.member?(marked, chip.id) end)
        |> Enum.flat_map(fn {_chip, index} -> [index - 1, index, index + 1] end)
        |> MapSet.new()

      {gaps(chips, kept), true}
    end
  end

  defp gaps(chips, kept) do
    chips
    |> Enum.with_index()
    |> Enum.chunk_by(fn {_chip, index} -> MapSet.member?(kept, index) end)
    |> Enum.flat_map(fn [{_chip, index} | _rest] = run ->
      if MapSet.member?(kept, index),
        do: Enum.map(run, &elem(&1, 0)),
        else: [%{gap: length(run)}]
    end)
  end

  defp lane_changed?(lane),
    do: lane.reordered? or Enum.any?(lane.before ++ lane.after, &(&1.mark != nil))

  # Hosts by name, the called pipelines last.
  defp lane_sort(%{host: :called}), do: {1, ""}
  defp lane_sort(%{host: host}), do: {0, host}
end
