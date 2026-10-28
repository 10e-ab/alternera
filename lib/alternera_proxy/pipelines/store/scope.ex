defmodule AlterneraProxy.Pipelines.Store.Scope do
  @moduledoc """
  The private store of a pipeline test run (spec 067, research R4).

  A run's Store steps, Lua `store.*`, cache containers and response cache
  use the real store under a **scoped tenant key**,
  `"<tenant_id>#run-<created_ms>-<n>"`, instead of the tenant's own. The
  store's tables, counters, eviction and writer all key on the tenant
  string, so the scope's rows, counters and evictions are its own: a run
  never reads, evicts or counts against the tenant's entries, and live
  traffic never evicts the run's.

  What a store is allowed to hold is still the tenant's: `Store.Limits`,
  its secret flags and `Store.settings/1` read the tenant the scope was
  made for (`config_tenant/1`). Tenant ids are UUIDs, so the `#run-`
  marker cannot occur in one.

  A run drops its scope when it ends (`Store.drop_tenant/1`);
  `Store.Sweeper` drops a scope a crashed run left behind once it is older
  than #{10} minutes (`created_ms/1`).
  """

  @marker "#run-"

  @doc "A new scoped tenant key for a run in `tenant_id`."
  @spec new(binary(), integer()) :: binary()
  def new(tenant_id, created_ms \\ System.system_time(:millisecond))
      when is_binary(tenant_id) and is_integer(created_ms) do
    "#{tenant_id}#{@marker}#{created_ms}-#{:erlang.unique_integer([:positive])}"
  end

  @doc "Whether `tenant` is a run's scoped key."
  @spec scoped?(term()) :: boolean()
  def scoped?(tenant) when is_binary(tenant), do: String.contains?(tenant, @marker)
  def scoped?(_tenant), do: false

  @doc "The tenant whose settings and limits apply: the tenant itself, unless scoped."
  @spec config_tenant(binary() | nil) :: binary() | nil
  def config_tenant(tenant) when is_binary(tenant) do
    case :binary.split(tenant, @marker) do
      [base, _rest] -> base
      [base] -> base
    end
  end

  def config_tenant(tenant), do: tenant

  @doc "When a scoped key was made (system time, ms); nil for a tenant's own key."
  @spec created_ms(binary()) :: integer() | nil
  def created_ms(tenant) when is_binary(tenant) do
    with [_base, rest] <- :binary.split(tenant, @marker),
         [ms, _n] <- String.split(rest, "-", parts: 2),
         {created, ""} <- Integer.parse(ms) do
      created
    else
      _not_scoped -> nil
    end
  end
end
