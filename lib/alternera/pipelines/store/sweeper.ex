defmodule Alternera.Pipelines.Store.Sweeper do
  @moduledoc """
  Housekeeping of the pipeline store (spec 062, research R2, R9).

    * Every #{10} seconds it finds the rows whose lifetime has passed and
      has their tenant's `Store.Writer` remove them (a read already treats
      them as absent; the sweep frees their memory and their counters).
    * When it starts it removes every `tenants/*/cache` directory under
      the body storage root: the bodies cached responses spilled to disk
      by an earlier run of the proxy, whose entries died with it (D1).
    * It drops a cache container's own entries (`{:private, pipeline_id,
      version, container_id}`) whose version is not the one its pipeline
      has now (spec 062 R4, Q2): a save that changed the steps left them
      unreachable. It compares against the pipelines this instance's
      engine has loaded (`Pipelines.Engine.cached_pipelines/1`), on each
      pass and #{2} seconds after a pipeline of the tenant changed
      (`"pipelines:changes"`); a tenant whose list is not loaded is left
      for a later pass. A pipeline that is gone takes its entries with it.
      A pipeline test run's scope is skipped (`sweep_loaded_versions/1`).
    * It drops a pipeline test run's private store (`Store.Scope`) older
      than #{10} minutes: a run drops its own when it ends, so one still
      there is a crashed run's (spec 067).
    * In a cluster, it drops the rows of synchronized stores this node
      does not own (`Store.drop_unowned/2`): keys the ring moved away, and
      a `:local` fallback's rows once their owner answers again.
    * While the `persistent_store` licence is on, it deletes the expired
      rows of persistent stores (`Store.Persistent.sweep_expired/0`), and
      once at start and every #{60} minutes the rows of environments that
      no longer exist (`Store.Persistent.sweep_deleted_environments/0`), but
      not while the database is offline (`Proxy.DatabaseHealth`). Every node does; two at once only race on rows both would delete. The test
      suite turns this off (`sweep_persistent: false`): the sweeper's
      process has no sandbox connection.
  """

  use GenServer

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.Licensing
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Table
  alias Alternera.Proxy.DatabaseHealth

  @interval_ms 10_000
  @batch 1_000
  @after_change_ms 2_000
  @stale_scope_ms 10 * 60_000
  @orphans_interval_ms 60 * 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Runs a sweep now and waits for it (tests, and the stores view's refresh)."
  @spec sweep_now() :: :ok
  def sweep_now, do: GenServer.call(__MODULE__, :sweep, 30_000)

  @doc """
  Drops the cache containers' own entries of `tenant_id` that belong to
  no current version of their pipeline. `pipelines` are the tenant's
  prepared pipelines; by default the engine's (loaded from the database
  when it holds none).
  """
  @spec sweep_versions(binary(), [map()] | nil) :: :ok
  def sweep_versions(tenant_id, pipelines \\ nil) do
    pipelines = pipelines || Engine.tenant_pipelines(tenant_id)
    current = Map.new(pipelines, &{to_string(Map.get(&1, :id)), Map.get(&1, :cache_version)})

    for %{ref: {:private, pipeline_id, version, _container} = ref} <- Store.list_stores(tenant_id),
        stale?(current, pipeline_id, version) do
      case Store.drop_store(tenant_id, ref) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Pipeline store: could not drop the old cache entries #{inspect(ref)} of tenant " <>
              "#{tenant_id}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  # Gone, or prepared at another version. A pipeline prepared without a
  # version (by code older than the cache) says nothing either way.
  defp stale?(current, pipeline_id, version) do
    case Map.fetch(current, pipeline_id) do
      :error -> true
      {:ok, nil} -> false
      {:ok, current_version} -> current_version != version
    end
  end

  @impl true
  def init(opts) do
    if Keyword.get(opts, :wipe_spill_dirs, true), do: wipe_spill_dirs()
    Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:changes")
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    sweep()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    sweep_loaded_versions(:all)
    drop_stale_scopes(System.system_time(:millisecond))
    drop_unowned()
    state = sweep_persistent(state)
    schedule()
    {:noreply, state}
  end

  def handle_info({event, tenant_id, _origin}, state)
      when event in [:pipeline_changed, :pipelines_deleted] do
    Process.send_after(self(), {:sweep_versions, tenant_id}, @after_change_ms)
    {:noreply, state}
  end

  def handle_info({event, tenant_id}, state)
      when event in [:pipeline_changed, :pipelines_deleted] do
    Process.send_after(self(), {:sweep_versions, tenant_id}, @after_change_ms)
    {:noreply, state}
  end

  def handle_info({:sweep_versions, tenant_id}, state) do
    sweep_loaded_versions([tenant_id])
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @doc """
  Runs `sweep_versions/2` for the store keys that hold cache containers'
  own entries (`:all`), or those of the tenants given, each against the
  list of pipelines it serves: a tenant's own key against the list its
  engine has loaded (no database read), an environment's
  (`Store.Scope.environment/2`) against the set that environment serves
  (`Engine.served_set/2`, Live's loaded list for one that serves Live's;
  a set not read is logged there and skipped here). A pipeline test run's
  scope (`Store.Scope`) is never swept: its entries belong to the version
  the run prepared, which need not be the one the engine holds, and the
  run drops them itself when it ends.
  """
  @spec sweep_loaded_versions(:all | [binary()]) :: :ok
  def sweep_loaded_versions(tenants) do
    keys =
      Table.stats()
      |> :ets.select([
        {{{:"$1", {:private, :_, :_, :_}}, :_, :_, :_, :_, :_, :_, :_}, [], [:"$1"]}
      ])
      |> Enum.uniq()
      |> Enum.reject(&Scope.scoped?/1)

    keys =
      if tenants == :all,
        do: keys,
        else:
          (tenants ++ keys)
          |> Enum.uniq()
          |> Enum.filter(&(Scope.config_tenant(&1) in tenants and not Scope.scoped?(&1)))

    for key <- keys do
      case served_pipelines(Scope.split(key)) do
        pipelines when is_list(pipelines) -> sweep_versions(key, pipelines)
        _miss -> :ok
      end
    end

    :ok
  end

  defp served_pipelines({tenant, nil}), do: Engine.cached_pipelines(tenant)

  defp served_pipelines({tenant, environment}) do
    case Engine.served_set(tenant, environment) do
      {:ok, pipelines} -> pipelines
      :default -> Engine.cached_pipelines(tenant)
      :error -> :miss
    end
  end

  @doc "How old a run's scope must be before `drop_stale_scopes/1` drops it."
  @spec stale_scope_ms() :: pos_integer()
  def stale_scope_ms, do: @stale_scope_ms

  @doc """
  Drops every pipeline test run's scope (`Store.Scope`) made more than
  #{@stale_scope_ms} ms before `now_ms` (system time). Every scope that
  holds an entry or a counter has a stats row, so the stats table lists
  them all.
  """
  @spec drop_stale_scopes(integer()) :: :ok
  def drop_stale_scopes(now_ms) do
    Table.stats()
    |> :ets.select([{{{:"$1", :_}, :_, :_, :_, :_, :_, :_, :_}, [], [:"$1"]}])
    |> Enum.uniq()
    |> Enum.filter(fn tenant ->
      created = Scope.created_ms(tenant)
      is_integer(created) and now_ms - created > @stale_scope_ms
    end)
    |> Enum.each(fn scoped ->
      case Store.drop_tenant(scoped) do
        # A draft's sends leave theirs for the next one: nothing went wrong.
        :ok ->
          if not Scope.draft?(scoped) do
            Logger.warning(
              "Pipeline store: dropped #{scoped}, left behind by a pipeline test run"
            )
          end

        {:error, reason} ->
          Logger.error("Pipeline store: could not drop #{scoped}: #{inspect(reason)}")
      end
    end)
  end

  @doc """
  Runs `Store.drop_unowned/2` for every named store this node holds rows
  of. Alone, a node owns every key, so there is nothing to do and no
  store settings are read.
  """
  @spec drop_unowned() :: :ok
  def drop_unowned do
    if match?([_, _ | _], Ring.members()) do
      Table.stats()
      |> :ets.select([
        {{{:"$1", {:named, :"$2"}}, :_, :_, :_, :_, :_, :_, :_}, [], [{{:"$1", :"$2"}}]}
      ])
      |> Enum.reject(fn {tenant, _name} -> Scope.scoped?(tenant) end)
      |> Enum.each(fn {tenant, name} ->
        case Store.drop_unowned(tenant, {:named, name}) do
          {:ok, _count} ->
            :ok

          {:error, reason} ->
            Logger.error(
              "Pipeline store: could not drop the rows of #{name} (tenant #{tenant}) " <>
                "this node does not own: #{inspect(reason)}"
            )
        end
      end)
    end

    :ok
  end

  defp sweep_persistent(state) do
    config = Application.get_env(:alternera, __MODULE__, [])

    if Keyword.get(config, :sweep_persistent, true) and
         Licensing.feature_enabled?(:persistent_store) and
         not DatabaseHealth.offline?() do
      # An error is logged where it happens.
      Persistent.sweep_expired()
      sweep_orphans(state)
    else
      state
    end
  end

  # The rows of a deleted environment that its destroy missed (a request
  # that wrote after it), once at start and every #{60} minutes after: the
  # query reads the whole table.
  defp sweep_orphans(state) do
    now = System.monotonic_time(:millisecond)

    case Map.get(state, :orphans_swept_at) do
      at when is_integer(at) and now - at < @orphans_interval_ms ->
        state

      _never_or_due ->
        # An error is logged where it happens.
        Persistent.sweep_deleted_environments()
        Map.put(state, :orphans_swept_at, now)
    end
  end

  defp schedule, do: Process.send_after(self(), :sweep, @interval_ms)

  defp sweep do
    now_ms = System.monotonic_time(:millisecond)
    spec = [{{:"$1", :_, :_, :_, :"$2", :_}, [{:<, :"$2", now_ms}], [:"$1"]}]

    Table.entries()
    |> :ets.select(spec)
    |> Enum.group_by(fn {tenant, _ref, _key} -> tenant end)
    |> Enum.each(fn {tenant, keys} ->
      keys
      |> Enum.chunk_every(@batch)
      |> Enum.each(fn batch ->
        case Store.expire(tenant, batch, now_ms) do
          {:ok, _count} ->
            :ok

          {:error, reason} ->
            Logger.error("Pipeline store sweep of tenant #{tenant} failed: #{inspect(reason)}")
        end
      end)
    end)
  end

  defp wipe_spill_dirs do
    root = BodyStorage.storage_root()

    for dir <- Path.wildcard(Path.join([root, "tenants", "*", "cache"])) do
      case File.rm_rf(dir) do
        {:ok, _removed} ->
          :ok

        {:error, reason, file} ->
          Logger.error(
            "Pipeline store: could not remove the cached bodies at #{file}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end
end
