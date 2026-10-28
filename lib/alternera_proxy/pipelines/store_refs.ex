defmodule AlterneraProxy.Pipelines.StoreRefs do
  @moduledoc """
  The store names a pipeline's steps read and write (spec 062, research
  R15), for the save-time warning "this pipeline reads a store nothing
  writes" (`Changes.ValidateSections`): a typo in a store name otherwise
  shows only as a key that is never found.

  A Store step's `get` and `list` read its `store`; `put` and `update` write it.
  A Script step's Lua is scanned for `store.get("<name>"` (a read) and
  `store.put("<name>"` / `store.update("<name>"` (a write), with a literal
  name in either quote; a name built at run time is not seen, which can
  only make the warning quieter, never wrong.

  `unwritten/3` is the warning's question: the names this pipeline reads
  that neither it, nor another pipeline of the tenant, writes, and that
  have no `StoreConfig` row (an admin who configured a store knows it).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.StoreConfig

  @lua_read ~r/store\.(?:get|list)\(\s*(?:"([A-Za-z0-9_.-]{1,64})"|'([A-Za-z0-9_.-]{1,64})')/
  @lua_write ~r/store\.(?:put|update)\(\s*(?:"([A-Za-z0-9_.-]{1,64})"|'([A-Za-z0-9_.-]{1,64})')/

  @doc "`{reads, writes}`: the store names the steps of `lists` read and write, as sets."
  @spec refs(map() | [map()]) :: {MapSet.t(String.t()), MapSet.t(String.t())}
  def refs(lists) when is_map(lists),
    do: lists |> Map.values() |> Enum.filter(&is_list/1) |> Enum.concat() |> refs()

  def refs(nodes) when is_list(nodes) do
    nodes
    |> Node.steps_in()
    |> Enum.reduce({MapSet.new(), MapSet.new()}, fn step, {reads, writes} ->
      {r, w} = step_refs(step)
      {MapSet.union(reads, r), MapSet.union(writes, w)}
    end)
  end

  defp step_refs(%{"plugin" => "store", "settings" => %{"store" => name} = settings})
       when is_binary(name) do
    case settings["operation"] do
      op when op in ["get", "list"] -> {MapSet.new([name]), MapSet.new()}
      op when op in ["put", "update"] -> {MapSet.new(), MapSet.new([name])}
      _other -> {MapSet.new(), MapSet.new()}
    end
  end

  defp step_refs(%{"plugin" => "script", "settings" => %{"source" => source}})
       when is_binary(source),
       do: {names(@lua_read, source), names(@lua_write, source)}

  defp step_refs(_step), do: {MapSet.new(), MapSet.new()}

  defp names(regex, source) do
    regex
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.map(fn groups -> Enum.find(groups, &(&1 != "")) end)
    |> MapSet.new()
  end

  @doc """
  The names `lists` (the pipeline's sections as they will be saved) read
  that nothing in the tenant writes and that have no StoreConfig row.
  `pipeline_id` is left out of the tenant's other pipelines (its stored
  version is being replaced). A database error answers `[]`: the warning
  is advice, never a refusal.
  """
  @spec unwritten(map(), String.t() | nil, String.t() | nil) :: [String.t()]
  def unwritten(lists, tenant_id, pipeline_id) do
    {reads, writes} = refs(lists)
    candidates = MapSet.difference(reads, writes)

    if MapSet.size(candidates) == 0 or is_nil(tenant_id) do
      []
    else
      with {:ok, others} <- other_writes(tenant_id, pipeline_id),
           {:ok, configured} <- configured(tenant_id) do
        candidates
        |> MapSet.difference(others)
        |> MapSet.difference(configured)
        |> Enum.sort()
      else
        {:error, _error} -> []
      end
    end
  end

  defp other_writes(tenant_id, pipeline_id) do
    query = Ash.Query.filter(Pipeline, tenant_id == ^tenant_id)
    query = if pipeline_id, do: Ash.Query.filter(query, id != ^pipeline_id), else: query

    query
    |> Ash.Query.select([:id | Flow.keys()])
    |> Ash.read(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        writes =
          pipelines
          |> Enum.flat_map(fn pipeline -> Enum.flat_map(Flow.keys(), &Flow.get(pipeline, &1)) end)
          |> refs()
          |> elem(1)

        {:ok, writes}

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} for the store warning: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp configured(tenant_id) do
    case StoreConfig.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
      {:ok, rows} ->
        {:ok, MapSet.new(rows, & &1.name)}

      {:error, error} ->
        Logger.error("Could not read the store configs of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end
end
