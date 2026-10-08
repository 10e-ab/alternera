defmodule ReactiveProxy.Pipelines.CallTargets do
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
  """

  alias ReactiveProxy.Pipelines.Engine
  alias ReactiveProxy.Pipelines.Runner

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

  defp cached(tenant_id) do
    case :ets.lookup(:pipelines_cache, {tenant_id, :pipelines}) do
      [{_key, pipelines}] -> pipelines
      [] -> Engine.tenant_pipelines(tenant_id)
    end
  end
end
