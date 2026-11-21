defmodule AlterneraProxy.Pipelines.ResponseCacheStores do
  @moduledoc """
  The stores a saved pipeline's response caches keep their entries in, and
  clearing them, for the editor's preview (`Clear cached responses`): each
  Response cache step (`Plugins.ResponseCache`) and the cache around the
  Upstream step (`Pipelines.Flow.pivot_cache?/1`). One that names a store
  keeps its entries there, shared with whatever else uses that store;
  every other keeps them in a store of its own, by the pipeline's id, the
  version of its saved sections and its own id, as the runner names them
  (`Pipelines.Runner`'s `response_cache_ref/2`).

  A store lives on each instance (`Pipelines.Store`): clearing empties
  this instance's copy, as the Stores tab does.
  """

  require Logger

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.Store

  @type cache :: %{id: String.t(), ref: Store.store_ref()}

  @doc """
  The response caches of a pipeline's saved sections (`sections`, stored
  form), each with the store it reads. `pipeline_id` is the saved
  pipeline's id: a draft never saved has no store of its own. `tenant_id`
  is the pipeline's tenant, which the steps are prepared for, so a step
  naming an API definition or a registry schema can be read.
  """
  @spec caches(String.t() | nil, String.t() | nil, map()) :: [cache()]
  def caches(_tenant_id, nil, _sections), do: []

  def caches(tenant_id, pipeline_id, sections) when is_map(sections) do
    version =
      Runner.prepare(sections, %{tenant_id: tenant_id, pipeline_id: pipeline_id}).cache_version

    for {node, _path} <- Enum.flat_map(Flow.keys(), &Node.flatten(Flow.get(sections, &1), &1)),
        is_map(node),
        settings = cache_settings(node),
        settings != nil,
        id = Node.id(node),
        do: %{id: id, ref: ref(settings, pipeline_id, version, id)}
  end

  # A Response cache step keeps its store in its settings; the cache around
  # Upstream on itself.
  defp cache_settings(node) do
    if Flow.pivot_cache?(node),
      do: node,
      else: StepAnalysis.response_cache_settings(node)
  end

  defp ref(settings, pipeline_id, version, id) do
    case Map.get(settings, "store", Map.get(settings, :store)) do
      store when is_binary(store) and store != "" -> {:named, store}
      _own -> {:private, to_string(pipeline_id), version, id}
    end
  end

  @doc """
  Empties the stores of `caches` on this instance: `{:ok, removed}`, the
  entries removed, or `{:error, reason}` for the first store that failed.
  A store two caches share is cleared once.
  """
  @spec clear(String.t(), [cache()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def clear(tenant_id, caches) do
    caches
    |> Enum.map(& &1.ref)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, 0}, fn ref, {:ok, removed} ->
      case Store.clear(tenant_id, ref) do
        {:ok, count} ->
          {:cont, {:ok, removed + count}}

        {:error, reason} = error ->
          Logger.error(
            "Could not clear the response cache store #{inspect(ref)} of tenant #{tenant_id}: " <>
              inspect(reason)
          )

          {:halt, error}
      end
    end)
  end
end
