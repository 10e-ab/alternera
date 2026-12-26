defmodule Alternera.Editing.DraftMerge do
  @moduledoc """
  Brings a pipeline's draft up to date with the pipeline: a three-way merge
  of the pipeline as it was when the draft was taken (`base`), as it is
  saved now (`theirs`) and the draft (`mine`). Pure: no process, no
  database.

  Each of the three is a pipeline's definition: a `%Pipeline{}`, or a map
  with the fields its `:update` action takes, atom or string keys. The
  result's `definition` is the same map with string keys, as
  `Editing.Document.to_stored/1` gives it, unsaved and not checked: the
  write's own checks still apply. A field `theirs` or `mine` does not have
  at all (a draft stored before the field existed) is one it did not change.

  ## What is taken from where

  What one side alone changed is taken from that side, and what both
  changed to the same thing is kept once. That holds for every setting,
  label, parameter and context name by itself, for the match conditions as
  one value, and for every step: its own fields (its settings, description,
  policy …), whether it is there, the list it stands in and its place in
  that list. A container's own fields do not include the steps in it, which
  are merged one by one.

  Steps are matched by id. Branches and catches have none that lasts, so
  they are matched by what they share (`DraftMerge.Tree`). A step renamed
  on one side is recognised when nothing else about it changed there, and
  the other side's references to it follow; two different steps that both
  sides gave the same id are both kept, the draft's under a new id
  (`DraftMerge.Ids`, `renumbered`).

  ## Conflicts

  Where both sides changed the same thing differently there is a conflict.
  `merge/4` returns `{:conflicts, result}` while any is without a pick, and
  `{:ok, result}` when there is none left. An open conflict's side in the
  `definition` is the draft's, so the result can be shown; it is not to be
  saved.

  A conflict is resolved by merging again with a pick for its `key`:
  `%{"step:rewrite-1" => :theirs}`. `choices` lists what it takes: `:mine`,
  `:theirs`, and `:both` for a step whose two sets of changes touch
  different fields. A pick decides one conflict, and may do away with
  another, or bring one up. A pick that names no conflict of this merge is
  listed in `unused` and does nothing. Picks belong to the revision they
  were made against: a caller that merges a later one asks again.

  The kinds, with what `base`, `theirs` and `mine` hold (nil for absent):

    * `:setting`, `:label`, `:parameter`, `:context`, `:match`: the value;
      `name` says which;
    * `:step`, a step, container, branch or catch both changed: its own
      fields, with `fields` one entry per field that differs from `base` on
      either side, `clash` where both changed it;
    * `:removed`, a step (or branch or catch) `removed_by` one side and
      changed by the other, or given steps by it: the node whole, `inside`
      the ids of what the other side changed there. Picking the side that
      removed it removes what it held too, but for what that side kept
      elsewhere;
    * `:moved`, moved to two different lists: the names of the lists;
    * `:order`, one list put in two different orders: the ids in it;
    * `:renamed`, one step given two different ids: the ids;
    * `:implementation`, a Continue or an Upstream on one side and steps
      beside it from the other, which cannot stand together: the lists. The
      pick takes that side's Implementation whole.

  ## Notes

  Not conflicts, but worth a look: `:same_place`, both sides added steps at
  the same place of `list` (the pipeline's come first); `:missing_step`,
  `readers` read `step`, which one side removed while the other began to
  read it; and `:left_read`, `step` is `now` after the merge, and `readers`
  (a script, say) read it, or a step they name only as they run, in a way
  that could not be rewritten safely: they still say `step`.
  """

  alias Alternera.Editing.Document
  alias Alternera.Editing.DraftMerge.Conflicts
  alias Alternera.Editing.DraftMerge.Ids
  alias Alternera.Editing.DraftMerge.Order
  alias Alternera.Editing.DraftMerge.Steps
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Refs

  @type pick :: :mine | :theirs | :both
  @type conflict :: %{
          key: String.t(),
          kind: atom(),
          name: String.t(),
          base: term(),
          theirs: term(),
          mine: term(),
          fields: [map()],
          removed_by: :mine | :theirs | nil,
          # Whose loop has the steps in `inside`, when only one side has any.
          holder: :mine | :theirs | nil,
          inside: [String.t()],
          choices: [pick()],
          pick: pick() | nil
        }
  @type note ::
          %{kind: :same_place, list: String.t(), theirs: [String.t()], mine: [String.t()]}
          | %{kind: :missing_step, step: String.t(), readers: [String.t()]}
          | %{kind: :left_read, step: String.t(), now: String.t(), readers: [String.t()]}
  @type result :: %{
          definition: %{String.t() => term()},
          conflicts: [conflict()],
          renumbered: %{String.t() => String.t()},
          notes: [note()],
          unused: [String.t()]
        }

  @apart ~w(labels parameters context conditions)

  @doc """
  Merges `theirs` into `mine`, both taken from `base`, with `picks` for the
  conflicts (see the module doc). `{:error, {:duplicate_ids, side, ids}}`
  when one of the three uses a step id twice, which no save accepts.
  """
  @spec merge(map(), map(), map(), %{String.t() => pick()}) ::
          {:ok, result()}
          | {:conflicts, result()}
          | {:error, {:duplicate_ids, :base | :theirs | :mine, [String.t()]}}
  def merge(base, theirs, mine, picks \\ %{}) do
    versions = %{
      base: definition(base, base),
      theirs: definition(theirs, base),
      mine: definition(mine, base)
    }

    with :ok <- unique_ids(versions) do
      acc = Conflicts.new(picks)
      {fields, acc} = fields(versions, acc)

      sections = Map.new(versions, fn {side, version} -> {side, Flow.sections(version)} end)
      {sections, ids, acc} = Ids.align(sections, acc)
      {merged, acc} = Steps.merge(sections, acc)

      conflicts = Conflicts.list(acc)

      result = %{
        definition: Map.merge(fields, merged),
        conflicts: conflicts,
        renumbered: renumbered(ids.renumbered, merged, conflicts),
        notes:
          Conflicts.notes(acc) ++ missing_steps(merged, sections) ++ left_reads(merged, ids.left),
        unused: Enum.sort(Map.keys(picks) -- Enum.map(conflicts, & &1.key))
      }

      if Enum.any?(conflicts, &is_nil(&1.pick)), do: {:conflicts, result}, else: {:ok, result}
    end
  end

  @doc """
  The steps `mine` renamed of `base` (each as `merge/4` takes them), old id
  to new: those the merge recognises as one step, so not one renamed and
  changed at once.
  """
  @spec renames(map(), map()) :: %{String.t() => String.t()}
  def renames(base, mine) do
    Ids.renames(
      Flow.sections(definition(base, base)),
      Flow.sections(definition(mine, base))
    )
  end

  @doc """
  The steps of `mine` that have another id in `result`, what `merge/4` made
  of the same three, old id to new: those renumbered, and those that took
  the pipeline's rename.
  """
  @spec moved_ids(map(), map(), map(), result()) :: %{String.t() => String.t()}
  def moved_ids(base, theirs, mine, result) do
    renamed = renames(base, mine)
    had = step_ids(definition(mine, base))
    now = step_ids(result.definition)

    followed =
      for {old, new} <- renames(base, theirs),
          before = Map.get(renamed, old, old),
          before in had and before not in now and new in now,
          into: %{},
          do: {before, new}

    Map.merge(followed, result.renumbered)
  end

  defp step_ids(definition), do: definition |> Flow.sections() |> Ids.ids()

  # The definition as a document stores it, so the three compare alike.
  defp definition(source, base) do
    source
    |> plain()
    |> then(&Map.merge(plain(base), &1))
    |> Document.from_stored()
    |> Document.to_stored()
    |> plain()
  end

  defp plain(%_{} = struct), do: struct |> Map.from_struct() |> plain()
  defp plain(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp unique_ids(versions) do
    Enum.find_value([:base, :theirs, :mine], :ok, fn side ->
      ids = Ids.ids(versions[side])

      case Enum.uniq(ids -- Enum.uniq(ids)) do
        [] -> nil
        twice -> {:error, {:duplicate_ids, side, twice}}
      end
    end)
  end

  # ── settings ────────────────────────────────────────────────────────────

  defp fields(versions, acc) do
    names = Enum.sort(Map.keys(versions.mine) -- (Flow.names() ++ @apart))

    {settings, acc} =
      Enum.map_reduce(names, acc, fn name, acc ->
        {value, acc} = value(acc, :setting, "setting:#{name}", name, take(versions, name))
        {{name, value}, acc}
      end)

    {conditions, acc} = value(acc, :match, "match", "match", take(versions, "conditions"))
    {labels, acc} = labels(take(versions, "labels"), acc)
    {parameters, acc} = named(:parameter, "parameters", take(versions, "parameters"), acc)
    {context, acc} = named(:context, "context", take(versions, "context"), acc)

    apart = %{
      "conditions" => conditions,
      "labels" => labels,
      "parameters" => parameters,
      "context" => context
    }

    {settings |> Map.new() |> Map.merge(apart), acc}
  end

  defp take(versions, field), do: Map.new(versions, fn {side, v} -> {side, v[field]} end)

  defp value(acc, kind, key, name, values) do
    case Conflicts.three_way(values) do
      {:ok, value} ->
        {value, acc}

      :conflict ->
        {side, acc} =
          Conflicts.decide(acc, Map.merge(values, %{key: key, kind: kind, name: name}))

        {values[side], acc}
    end
  end

  defp labels(values, acc) do
    values
    |> names(&Map.keys/1)
    |> Enum.reduce({%{}, acc}, fn name, {labels, acc} ->
      found = Map.new(values, fn {side, labels} -> {side, Map.get(labels, name)} end)
      {value, acc} = value(acc, :label, "label:#{name}", name, found)
      {if(value == nil, do: labels, else: Map.put(labels, name, value)), acc}
    end)
  end

  # Parameters or context: a list of objects, each known by its name. One
  # that names them otherwise (a draft is not checked) is merged whole.
  defp named(kind, field, values, acc) do
    if Enum.all?(Map.values(values), &named?/1) do
      by_name = Map.new(values, fn {side, list} -> {side, Map.new(list, &{&1["name"], &1})} end)

      {kept, acc} =
        values
        |> names(&entry_names/1)
        |> Enum.reduce({%{}, acc}, fn name, {kept, acc} ->
          {entry, acc} = value(acc, kind, "#{kind}:#{name}", name, take(by_name, name))
          {if(entry, do: Map.put(kept, name, entry), else: kept), acc}
        end)

      lists = Map.new(values, fn {side, list} -> {side, entry_names(list)} end)
      {order, _same_place, acc} = Order.merge(lists, Map.keys(kept), field, acc)
      {Enum.map(order, &kept[&1]), acc}
    else
      value(acc, kind, field, field, values)
    end
  end

  defp named?(list) do
    names = entry_names(list)
    Enum.all?(names, &is_binary/1) and names == Enum.uniq(names)
  end

  defp entry_names(list), do: Enum.map(list, & &1["name"])

  defp names(values, fun),
    do: values |> Map.values() |> Enum.flat_map(fun) |> Enum.uniq() |> Enum.sort()

  # The renumbered steps there is something to say about: a step the merge
  # left out without a question is gone under either id.
  defp renumbered(renumbered, merged, conflicts) do
    shown = Ids.ids(merged) ++ Enum.flat_map(conflicts, &[&1.name | &1.inside])
    Map.filter(renumbered, fn {before, now} -> before != now and now in shown end)
  end

  # ── notes ───────────────────────────────────────────────────────────────

  # The steps the merged flow reads and does not hold, but for those one of
  # the two sides already read in vain.
  defp missing_steps(merged, sections) do
    known = dangling(sections.theirs) ++ dangling(sections.mine)

    for {step, readers} <- Enum.sort(missing(merged)), step not in known do
      %{kind: :missing_step, step: step, readers: readers}
    end
  end

  defp dangling(sections), do: Map.keys(missing(sections))

  defp missing(sections) do
    ids = Ids.ids(sections)

    sections
    |> Refs.sites(:step)
    |> Enum.filter(&(is_binary(&1.name) and &1.name not in ids))
    |> Enum.group_by(& &1.name, & &1.node)
    |> Map.new(fn {step, readers} -> {step, readers |> Enum.filter(& &1) |> Enum.uniq()} end)
  end

  # The readers of a step under its new id that kept their text, where that
  # text is in the merged flow.
  defp left_reads(merged, left) do
    ids = Ids.ids(merged)
    reads = MapSet.new(Refs.sites(merged, :step), &{&1.node, &1.name})

    left
    |> Enum.filter(fn %{step: step, now: now, reader: reader} ->
      now in ids and reader != nil and
        ({reader, step} in reads or {reader, nil} in reads)
    end)
    |> Enum.group_by(&{&1.step, &1.now}, & &1.reader)
    |> Enum.sort()
    |> Enum.map(fn {{step, now}, readers} ->
      %{kind: :left_read, step: step, now: now, readers: Enum.uniq(readers)}
    end)
  end
end
