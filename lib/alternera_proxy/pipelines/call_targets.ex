defmodule AlterneraProxy.Pipelines.CallTargets do
  @moduledoc """
  Finds the pipeline a call runs (a `call` step, or Lua's
  `pipeline.call`): an enabled pipeline of the tenant, by id or by name
  (names are unique per tenant), with its sections prepared.

  Callees are read from the engine's prepared cache (`{tenant_id,
  :pipelines}` in `:pipelines_cache`), the list the interpreted cascade
  uses. In compiled mode the engine never fills that cache (a compiled
  request does not need the list), so a miss fills it here
  (`Pipelines.Engine.tenant_pipelines/1`): a compiled caller runs an
  interpreted callee. The cache only holds enabled pipelines, so a
  disabled or deleted callee is not found.

  A preview may run a called pipeline as an editor holds it, saved or not
  (`Pipelines.Preview`'s `:called_drafts`): `draft/2` finds it among
  those, by id or by name as `fetch/2` does, and the runner asks it before
  `fetch/2`. Live traffic has none.
  """

  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Runner

  @doc "The ids of the pipelines `pipeline`'s Call and For each steps run, at any depth."
  @spec called_ids(map()) :: [String.t()]
  def called_ids(pipeline) do
    Flow.keys()
    |> Enum.flat_map(&Flow.get(pipeline, &1))
    |> Node.steps_in()
    |> Enum.flat_map(fn node ->
      case {Node.step_kind(node), Node.settings(node)} do
        {kind, %{"pipeline_id" => id}} when kind in ["call", "for_each"] and is_binary(id) ->
          [id]

        _other ->
          []
      end
    end)
    |> Enum.uniq()
  end

  @doc "`{:ok, prepared_pipeline}` or `:error` when no enabled pipeline of the tenant is `target`."
  @spec fetch(String.t() | nil, String.t() | nil) :: {:ok, map()} | :error
  def fetch(nil, _target), do: :error
  def fetch(_tenant_id, nil), do: :error

  def fetch(tenant_id, target) when is_binary(target) do
    pipelines = cached(tenant_id)

    case Enum.find(pipelines, &(to_string(Map.get(&1, :id)) == target)) ||
           Enum.find(pipelines, &(Map.get(&1, :name) == target)) do
      nil ->
        :error

      pipeline ->
        {:ok,
         Runner.prepare_pipeline(pipeline, %{
           tenant_id: tenant_id,
           pipeline_id: Map.get(pipeline, :id),
           pipeline_name: Map.get(pipeline, :name)
         })}
    end
  end

  def fetch(_tenant_id, _target), do: :error

  @doc """
  The prepared draft among `drafts` (pipeline id => prepared pipeline, the
  preview's `:called_drafts`) that `target` names: by id, else by its
  name. `:error` when none does, and the saved pipeline runs.
  """
  @spec draft(%{optional(String.t()) => map()} | nil, String.t() | nil) :: {:ok, map()} | :error
  def draft(drafts, target) when is_map(drafts) and map_size(drafts) > 0 and is_binary(target) do
    case Map.fetch(drafts, target) do
      {:ok, draft} ->
        {:ok, draft}

      :error ->
        case Enum.find(Map.values(drafts), &(Map.get(&1, :name) == target)) do
          nil -> :error
          draft -> {:ok, draft}
        end
    end
  end

  def draft(_drafts, _target), do: :error

  @doc """
  `pipelines` prepared as a run's own callees (`:pipeline_call_targets`),
  each under its id and its name.
  """
  @spec by_id_and_name([map()], String.t()) :: %{String.t() => map()}
  def by_id_and_name(pipelines, tenant_id) do
    Enum.reduce(pipelines, %{}, fn pipeline, acc ->
      id = Map.get(pipeline, :id) || Map.get(pipeline, "id")
      name = Map.get(pipeline, :name)

      prepared =
        Runner.prepare_pipeline(Map.put_new(pipeline, :tenant_id, tenant_id), %{
          tenant_id: tenant_id,
          pipeline_id: id,
          pipeline_name: name
        })

      acc
      |> Map.put(to_string(id), prepared)
      |> then(&if(name, do: Map.put(&1, name, prepared), else: &1))
    end)
  end

  @doc """
  The tenant's enabled pipelines as a call finds them (the engine's cache,
  filled on a miss), unprepared or prepared: their stored sections are
  there either way.
  """
  @spec pipelines(String.t()) :: [map()]
  def pipelines(tenant_id) when is_binary(tenant_id), do: cached(tenant_id)

  defp cached(tenant_id) do
    case Engine.cached_pipelines(tenant_id) do
      :miss -> Engine.tenant_pipelines(tenant_id)
      pipelines -> pipelines
    end
  end
end
