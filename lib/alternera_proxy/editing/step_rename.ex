defmodule AlterneraProxy.Editing.StepRename do
  @moduledoc """
  The operations that take what refers to a step along when its id
  changes in an editing session's document (`Editing.Document`), sent
  right after the `set_node` that changes it, so a refused id changes
  nothing (`Pipelines.StepRefs` says what a reference is):

    * `set_settings` for each step whose settings read it (a step output
      location, a template, a script's `steps[...]`);
    * `replace_condition` for each branch or catch condition that names
      it (a `step` condition, or a template in a value);
    * `set_cache` for a cache's `skip_lookup_when` or `store_when` that
      does.

  A key of a step's keyed output renamed in its declaration (a Script's
  declared named values) takes its readers along the same way
  (`output_renames/4`, `output_ops/5`), in the pipeline the step is in:
  outputs never leave it. A renamed input parameter takes the pipeline's
  own reads along (`input_ops/3`), a renamed context name its reads and
  writes (`context_ops/3`), and a variable or a store a step now writes
  under a new name its uses (`write_follow/4`); the other pipelines follow
  at save (`Editing.RenamePlan`).
  """

  require Logger

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.RenamePlan
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StepRefs

  @eid "_eid"

  @doc "The operations that point `doc`'s references to step `old` at `new`."
  @spec ops(map(), String.t(), String.t()) :: [map()]
  def ops(doc, old, new) when is_binary(old) and is_binary(new) and old != new do
    Enum.flat_map(Flow.names(), fn section ->
      (doc[section] || [])
      |> Node.walk(section, fn node, _path ->
        node_ops(node, &StepRefs.rename(&1, old, new), ["plugin", "settings"])
      end)
      |> List.flatten()
    end)
  end

  def ops(_doc, _old, _new), do: []

  @doc """
  The keys `later` (the settings a step editor reports) renames of the
  keyed outputs of `step` (as it stands in `doc`, with its id, plugin and
  settings), as `{output, old, new}` (`StepAnalysis.output_renames/2`):
  only those `doc` reads nowhere under the new key yet, so a rename never
  merges its readers with a stale reference's.
  """
  @spec output_renames(term(), map(), map()) :: [{String.t(), String.t(), String.t()}]
  def output_renames(doc, step, later) when is_map(step) and is_map(later) do
    case step_id(step) do
      nil ->
        []

      id ->
        read = for %{name: name, scope: scope} <- Refs.sites(doc, :step_output), do: {scope, name}

        for {output, _old, new} = rename <- StepAnalysis.output_renames(step, later),
            {{id, output}, new} not in read,
            do: rename
    end
  end

  def output_renames(_doc, _step, _later), do: []

  @doc """
  The operations that point what `doc` reads of key `old` of step
  `step_id`'s output `output` at `new` (`Refs.rename/5`, kind
  `:step_output`): the step's own text, declaration and To rows included
  when its settings in `doc` still name `old`.
  """
  @spec output_ops(map(), String.t(), String.t(), String.t(), String.t()) :: [map()]
  def output_ops(doc, step_id, output, old, new)
      when is_binary(step_id) and is_binary(old) and is_binary(new) and old != new do
    rename = &rename_output(&1, step_id, output, old, new)

    Enum.flat_map(Flow.names(), fn section ->
      (doc[section] || [])
      |> Node.walk(section, fn node, _path ->
        node_ops(node, rename, ["id", "plugin", "settings"])
      end)
      |> List.flatten()
    end)
  end

  def output_ops(_doc, _step_id, _output, _old, _new), do: []

  @doc """
  The operations that point what `doc` reads of input parameter `old` at
  `new` (`Refs.rename/5`, kind `:input`): its `${input.…}` templates,
  `input` locations and conditions, and its scripts' `input.…` reads, in
  the pipeline itself. The declaration is the caller's to change. An inner
  parameter is read the same way, so the same operations follow it.
  """
  @spec input_ops(map(), String.t(), String.t()) :: [map()]
  def input_ops(doc, old, new), do: rename_ops(doc, :input, old, new)

  @doc """
  The operations that point what `doc` reads and writes of context name
  `old` at `new` (`Refs.rename/5`, kind `:context`): its `${context.…}`
  templates, `context` locations and conditions, its scripts'
  `context.…` reads, and the To rows and step targets that write it, in
  the pipeline itself. The declaration is the caller's to change.
  """
  @spec context_ops(map(), String.t(), String.t()) :: [map()]
  def context_ops(doc, old, new), do: rename_ops(doc, :context, old, new)

  @doc """
  The operations that point every place `doc` names `old` of `kind`
  (`Refs.rename/5`) at `new`: its templates, locations, conditions,
  scripts and the steps that write it.
  """
  @spec rename_ops(map(), Refs.Ref.kind(), String.t(), String.t()) :: [map()]
  def rename_ops(doc, kind, old, new)
      when is_binary(old) and is_binary(new) and old != new and is_map(doc) do
    lists = Map.new(Flow.names(), &{&1, List.wrap(doc[&1])})

    renamed =
      case Refs.rename(lists, kind, old, new) do
        {:ok, renamed, _done} -> renamed
        {:partial, renamed, _done, _left} -> renamed
      end

    ops_between(lists, renamed)
  end

  def rename_ops(_doc, _kind, _old, _new), do: []

  @doc """
  A variable or a store that `settings` (a step editor's new settings for
  `step`, as it stands in `doc`) renames where the step writes it
  (`RenamePlan.write_renames/4`) takes the pipeline's own uses along:
  `{settings, ops}`, the step's settings with its own reads renamed too,
  and the operations for the other nodes, built on `doc` with `applied`
  (the operations sent before them) and the new settings. The other
  pipelines follow at save.
  """
  @spec write_follow(map(), map(), map(), [map()]) :: {map(), [map()]}
  def write_follow(doc, step, settings, applied \\ []) do
    id = step_id(step)
    doc = apply_all(doc, applied)
    later = apply_all(doc, [%{"type" => "set_settings", "id" => id, "settings" => settings}])

    renames =
      RenamePlan.write_renames(
        step,
        Map.put(step, "settings", settings),
        lists(doc),
        lists(later)
      )

    {settings, ops, _doc} =
      Enum.reduce(renames, {settings, [], later}, fn {kind, old, new}, {settings, ops, doc} ->
        more = rename_ops(doc, kind, old, new)
        {own, rest} = Enum.split_with(more, &(&1["type"] == "set_settings" and &1["id"] == id))

        settings =
          case own do
            [%{"settings" => renamed} | _] -> renamed
            [] -> settings
          end

        {settings, ops ++ rest, apply_all(doc, more)}
      end)

    {settings, ops}
  end

  defp lists(doc), do: Map.new(Flow.names(), &{&1, List.wrap(doc[&1])})

  # `doc` as `ops` leave it; one it refuses is logged and skipped, as the
  # session would refuse it.
  defp apply_all(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      case Document.apply(doc, op) do
        {:ok, doc, _applied} ->
          doc

        {:error, reason} ->
          Logger.warning(
            "Step rename: #{op["type"]} on #{inspect(op["id"])} refused: #{inspect(reason)}"
          )

          doc
      end
    end)
  end

  @doc """
  The operations that turn `doc`'s nodes into `renamed`'s, for a `renamed`
  that differs from `doc` in values alone (a rename never adds or moves a
  node): `set_settings` for a step, `replace_condition` for a branch or
  catch condition, `set_cache` for a cache's conditions.
  """
  @spec ops_between(map(), map()) :: [map()]
  def ops_between(doc, renamed) do
    Enum.flat_map(Flow.names(), fn section ->
      before = Node.flatten(List.wrap(doc[section]), section)
      later = Node.flatten(List.wrap(renamed[section]), section)

      before
      |> Enum.zip(later)
      |> Enum.flat_map(fn {{node, _path}, {node_later, _path_later}} ->
        pair_ops(node, node_later)
      end)
    end)
  end

  defp pair_ops(same, same), do: []

  defp pair_ops(node, later) do
    case Node.type(node) do
      :step -> settings_pair(node, later)
      :choice -> conditions_pair(node["branches"], later["branches"])
      :try -> conditions_pair(node["catches"], later["catches"])
      :cache -> cache_pair(node, later)
      _guard -> []
    end
  end

  defp settings_pair(%{"id" => id, "settings" => settings}, %{"settings" => renamed})
       when is_binary(id) and settings != renamed,
       do: [%{"type" => "set_settings", "id" => id, "settings" => renamed}]

  defp settings_pair(_node, _later), do: []

  defp conditions_pair(parts, later_parts) do
    for {%{} = part, %{} = later} <- Enum.zip(List.wrap(parts), List.wrap(later_parts)),
        {%{@eid => eid} = condition, renamed} <-
          Enum.zip(List.wrap(part["when"]), List.wrap(later["when"])),
        is_binary(eid) and renamed != condition,
        do: %{
          "type" => "replace_condition",
          "id" => eid,
          "condition" => Map.delete(renamed, @eid)
        }
  end

  defp cache_pair(%{"id" => id} = node, later) do
    {settings, renamed} = {Node.settings(node), Node.settings(later)}

    for field <- ~w(skip_lookup_when store_when),
        settings[field] != renamed[field],
        do: %{"type" => "set_cache", "id" => id, "field" => field, "value" => renamed[field]}
  end

  defp cache_pair(_node, _later), do: []

  @doc """
  `step` (a stored step or the editor's node, with its id, plugin and
  settings) with its own text, declaration and To rows renamed from key
  `old` of its output `output` to `new`.
  """
  @spec rename_own_output(map(), String.t(), String.t(), String.t()) :: map()
  def rename_own_output(step, output, old, new) do
    case step_id(step) do
      nil -> step
      id -> rename_output(step, id, output, old, new)
    end
  end

  defp rename_output(term, step_id, output, old, new) do
    case Refs.rename(term, :step_output, old, new, scope: {step_id, output}) do
      {:ok, renamed, _done} -> renamed
      {:partial, renamed, _done, _left} -> renamed
    end
  end

  defp step_id(step) do
    case Map.get(step, "id") || Map.get(step, :step_id) || Map.get(step, :id) do
      id when is_binary(id) and id != "" -> id
      _none -> nil
    end
  end

  defp node_ops(node, rename, step_keys) do
    case Node.type(node) do
      :step -> settings_ops(node, rename, step_keys)
      :choice -> conditions_ops(node["branches"], rename)
      :try -> conditions_ops(node["catches"], rename)
      :cache -> cache_ops(node, rename)
      _guard -> []
    end
  end

  # The step whole, so its plugin can rewrite its own text.
  defp settings_ops(%{"id" => id, "settings" => %{} = settings} = step, rename, step_keys) do
    case rename.(Map.take(step, step_keys)) do
      %{"settings" => ^settings} -> []
      %{"settings" => renamed} -> [%{"type" => "set_settings", "id" => id, "settings" => renamed}]
    end
  end

  defp settings_ops(_node, _rename, _step_keys), do: []

  defp conditions_ops(parts, rename) do
    for %{} = part <- List.wrap(parts),
        %{@eid => eid} = condition when is_binary(eid) <- List.wrap(part["when"]),
        renamed = rename.(condition),
        renamed != condition,
        do: %{
          "type" => "replace_condition",
          "id" => eid,
          "condition" => Map.delete(renamed, @eid)
        }
  end

  defp cache_ops(%{"id" => id} = node, rename) do
    for field <- ~w(skip_lookup_when store_when),
        conditions = Node.settings(node)[field],
        is_list(conditions),
        renamed = rename.(conditions),
        renamed != conditions,
        do: %{"type" => "set_cache", "id" => id, "field" => field, "value" => renamed}
  end

  defp cache_ops(_node, _rename), do: []
end
