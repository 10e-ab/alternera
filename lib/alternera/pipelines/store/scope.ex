defmodule Alternera.Pipelines.Store.Scope do
  @moduledoc """
  The store keys that are not a tenant's own: a pipeline test run's
  private store (spec 067, research R4) and an environment's stores.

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

  A send of a draft (`Pipelines.Engine`) runs in a scope of its own too,
  `draft/3`: every send of the same draft within the same hour shares one,
  so that a cache the draft fills answers its next send, and live traffic
  never reads it. It is dropped as a crashed run's is, once its hour is over.

  An environment's stores use the key `"<tenant_id>@env-<environment_id>"`
  (`environment/2`), so a request in an environment reads and writes its
  own entries and counters and never the default environment's or another
  environment's. Unlike a run's, an environment's key is a full store key:
  synchronized stores keep its entries on their ring owners, persistent
  stores write its rows (with the environment in the row's key,
  `Store.Persistent`), and the sweeper leaves it alone. Its limits and
  settings are the tenant's (`config_tenant/1`), counted for each
  environment apart. The default environment keeps the tenant's own key.
  A pipeline test run's scope is always made from the tenant's own key
  (`Pipelines.TestRun`), and where a run has one it wins over the
  environment (`Pipelines.Runner`); `split/1` and `config_tenant/1` also
  read a scope made from an environment's key.
  """

  @marker "#run-"
  @environment_marker "@env-"

  @doc "A new scoped tenant key for a run in `tenant_id`."
  @spec new(binary(), integer()) :: binary()
  def new(tenant_id, created_ms \\ System.system_time(:millisecond))
      when is_binary(tenant_id) and is_integer(created_ms) do
    "#{tenant_id}#{@marker}#{created_ms}-#{:erlang.unique_integer([:positive])}"
  end

  @hour_ms 3_600_000
  @draft "draft-"

  @doc """
  The scoped key the sends of draft `key` share in the hour of `now_ms`,
  made from a store key (`environment/2`). Its `created_ms/1` is the end of
  that hour, so the sweeper leaves it alone until then.
  """
  @spec draft(binary(), String.t(), integer()) :: binary()
  def draft(tenant, key, now_ms \\ System.system_time(:millisecond))
      when is_binary(tenant) and is_binary(key) and is_integer(now_ms),
      do: "#{tenant}#{@marker}#{(div(now_ms, @hour_ms) + 1) * @hour_ms}-#{@draft}#{key}"

  @doc "Whether `tenant` is a scoped key of a draft's sends (`draft/3`)."
  @spec draft?(binary()) :: boolean()
  def draft?(tenant) when is_binary(tenant) do
    case :binary.split(tenant, @marker) do
      [_base, rest] -> String.contains?(rest, "-" <> @draft)
      [_not_scoped] -> false
    end
  end

  @doc """
  The environment whose Throttle and Circuit breaker states a run in store
  scope `scope` uses: `environment_id`, but for a draft's run (`draft/3`),
  which has a space of its own, named after the draft, so that a draft never
  spends a live throttle's turns nor opens a live breaker. It has no hour in
  it: a gate's state ends by itself once it is idle.
  """
  @spec gates(binary() | nil, binary() | nil) :: binary() | nil
  def gates(scope, environment_id) when is_binary(scope) do
    with [_base, run] <- :binary.split(scope, @marker),
         [_ends, key] <- :binary.split(run, "-" <> @draft) do
      "#{environment_id}##{@draft}#{key}"
    else
      _not_a_drafts -> environment_id
    end
  end

  def gates(nil, environment_id), do: environment_id

  @doc "Whether `tenant` is a run's scoped key."
  @spec scoped?(term()) :: boolean()
  def scoped?(tenant) when is_binary(tenant), do: String.contains?(tenant, @marker)
  def scoped?(_tenant), do: false

  @doc """
  The store key of environment `environment_id` in `tenant_id`: the
  tenant's own key for the default environment (`nil`).
  """
  @spec environment(binary() | nil, binary() | nil) :: binary() | nil
  def environment(tenant_id, nil), do: tenant_id
  def environment(nil, _environment_id), do: nil

  def environment(tenant_id, environment_id)
      when is_binary(tenant_id) and is_binary(environment_id),
      do: tenant_id <> @environment_marker <> environment_id

  @doc """
  The tenant and environment a store key belongs to, `{tenant_id,
  environment_id | nil}`; a run's scope gives the key it was made from.
  """
  @spec split(binary()) :: {binary(), binary() | nil}
  def split(tenant) when is_binary(tenant) do
    [base | _run] = :binary.split(tenant, @marker)

    case :binary.split(base, @environment_marker) do
      [tenant_id, environment_id] -> {tenant_id, environment_id}
      [tenant_id] -> {tenant_id, nil}
    end
  end

  @doc "The environment id of a store key, nil for the default environment."
  @spec environment_id(binary()) :: binary() | nil
  def environment_id(tenant) when is_binary(tenant), do: tenant |> split() |> elem(1)

  @doc """
  The tenant whose settings and limits apply: the tenant itself, for its
  own key, a run's scope and an environment's key alike.
  """
  @spec config_tenant(binary() | nil) :: binary() | nil
  def config_tenant(tenant) when is_binary(tenant), do: tenant |> split() |> elem(0)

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
