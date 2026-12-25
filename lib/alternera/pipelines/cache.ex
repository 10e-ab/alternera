defmodule Alternera.Pipelines.Cache do
  @moduledoc """
  Owns the `:pipelines_cache` ETS table. The pipeline engine and the
  evaluator keep their per-tenant entries in it under tuple keys
  (`{tenant_id, :pipelines}`, `{tenant_id, :eval_mode}`, …), and
  `RegexCache`, `HostPattern` and `PluginCache` memoise in it too, so a
  scan of the table (`clear/2`'s `select_delete`) walks every one of them.
  """

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Evaluator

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
  :pipelines}`, plus the bare `tenant_id` key older entries used), each
  named environment's prepared set (`{tenant_id, :environment_pipelines,
  id}`, `{tenant_id, :saved_pipelines}`), the registry schemas test
  assertions resolved (`{tenant_id, :assertion_schemas}`), the lock of a list being built (`{tenant_id, :pipelines_storing}`) and the
  tenant's host index and per-host verdicts
  (`Evaluator.invalidate_host_pipelines_cache/1`, one scan of the table).
  The tenant's evaluation mode is left alone. `reason` names why, for the
  `[:alternera, :pipelines, :cache, :invalidated]` telemetry event.
  """
  def clear(tenant_id \\ :all, reason \\ :cleared)

  def clear(:all, _reason) do
    :ets.delete_all_objects(@pipelines_cache_table)
    Engine.erase_pipelines(:all)
    :ok
  end

  def clear(tenant_id, reason) when is_binary(tenant_id) do
    # The builder's lock first: a build in flight read the pipelines before
    # this clear, and finds its lock gone once it has stored
    # (`Engine.fill_pipelines/2`), so it takes its list back out.
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines_storing})
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines})
    :ets.delete(@pipelines_cache_table, tenant_id)
    # A save reached the database: the next miss reads it, whatever the
    # last read did (`Engine.recently_unread/1`).
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines_unread})
    # Each environment's prepared set (`Engine`'s `environment_set/2`).
    :ets.match_delete(@pipelines_cache_table, {{tenant_id, :environment_pipelines, :_}, :_})
    # What is saved, prepared for the environments that follow saves
    # (`Engine`'s `saved_set/1`).
    :ets.delete(@pipelines_cache_table, {tenant_id, :saved_pipelines})
    # The registry schemas test assertions resolved
    # (`Testing.AssertionSchemas`), which change with what a pipeline reads.
    :ets.delete(@pipelines_cache_table, {tenant_id, :assertion_schemas})
    # The APIs that check access, per traffic (`ApiDefinitions.AccessTable`):
    # the claims of reads in flight first, so a read that started before
    # this clear finds its claim gone and does not keep what it read.
    :ets.match_delete(@pipelines_cache_table, {{tenant_id, :api_access, {:claim, :_}}, :_})
    :ets.match_delete(@pipelines_cache_table, {{tenant_id, :api_access, :_}, :_})
    # The list the row named lives in `:persistent_term`: it goes too, unless
    # it is the one the engine falls back on (`{tenant_id, :pipelines_served}`).
    Engine.erase_pipelines(tenant_id)
    Evaluator.invalidate_host_pipelines_cache(tenant_id)

    :telemetry.execute(
      [:alternera, :pipelines, :cache, :invalidated],
      %{count: 1},
      %{tenant_id: tenant_id, reason: reason}
    )

    :ok
  end

  @doc """
  Drops everything kept for a deleted tenant, the list the engine falls back
  on included, which `clear/2` spares and nothing else would ever replace.
  """
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id) when is_binary(tenant_id) do
    clear(tenant_id, :tenant_deleted)
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines_served})
    :ets.delete(@pipelines_cache_table, {tenant_id, :pipelines_poor_reads})
    AccessTable.forget(tenant_id)
    Engine.erase_pipelines(tenant_id)
  end
end
