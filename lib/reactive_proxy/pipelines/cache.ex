defmodule ReactiveProxy.Pipelines.Cache do
  @moduledoc """
  Owns the `:pipelines_cache` ETS table. The pipeline engine and the
  evaluator keep their per-tenant entries in it under tuple keys
  (`{tenant_id, :pipelines}`, `{tenant_id, :eval_mode}`, …).
  """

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
  """
  def clear(tenant_id \\ :all) do
    case tenant_id do
      :all ->
        :ets.delete_all_objects(@pipelines_cache_table)

      tenant_id when is_binary(tenant_id) ->
        :ets.delete(@pipelines_cache_table, tenant_id)
    end

    :ok
  end
end
