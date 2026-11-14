defmodule AlterneraProxy.Pipelines.StoreRefs do
  @moduledoc """
  The store names a pipeline's steps read and write (spec 062, research
  R15), for the save-time warning "this pipeline reads a store nothing
  writes" (`Changes.ValidateSections`): a typo in a store name otherwise
  shows only as a key that is never found.

  A Store step's `get` and `list` read its `store`; `put` and `update` write it.
  A response cache, container or step, that names a `store` writes it: its
  entries are kept there, and a step may read them back.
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
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.StoreConfig

  @doc "`{reads, writes}`: the store names the steps of `lists` read and write, as sets."
  @spec refs(map() | [map()]) :: {MapSet.t(String.t()), MapSet.t(String.t())}
  def refs(lists_or_nodes) do
    sites = sites(lists_or_nodes)

    {for(%Ref{role: :read, name: name} <- sites, into: MapSet.new(), do: name),
     for(%Ref{role: :write, name: name} <- sites, into: MapSet.new(), do: name)}
  end

  @doc """
  Every place the steps of `lists` (a pipeline's sections, or a list of
  nodes) name a store (`Pipelines.Refs.Ref`, kind `:store`): a Store step's
  `store` (a `:location`, `path` its settings) and the names a step's own
  text reads and writes literally (`:lua`, `StepAnalysis.stores/1`). What
  `refs/1` names.
  """
  @spec sites(map() | [map()]) :: [Ref.t()]
  def sites(lists) when is_map(lists) do
    Enum.flat_map(Flow.keys(), fn section ->
      case Walk.section_key(lists, section) do
        nil -> []
        key -> list_sites(Map.fetch!(lists, key), section, [key])
      end
    end)
  end

  def sites(nodes) when is_list(nodes), do: list_sites(nodes, "", [])

  defp list_sites(nodes, section, base) do
    for %{node: node} = entry <- Walk.list_nodes(nodes, section, base),
        Node.type(node) in [:step, :cache],
        {name, form, role} <- step_sites(node),
        do: %Ref{
          kind: :store,
          name: name,
          section: entry.section,
          node: entry.label,
          path: entry.at ++ [Walk.settings_key(node)],
          form: form,
          role: role
        }
  end

  # A stored step has string keys, an editor's tree node atom keys for its
  # own fields (`Walk.field/2` reads either).
  defp step_sites(step) do
    if Node.type(step) == :cache or StepAnalysis.response_cache_settings(step) != nil,
      do: cache_sites(Walk.fetch_settings(step)),
      else: plain_step_sites(step)
  end

  # A response cache, container or step, that names a store keeps its
  # entries there: it writes the store (and reads its own entries back,
  # which needs no other writer).
  defp cache_sites(%{"store" => name}) when is_binary(name) and name != "",
    do: [{name, :location, :write}]

  defp cache_sites(_settings), do: []

  defp plain_step_sites(step) do
    case {Walk.field(step, "plugin"), Walk.fetch_settings(step)} do
      {"store", %{"store" => name} = settings} when is_binary(name) ->
        case settings["operation"] do
          op when op in ["get", "list"] -> [{name, :location, :read}]
          op when op in ["put", "update"] -> [{name, :location, :write}]
          _other -> []
        end

      _other ->
        {reads, writes} = StepAnalysis.stores(step)

        for(name <- reads, do: {name, :lua, :read}) ++
          for(name <- writes, do: {name, :lua, :write})
    end
  end

  @doc """
  The tenant's store names an editor suggests for a field that names a
  store (a Store step's, a response cache's): the named stores this
  instance holds entries or counters of, and those with a `StoreConfig`
  row, sorted. A database error is logged and leaves the configured ones
  out.
  """
  @spec tenant_names(String.t() | nil) :: [String.t()]
  def tenant_names(nil), do: []

  def tenant_names(tenant_id) do
    held = for %{ref: {:named, name}} <- Store.list_stores(tenant_id), do: name

    configured =
      case StoreConfig.list_for_tenant(tenant_id, authorize?: false, tenant: tenant_id) do
        {:ok, rows} ->
          Enum.map(rows, & &1.name)

        {:error, error} ->
          Logger.error(
            "StoreRefs could not read the store names of tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end

    Enum.sort(Enum.uniq(held ++ configured))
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
