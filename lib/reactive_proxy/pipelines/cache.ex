defmodule ReactiveProxy.Pipelines.Cache do
  @moduledoc """
  Owns the `:pipelines_cache` ETS table. The pipeline engine and the
  evaluator keep their per-tenant entries in it under tuple keys
  (`{tenant_id, :pipelines}`, `{tenant_id, :eval_mode}`, …), and
  `RegexCache`, `HostPattern` and `JsonSchema` memoise in it too, so a
  scan of the table (`clear/2`'s `select_delete`) walks every one of them.
  """

  alias ReactiveProxy.Pipelines.Engine
  alias ReactiveProxy.Pipelines.Evaluator

  # ETS table for caching pipelines per tenant
  @pipelines_cache_table :pipelines_cache

  @doc """
  Starts the ETS cache for pipelines, and the engine's statistics counters
  with it, so the first request finds both.
  """
  def start do
    Engine.ensure_stats()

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
  tenant's host index and per-host verdicts
  (`Evaluator.invalidate_host_pipelines_cache/1`, one scan of the table).
  The tenant's evaluation mode is left alone. `reason` names why, for the
  `[:reactive_proxy, :pipelines, :cache, :invalidated]` telemetry event.
  """
  def clear(tenant_id \\ :all, reason \\ :cleared)

  def clear(:all, _reason) do
    :ets.delete_all_objects(@pipelines_cache_table)
    :ok
  end

  def clear(tenant_id, reason) when is_binary(tenant_id) do
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines})
    :ets.delete(@pipelines_cache_table, tenant_id)
    Evaluator.invalidate_host_pipelines_cache(tenant_id)

    :telemetry.execute(
      [:reactive_proxy, :pipelines, :cache, :invalidated],
      %{count: 1},
      %{tenant_id: tenant_id, reason: reason}
    )

    :ok
  end
end
