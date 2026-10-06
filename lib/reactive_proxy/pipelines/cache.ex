defmodule ReactiveProxy.Pipelines.Cache do
  @moduledoc """
  Owns the `:pipelines_cache` ETS table. The pipeline engine and the
  evaluator keep their per-tenant entries in it under tuple keys
  (`{tenant_id, :pipelines}`, `{tenant_id, :eval_mode}`, …).
  """

  alias ReactiveProxy.Pipelines.Evaluator

  # ETS table for caching pipelines per tenant
  @pipelines_cache_table :pipelines_cache

  @doc """
  Starts the ETS cache for pipelines.
  """
  def start do
    case :ets.whereis(@pipelines_cache_table) do
      :undefined ->
        :ets.new(@pipelines_cache_table, [:set, :public, :named_table, {:read_concurrency, true}])

      _ ->
        :ok
    end
  end

  @doc """
  Clears the pipelines cache for a specific tenant or all tenants.

  For one tenant it drops what `Pipelines.Engine` reads (`{tenant_id,
  :pipelines}`, plus the bare `tenant_id` key older entries used) and the
  tenant's host-pipelines cache, as a `{:pipeline_changed, tenant_id}`
  broadcast does. The tenant's evaluation mode is left alone.
  """
  def clear(tenant_id \\ :all) do
    case tenant_id do
      :all ->
        :ets.delete_all_objects(@pipelines_cache_table)

      tenant_id when is_binary(tenant_id) ->
        :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines})
        :ets.delete(@pipelines_cache_table, tenant_id)
        Evaluator.invalidate_host_pipelines_cache(tenant_id)
    end

    :ok
  end
end
