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
  branches and On error alike. The result is plain names, sorted.
  """

  require Logger

  alias ReactiveProxy.Pipelines.Pipeline

  @lua_dot ~r/\bvars\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)/
  @lua_index ~r/\bvars\s*\[\s*(["'])(.+?)\1\s*\]/
  @template ~r/\$\{var\.([A-Za-z_][A-Za-z0-9_-]*)/

  @doc "The variable names `sections` (stored form, any nesting) read."
  @spec reads(term()) :: [String.t()]
  def reads(sections), do: sections |> collect(&read_names/2, MapSet.new()) |> sorted()

  @doc "The variable names `sections` (stored form, any nesting) write."
  @spec writes(term()) :: [String.t()]
  def writes(sections), do: sections |> collect(&written_names/2, MapSet.new()) |> sorted()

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

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
