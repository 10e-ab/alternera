defmodule Mix.Tasks.Test.Changed.Graph do
  @moduledoc """
  The reference graph `mix test.changed` selects tests from.

  Built from two plain maps the task reads out of Mix's manifests, so the
  selection itself never touches Mix internals:

    * `sources`: project source path => `%{modules: [...], refs: [...],
      external: [...]}` — the modules the file defines, every module it
      references (runtime, compile and export alike) and the files it
      embeds (`.heex` templates).
    * `tests`: test file path => list of modules the file references.

  A module's *dependents* are the project modules whose source references
  it. `expand/3` walks dependents outward from the changed modules for a
  bounded number of hops and never through a *hub*, a module with at least
  `hub_threshold` dependents (`Router`, `Endpoint`, `Repo`, `Settings`,
  `CoreComponents`...). Mix's `--stale` walks the same graph without either
  bound, and reaches 83% of this suite from any web module because
  `Router` is one hop from every LiveView and every ConnCase test.
  """

  use Boundary, classify_to: AlterneraProxyWeb

  defstruct source_modules: %{}, external_source: %{}, dependents: %{}, tests: %{}

  @type t :: %__MODULE__{}

  @doc "Builds the graph from the two maps described in the moduledoc."
  def new(sources, tests) do
    external_source =
      for {path, %{external: ext}} <- sources, file <- ext, into: %{}, do: {file, path}

    dependents =
      Enum.reduce(sources, %{}, fn {_path, %{modules: mods, refs: refs}}, acc ->
        Enum.reduce(refs, acc, fn ref, acc ->
          Map.update(acc, ref, MapSet.new(mods), &Enum.into(mods, &1))
        end)
      end)

    %__MODULE__{
      source_modules: Map.new(sources, fn {path, %{modules: mods}} -> {path, mods} end),
      external_source: external_source,
      dependents: dependents,
      tests: tests
    }
  end

  @doc """
  Maps changed paths to the modules they define. A template maps to the
  source that embeds it. Returns the modules and the paths nothing maps
  to (config files, scripts, assets...).
  """
  def modules_for_paths(%__MODULE__{} = graph, paths) do
    Enum.reduce(paths, {MapSet.new(), []}, fn path, {mods, unmapped} ->
      source = Map.get(graph.external_source, path, path)

      case Map.get(graph.source_modules, source) do
        nil -> {mods, [path | unmapped]}
        found -> {Enum.into(found, mods), unmapped}
      end
    end)
    |> then(fn {mods, unmapped} -> {mods, Enum.reverse(unmapped)} end)
  end

  @doc "Modules with at least `threshold` dependents."
  def hubs(%__MODULE__{dependents: dependents}, threshold) do
    for {mod, deps} <- dependents, MapSet.size(deps) >= threshold, into: MapSet.new(), do: mod
  end

  @doc """
  The changed modules plus their dependents up to `hops` away. A hub is
  neither added nor walked through; a changed module is kept even when it
  is a hub itself, since the tests that reference it directly are exactly
  the ones its change concerns.
  """
  def expand(%__MODULE__{} = graph, seeds, hops, hub_threshold) do
    hubs = hubs(graph, hub_threshold)
    seeds = MapSet.new(seeds)
    do_expand(graph, seeds, seeds, hops, hubs)
  end

  defp do_expand(_graph, acc, _frontier, 0, _hubs), do: acc

  defp do_expand(graph, acc, frontier, hops, hubs) do
    next =
      for mod <- frontier,
          dep <- Map.get(graph.dependents, mod, []),
          dep not in hubs,
          dep not in acc,
          into: MapSet.new(),
          do: dep

    if MapSet.size(next) == 0 do
      acc
    else
      do_expand(graph, MapSet.union(acc, next), next, hops - 1, hubs)
    end
  end

  @doc "The test files that reference any of `modules`, sorted."
  def select_tests(%__MODULE__{tests: tests}, modules) do
    modules = MapSet.new(modules)

    for({path, refs} <- tests, Enum.any?(refs, &(&1 in modules)), do: path)
    |> Enum.sort()
  end
end
