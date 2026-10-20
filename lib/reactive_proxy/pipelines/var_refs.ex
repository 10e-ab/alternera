defmodule ReactiveProxy.Pipelines.VarRefs do
  @moduledoc """
  The exchange variables a pipeline's steps read and write, found in their
  stored settings, so the editor can show what a pipeline expects the
  others to set (its contract, otherwise only in its scripts) and flag a
  name nothing sets.

    * Reads: `vars.<name>` and `vars["<name>"]` in a script's `source`
      (Lua), and `${var.<name>}` (with or without a path after it) in any
      setting that takes a template (`Proxy.HttpUtils`). A name built at
      run time (`vars[k]`) is not found.
    * Writes: every location a step writes to that is a variable: a
      `target` or a To row's `to` of `%{"in" => "vars", "name" => name}`.

  Both walk the whole tree: steps in a Try, its catches, a Choice's
  branches and On error alike. The result is plain names, sorted; the key
  the values written to Outer pipeline parameters are held under
  (`Location.outer_key/0`) is never one.

  `step_reads/1` does the same for the outputs a pipeline's steps read of
  each other (`Pipelines.StepOutputs`): `{"in": "steps"}` locations,
  `${steps.…}` templates and `step` conditions
  (`StepOutputs.settings_refs/1`), and a script's `steps` table
  (`Script.Reads`, `StepOutputs.script_refs/1`).
  """

  require Logger

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.StepOutputs
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Script.Reads

  @lua_dot ~r/\bvars\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)/
  @lua_index ~r/\bvars\s*\[\s*(["'])(.+?)\1\s*\]/
  @template ~r/\$\{var\.([A-Za-z_][A-Za-z0-9_-]*)/

  @doc "The variable names `sections` (stored form, any nesting) read."
  @spec reads(term()) :: [String.t()]
  def reads(sections),
    do: sections |> collect(&read_names/2, MapSet.new()) |> without_reserved() |> sorted()

  @doc "The variable names `sections` (stored form, any nesting) write."
  @spec writes(term()) :: [String.t()]
  def writes(sections),
    do: sections |> collect(&written_names/2, MapSet.new()) |> without_reserved() |> sorted()

  @doc """
  The step outputs `sections` (stored form, any nesting) read, as
  `%{reads: ["<id>.<output>", …], any?: boolean}`: sorted, `<id>` alone for
  a script that reads a step's whole table, and `any?` when a script
  reaches `steps` by a name it computes, which may be any step.
  """
  @spec step_reads(term()) :: %{reads: [String.t()], any?: boolean()}
  def step_reads(sections) do
    {pairs, any?} =
      collect(
        sections,
        &step_read_pairs/2,
        {MapSet.new(StepOutputs.settings_refs(sections)), false}
      )

    reads =
      pairs
      |> Enum.map(fn
        {id, nil} -> id
        {id, output} -> "#{id}.#{output}"
      end)
      |> Enum.uniq()
      |> Enum.sort()

    %{reads: reads, any?: any?}
  end

  defp step_read_pairs(%{} = map, {pairs, any?} = acc) do
    with "script" <- to_string(get(map, :plugin)),
         %{} = settings <- get(map, :settings),
         source when is_binary(source) <- get(settings, :source) do
      case source |> Reads.analyse() |> StepOutputs.script_refs() do
        {:ok, found} -> {Enum.reduce(found, pairs, &MapSet.put(&2, &1)), any?}
        :unknown -> {pairs, true}
      end
    else
      _not_a_script -> acc
    end
  end

  defp step_read_pairs(_text, acc), do: acc

  @doc """
  The names the tenant's other pipelines write, read as `actor`: the ones
  a pipeline may count on being set. `except` is the pipeline being
  edited, whose own writes the editor reads from what it holds. An empty
  set when the pipelines cannot be read (logged).
  """
  @spec tenant_writes(String.t(), term(), String.t() | nil) :: MapSet.t(String.t())
  def tenant_writes(tenant_id, actor, except) do
    query =
      Pipeline
      |> Ash.Query.select([:id, :before, :implementation, :after, :on_error])

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, pipelines} ->
        pipelines
        |> Enum.reject(&(to_string(&1.id) == to_string(except)))
        |> Enum.flat_map(fn pipeline ->
          writes([pipeline.before, pipeline.implementation, pipeline.after, pipeline.on_error])
        end)
        |> MapSet.new()

      {:error, error} ->
        Logger.error(
          "VarRefs: could not read the pipelines of tenant #{tenant_id}: #{inspect(error)}"
        )

        MapSet.new()
    end
  end

  # -- the walk -------------------------------------------------------------------

  defp collect(%_{} = _struct, _fun, acc), do: acc

  defp collect(%{} = map, fun, acc) do
    acc = fun.(map, acc)
    Enum.reduce(map, acc, fn {_key, value}, acc -> collect(value, fun, acc) end)
  end

  defp collect(list, fun, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect(&1, fun, &2))

  defp collect(text, fun, acc) when is_binary(text), do: fun.(text, acc)
  defp collect(_other, _fun, acc), do: acc

  # A script's source is Lua; any other string may hold a template.
  defp read_names(%{} = map, acc) do
    case get(map, :source) do
      source when is_binary(source) -> add(acc, lua_reads(source))
      _none -> acc
    end
  end

  defp read_names(text, acc) when is_binary(text),
    do: add(acc, scan(@template, text, 0))

  defp lua_reads(source), do: scan(@lua_dot, source, 0) ++ scan(@lua_index, source, 1)

  defp scan(regex, text, index) do
    regex
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(&Enum.at(&1, index))
  end

  defp written_names(%{} = map, acc) do
    Enum.reduce([:target, :to], acc, fn key, acc ->
      case get(map, key) do
        %{} = location -> add(acc, var_name(location))
        _none -> acc
      end
    end)
  end

  defp written_names(_text, acc), do: acc

  defp var_name(location) do
    case {to_string(get(location, :in)), get(location, :name)} do
      {"vars", name} when is_binary(name) and name != "" -> [name]
      _other -> []
    end
  end

  defp add(acc, names), do: Enum.reduce(names, acc, &MapSet.put(&2, &1))
  defp sorted(set), do: set |> MapSet.to_list() |> Enum.sort()

  # The key the values written to Outer pipeline parameters are held under in
  # the variables (`Location.outer_key/0`) is no variable a step reads
  # or writes.
  defp without_reserved(set), do: MapSet.delete(set, Location.outer_key())

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
