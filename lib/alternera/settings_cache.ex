defmodule Alternera.SettingsCache do
  @moduledoc """
  GenServer that caches proxy settings in memory to avoid database queries on every request.
  Now supports multi-tenancy by caching settings for all tenants.

  Uses ETS with :read_concurrency for fast concurrent reads from the hot path.
  GenServer is only used for write operations (refresh, update).

  ## Test Isolation

  For async tests, each test can start its own isolated SettingsCache instance:

      setup do
        {:ok, _pid} = SettingsCache.start_test_instance(self())
        :ok
      end

  This creates a private GenServer and ETS table for the test process.
  All SettingsCache calls from that process will use the isolated instance.
  """
  use GenServer
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.KeptReads
  alias Alternera.SandboxError
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache.Hooks

  defp refresh_interval, do: Defaults.settings_refresh_ms()

  # Default ETS table for concurrent settings lookups (hot path)
  @default_table :settings_cache_ets
  @default_server __MODULE__

  # Retry cadence after a failed settings load (DB outage) — much shorter
  # than the normal refresh interval so a recovered DB repopulates quickly.
  @retry_refresh_ms 5_000

  # Process dictionary keys for test isolation
  @pdict_server_key :settings_cache_server
  @pdict_table_key :settings_cache_table

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default_server)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Start an isolated SettingsCache instance for a test process.
  The instance is linked to the test process and will be cleaned up automatically.
  Sets up process dictionary so all calls from this process use the isolated instance.
  """
  def start_test_instance(test_pid, opts \\ []) when is_pid(test_pid) do
    # Neither the server nor its table is registered under a name: the pid and
    # the table reference ARE the identity. Both used to be atoms built from
    # `phash2({test_pid, monotonic_time})`, which minted two atoms per test and,
    # over a suite of thousands, collided often enough to fail a setup with
    # `{:error, {:already_started, _}}` against a still-live instance.
    #
    # The table is created here rather than in `init/1` so the test process can
    # record the reference before the server starts; it is owned by the test
    # process and dies with it, as the instance does.
    table = :ets.new(@default_table, [:set, :public, {:read_concurrency, true}])
    Process.put(@pdict_table_key, table)

    # Start the GenServer with custom names, skip initial DB load for tests.
    #
    # `:db_access` (opt-in, via the `@moduletag :settings_cache_db` that
    # DataCase/ConnCase read) hands the instance the `$callers` chain so its
    # own DB reads resolve a sandbox connection. Some cache updates — notably
    # the tenant's active certificate id — query inside this GenServer, and
    # `GenServer.start_link/3` does not propagate `$callers`, so without it
    # `get_active_certificate_id/1` comes back `:no_active_cert` for every
    # tenant.
    #
    # It is opt-in rather than the default because the cache also updates via
    # `GenServer.cast`: a casting instance can query the test's sandbox
    # connection *concurrently with the test itself*, or after the test's owner
    # has stopped. Enabling it for every async test made the suite hang
    # intermittently on DBConnection queue timeouts (~10x wall time, hundreds
    # of cascading failures) — the same cross-process sandbox contention as the
    # Ash `after_action` incident.
    start_opts = [
      table_name: table,
      skip_initial_load: true
    ]

    # Without `:db_access` this instance has no sandbox connection, so the
    # active-certificate query cannot succeed — it would raise a
    # DBConnection.OwnershipError on every `update_tenant` cast and log it as a
    # real failure. Skip the lookup instead of producing guaranteed noise; the
    # result (`:no_active_cert`) is the same either way.
    db_access? = Keyword.get(opts, :db_access, false)

    start_opts =
      if db_access? do
        Keyword.put(start_opts, :callers, [test_pid | Process.get(:"$callers", [])])
      else
        Keyword.put(start_opts, :certificate_lookup, false)
      end

    with {:ok, pid} <- GenServer.start_link(__MODULE__, start_opts) do
      Process.put(@pdict_server_key, pid)
      {:ok, pid}
    end
  end

  @doc """
  How this process reaches its cache server: the registered name of the
  application-wide singleton, or — inside a test that called
  `start_test_instance/2` — the pid of that test's own instance. Either is a
  valid `GenServer` destination.
  """
  def server_name, do: instance(@pdict_server_key, @default_server)

  @doc """
  The ETS table this process reads: the named application-wide table, or — in a
  test — the reference of that test's own unnamed table. Either is a valid
  first argument to the `:ets` functions; only `:ets.whereis/1` insists on a
  name, so guard any such call with `is_atom/1`.
  """
  def table_name, do: instance(@pdict_table_key, @default_table)

  if Application.compile_env(:alternera, :scoped_env_test_overrides, false) do
    # A process a test started (a LiveView, a Task, an editing session) has
    # the test in `$callers` but not its dictionary, so it would read the
    # application-wide cache, which an async test never writes. It takes the
    # instance of the nearest caller that has one, as `Alternera.ScopedEnv`
    # does for overrides. Not remembered: a pool or holder adopts the chain of
    # whichever test it is working for (`ScopedEnv.adopt_callers/1`), so the
    # answer can change. Only in the test build: elsewhere this is
    # `Process.get/2`.
    defp instance(key, default) do
      case Process.get(key) do
        nil -> Enum.find_value(Process.get(:"$callers", []), default, &caller_entry(&1, key))
        value -> value
      end
    end

    defp caller_entry(pid, key) do
      # The one key, not the whole dictionary (`ScopedEnv.caller_override/2`).
      case Process.info(pid, {:dictionary, key}) do
        {_, value} when value != :undefined -> value
        _ -> nil
      end
    end
  else
    defp instance(key, default), do: Process.get(key, default)
  end

  @doc """
  The process-dictionary entries that point a process at whichever instance the
  *calling* process is using, as `[{key, value}]`.

  A process started by a test (rather than by the test's `setup`) inherits
  nothing, so it would resolve `server_name/0` and `table_name/0` to the global
  singleton and read an empty cache. Handing it these entries points it at the
  test's isolated instance instead. Returns `[]` outside tests, where the
  defaults are already correct.

  See `Alternera.SSL.CertificateManager.start_test_instance/1` for a
  consumer.
  """
  def instance_pdict_entries do
    for key <- [@pdict_server_key, @pdict_table_key],
        value = instance(key, nil),
        do: {key, value}
  end

  @doc """
  Get cached settings for a specific tenant. Returns a map with settings or empty defaults if not loaded.
  Handles both binary and string UUID formats.
  Returns empty map for nil tenant_id.

  Uses ETS for fast concurrent reads - no GenServer serialization.
  """
  def get_settings(nil), do: %{}

  def get_settings(tenant_id) do
    table = table_name()

    if table_exists?(table) do
      normalized_id = normalize_tenant_id(tenant_id)

      case :ets.lookup(table, {:settings, normalized_id}) do
        [{_, settings}] -> settings
        [] -> %{}
      end
    else
      %{}
    end
  end

  @doc """
  One field of `tenant_id`'s settings, `default` when the tenant is not
  cached or its settings have no such key (`Map.get(get_settings(tenant_id),
  key, default)`, without copying the map).

  `get_settings/1` copies the tenant's whole settings map out of ETS, a few
  microseconds each time, and a proxied request read one field that way
  about thirty times. `put_settings/4` stores each field beside the map
  under `{:setting, tenant_id, key}` in the same insert, so this copies only
  the value.
  """
  @spec get_setting(binary() | nil, atom(), term()) :: term()
  def get_setting(nil, _key, default), do: default

  def get_setting(tenant_id, key, default) do
    table = table_name()

    if table_exists?(table) do
      :ets.lookup_element(table, {:setting, normalize_tenant_id(tenant_id), key}, 2, default)
    else
      default
    end
  end

  @doc """
  Whether `tenant_id` turned `body_matching_enabled` on, read without
  copying the tenant's settings map out of ETS: every proxied request asks
  (`Pipelines.BodyMatch.decide/4`). `put_settings/4` stores the answer
  beside the settings under `{:body_matching_enabled, tenant_id}` whenever
  it stores them, and the entry is deleted with them. `false` for a `nil`
  tenant or a miss.
  """
  @spec body_matching_enabled?(binary() | nil) :: boolean()
  def body_matching_enabled?(nil), do: false

  def body_matching_enabled?(tenant_id) do
    table = table_name()

    if table_exists?(table) do
      :ets.lookup_element(
        table,
        {:body_matching_enabled, normalize_tenant_id(tenant_id)},
        2,
        false
      )
    else
      false
    end
  end

  @doc """
  Check if the ETS table exists. Used for defensive checks during restarts.
  """
  def table_exists?(table \\ nil) do
    t = table || table_name()
    :ets.info(t, :size) != :undefined
  end

  @doc """
  Get only the ignored hosts list from cached settings for a specific tenant.
  Handles both binary and string UUID formats.
  Returns empty list for nil tenant_id.

  Uses ETS for fast concurrent reads - no GenServer serialization.
  """
  def get_ignored_hosts(nil), do: []

  def get_ignored_hosts(tenant_id), do: get_setting(tenant_id, :ignored_hosts, nil) || []

  @doc """
  Get the recording mode for a specific tenant from cached settings.
  Returns :record_all (default) or :record_selected.
  Handles both binary and string UUID formats.
  Returns :record_all for nil tenant_id.

  Uses ETS for fast concurrent reads - no GenServer serialization.
  """
  def get_recording_mode(nil), do: :record_all

  def get_recording_mode(tenant_id),
    do: get_setting(tenant_id, :recording_mode, nil) || :record_all

  @doc """
  Get the recorded hosts list from cached settings for a specific tenant.
  Only relevant when recording_mode is :record_selected.
  Handles both binary and string UUID formats.
  Returns empty list for nil tenant_id.

  Uses ETS for fast concurrent reads - no GenServer serialization.
  """
  def get_recorded_hosts(nil), do: []

  def get_recorded_hosts(tenant_id) do
    settings = get_settings(tenant_id)
    settings[:recorded_hosts] || []
  end

  @doc """
  Get the active certificate ID for a specific tenant from cached settings.
  Returns nil if no active certificate, or :no_active_cert as a sentinel value
  to avoid repeated database queries.
  Handles both binary and string UUID formats.

  Uses ETS for fast concurrent reads - no GenServer serialization.
  """
  def get_active_certificate_id(tenant_id) do
    normalized_id = normalize_tenant_id(tenant_id)
    settings = get_settings(normalized_id)
    Map.get(settings, :active_certificate_id)
  end

  # Helper function to normalize tenant_id to string format
  defp normalize_tenant_id(tenant_id) when is_binary(tenant_id) do
    case byte_size(tenant_id) do
      16 ->
        # It's a binary UUID, convert to string
        Ecto.UUID.cast!(tenant_id)

      _ ->
        # It's already a string UUID
        tenant_id
    end
  end

  defp normalize_tenant_id(tenant_id), do: tenant_id

  @doc """
  A tenant's conventions as `Pipelines.Conventions` cached them, compiled:
  `{:ok, rules}`, or `:miss` when they are not cached on this node.

  An entry of its own, `{:conventions, tenant_id}`, beside the settings: it
  is not built from the tenant's row, so `put_settings/4` leaves it alone.
  The full refresh (`populate_ets/2`) drops every tenant's, which is how a
  change made on another node reaches this one.
  """
  @spec get_conventions(String.t()) :: {:ok, list()} | :miss
  def get_conventions(tenant_id) do
    case :ets.lookup(table_name(), {:conventions, normalize_tenant_id(tenant_id)}) do
      [{_, rules}] -> {:ok, rules}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Caches a tenant's compiled conventions (`get_conventions/1`)."
  @spec put_conventions(String.t(), list()) :: :ok
  def put_conventions(tenant_id, rules) when is_list(rules) do
    :ets.insert(table_name(), {{:conventions, normalize_tenant_id(tenant_id)}, rules})
    :ok
  rescue
    ArgumentError ->
      Logger.warning("Settings cache table missing; conventions of #{tenant_id} not cached")
      :ok
  end

  @doc "Drops a tenant's cached conventions, so the next check reads them again."
  @spec drop_conventions(String.t()) :: :ok
  def drop_conventions(tenant_id) do
    :ets.delete(table_name(), {:conventions, normalize_tenant_id(tenant_id)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  A tenant's recipes that are not stale, as `Pipelines.Recipes` cached
  them: `{:ok, recipes}`, or `:miss` when they are not cached on this
  node. An entry of its own, `{:recipes, tenant_id}`, kept like the
  conventions' (`get_conventions/1`).
  """
  @spec get_recipes(String.t()) :: {:ok, list()} | :miss
  def get_recipes(tenant_id) do
    case :ets.lookup(table_name(), {:recipes, normalize_tenant_id(tenant_id)}) do
      [{_, recipes}] -> {:ok, recipes}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Caches a tenant's recipes (`get_recipes/1`)."
  @spec put_recipes(String.t(), list()) :: :ok
  def put_recipes(tenant_id, recipes) when is_list(recipes) do
    :ets.insert(table_name(), {{:recipes, normalize_tenant_id(tenant_id)}, recipes})
    :ok
  rescue
    ArgumentError ->
      Logger.warning("Settings cache table missing; recipes of #{tenant_id} not cached")
      :ok
  end

  @doc "Drops a tenant's cached recipes, so the next read loads them again."
  @spec drop_recipes(String.t()) :: :ok
  def drop_recipes(tenant_id) do
    :ets.delete(table_name(), {:recipes, normalize_tenant_id(tenant_id)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  A tenant's assistant context overrides by part and the items it turned
  off, as `Assistant.ContextOverrides` cached them (`%{overrides: _,
  disabled: _}`): `{:ok, map}`, or `:miss` when
  they are not cached on this node. An entry of its own,
  `{:context_overrides, tenant_id}`, kept like the recipes'.
  """
  @spec get_context_overrides(String.t()) :: {:ok, map()} | :miss
  def get_context_overrides(tenant_id) do
    case :ets.lookup(table_name(), {:context_overrides, normalize_tenant_id(tenant_id)}) do
      [{_, overrides}] -> {:ok, overrides}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc """
  The tenant's context-override generation: a counter every drop of its
  cached overrides raises. A reader takes it before reading the rows and
  hands it to `put_context_overrides/3`, which then caches nothing when a
  write dropped the entry in between.
  """
  @spec context_overrides_generation(String.t()) :: non_neg_integer()
  def context_overrides_generation(tenant_id) do
    case :ets.lookup(
           table_name(),
           {:context_overrides_generation, normalize_tenant_id(tenant_id)}
         ) do
      [{_, generation}] -> generation
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Caches a tenant's assistant context overrides (`get_context_overrides/1`)
  as read at `generation` (`context_overrides_generation/1`). When a drop
  raised the generation since, the rows read may be older than the write
  behind that drop, so the entry is removed again and the next read loads
  them afresh. The drop raises the counter before it deletes, so whichever
  of the two runs last, no stale map stays cached.
  """
  @spec put_context_overrides(String.t(), map(), non_neg_integer()) :: :ok
  def put_context_overrides(tenant_id, overrides, generation) when is_map(overrides) do
    key = {:context_overrides, normalize_tenant_id(tenant_id)}
    :ets.insert(table_name(), {key, overrides})

    if context_overrides_generation(tenant_id) != generation do
      :ets.delete(table_name(), key)
    end

    :ok
  rescue
    ArgumentError ->
      Logger.warning("Settings cache table missing; context overrides of #{tenant_id} not cached")
      :ok
  end

  @doc """
  Drops a tenant's cached context overrides, so the next read loads them
  again, and raises the tenant's generation first
  (`context_overrides_generation/1`).
  """
  @spec drop_context_overrides(String.t()) :: :ok
  def drop_context_overrides(tenant_id) do
    drop_context_overrides_entry(table_name(), normalize_tenant_id(tenant_id))
  rescue
    ArgumentError -> :ok
  end

  defp drop_context_overrides_entry(table, normalized_id) do
    generation = {:context_overrides_generation, normalized_id}
    :ets.update_counter(table, generation, 1, {generation, 0})
    :ets.delete(table, {:context_overrides, normalized_id})
    :ok
  end

  @doc """
  Refresh the cache from database. Called when settings are updated.
  """
  def refresh do
    GenServer.cast(server_name(), :refresh)
  end

  @doc """
  Synchronous `refresh/0`: blocks until the reload has been written to ETS.

  `refresh/0` is a cast, so a caller that must not race the reload cannot use
  it. `SSL.CertificateManager.deactivate_tenant_certificate/1` is the case
  this exists for: it refreshes settings and then drops the tenant's cached
  leaf-certificate paths, and if a CONNECT for an already-intercepted host
  arrives between the two it would re-cache a leaf signed by the CA that was
  just deactivated — permanently, since nothing re-checks the fast path.
  Refreshing synchronously first means such a lookup sees no active CA and
  falls back to passthrough instead.

  Returns `:ok` once applied, or `{:error, reason}` if the cache process did
  not answer within `timeout` (the cast-based `refresh/0` and the periodic
  reload still converge).
  """
  @spec refresh_sync(timeout()) :: :ok | {:error, term()}
  def refresh_sync(timeout \\ 15_000) do
    GenServer.call(server_name(), :refresh, timeout)
  catch
    :exit, reason ->
      Logger.error("Settings cache synchronous refresh failed: #{inspect(reason)}")
      {:error, reason}
  end

  @doc """
  Update settings for a specific tenant. Called when tenant settings are updated.
  Uses async cast for performance - callers don't need to wait for ETS update.
  """
  def update_tenant_settings(tenant_id, tenant) do
    GenServer.cast(server_name(), {:update_tenant, tenant_id, tenant})
  end

  @doc """
  Synchronous version of update_tenant_settings.
  Blocks until the ETS cache is updated. Use in tests where immediate consistency is needed.
  """
  def update_tenant_settings_sync(tenant_id, tenant) do
    GenServer.call(server_name(), {:update_tenant_sync, tenant_id, tenant})
  end

  @doc """
  Synchronous version of invalidate_tenant.
  Blocks until the ETS cache entry is deleted. Use in tests where immediate consistency is needed.
  """
  @spec invalidate_tenant_sync(String.t()) :: :ok
  def invalidate_tenant_sync(tenant_id) do
    GenServer.call(server_name(), {:invalidate_tenant_sync, tenant_id})
  end

  @doc """
  Reads every tenant's settings so that their rows are kept as they are now
  (`Alternera.KeptReads`), and leaves the cache alone. A failure is logged.
  """
  @spec keep_rows() :: :ok
  def keep_rows do
    _read = safe_load_tenant_settings(&read_and_keep/1, true)
    :ok
  end

  # Server Callbacks

  @doc """
  Creates the default settings ETS table, owned by the caller.

  Called from `Alternera.Application.start/2` (before the supervision
  tree) so the table — and the settings in it — survive restarts of this
  GenServer. Without this, a SettingsCache crash-restart under DB outage
  would leave the proxy with an EMPTY cache instead of stale-but-usable
  settings.
  """
  def init_cache do
    if :ets.whereis(@default_table) == :undefined do
      :ets.new(@default_table, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true}
      ])
    end

    :ok
  end

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table_name, @default_table)
    skip_initial_load = Keyword.get(opts, :skip_initial_load, false)
    # Always true outside tests; see start_test_instance/2.
    certificate_lookup = Keyword.get(opts, :certificate_lookup, true)
    # What loads every tenant's settings: the database, or in a test of the
    # cache's behaviour under a failed load, a function the test controls.
    loader = Keyword.get(opts, :loader, &load_tenant_settings/1)

    # Set by start_test_instance/1 only; see the note there.
    case Keyword.get(opts, :callers) do
      nil -> :ok
      callers -> Process.put(:"$callers", callers)
    end

    # In the application tree the default table already exists (created by
    # init_cache/0 from Application.start, so cached settings survive a
    # restart of this process). Create it here only for standalone starts.
    # A test instance is handed its table ready-made — a reference, not a
    # name, which is why this asks `is_atom/1` before `:ets.whereis/1`.
    if is_atom(table) and :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true}
      ])
    end

    # Load settings immediately on startup (unless skipped for tests).
    # A failed load (DB outage) must NOT crash this init: this process is a
    # rest_for_one dependency of the listener, and repeated init failures
    # walk the restart-intensity ladder up to full application exit
    # (observed 2026-07-08). Instead: keep serving whatever survived in the
    # ETS table and retry on a short timer.
    # A feature switched on another node applies here at once, not at the
    # next refresh (`handle_info/2`). A test's own instance hears nothing.
    if table == @default_table, do: Alternera.TenantFeatures.subscribe()

    tenant_count =
      if skip_initial_load do
        0
      else
        case safe_load_tenant_settings(loader, certificate_lookup) do
          {:ok, tenant_settings} ->
            populate_ets(table, tenant_settings)
            schedule_refresh()
            map_size(tenant_settings)

          :error ->
            Logger.error(
              "Settings cache initial load failed — serving " <>
                "#{:ets.info(table, :size)} surviving cached entries and retrying " <>
                "in #{@retry_refresh_ms}ms"
            )

            schedule_refresh(@retry_refresh_ms)
            0
        end
      end

    Logger.info(
      "Settings cache initialized with settings for #{tenant_count} tenants (using ETS table: #{table})"
    )

    # GenServer state tracks table name and tenant count
    {:ok,
     %{
       table: table,
       tenant_count: tenant_count,
       certificate_lookup: certificate_lookup,
       loader: loader
     }}
  end

  @impl true
  def handle_cast(:refresh, state) do
    {:noreply, reload_from_database(state)}
  end

  @impl true
  def handle_cast({:update_tenant, tenant_id, tenant}, %{table: table} = state) do
    # Update the specific tenant's settings in ETS
    # Normalize tenant_id to ensure consistent format with get_settings/1 lookups
    normalized_id = normalize_tenant_id(tenant_id)
    updated_settings = tenant_to_settings_map(tenant, state.certificate_lookup)
    put_settings(table, normalized_id, updated_settings, :update_tenant)

    Logger.debug(
      "Updated ETS cache for tenant #{normalized_id} with settings: #{inspect(updated_settings)}"
    )

    {:noreply, keep_rows_soon(state)}
  end

  @impl true
  def handle_call({:update_tenant_sync, tenant_id, tenant}, _from, %{table: table} = state) do
    # Synchronous update - same as cast but returns :ok when done
    # Normalize tenant_id to ensure consistent format with get_settings/1 lookups
    normalized_id = normalize_tenant_id(tenant_id)
    updated_settings = tenant_to_settings_map(tenant, state.certificate_lookup)
    put_settings(table, normalized_id, updated_settings, :update_tenant_sync)

    Logger.debug(
      "Updated ETS cache (sync) for tenant #{normalized_id} with settings: #{inspect(updated_settings)}"
    )

    {:reply, :ok, keep_rows_soon(state)}
  end

  @impl true
  def handle_call({:invalidate_tenant_sync, tenant_id}, _from, %{table: table} = state) do
    normalized_id = normalize_tenant_id(tenant_id)
    delete_settings(table, normalized_id)
    Logger.info("Invalidated settings cache (sync) for tenant #{normalized_id}")
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    {:reply, :ok, reload_from_database(state)}
  end

  @impl true
  def handle_info(:scheduled_refresh, %{table: table} = state) do
    case safe_load_tenant_settings(loader(state), state.certificate_lookup) do
      {:ok, tenant_settings} ->
        populate_ets(table, tenant_settings)
        schedule_refresh()
        {:noreply, %{state | tenant_count: map_size(tenant_settings)}}

      :error ->
        # Keep serving the current (stale) cache and retry sooner than the
        # normal refresh interval.
        schedule_refresh(@retry_refresh_ms)
        {:noreply, state}
    end
  end

  def handle_info(:keep_rows, state) do
    Task.Supervisor.start_child(Alternera.TaskSupervisor, &keep_rows/0)
    {:noreply, Map.delete(state, :keep_rows_timer)}
  end

  # The node that switched the feature has the new setting before it
  # announces it (`RefreshSettingsCache`), so only the others read the row.
  def handle_info({:tenant_features_changed, tenant_id, id, on?}, %{table: table} = state) do
    normalized_id = normalize_tenant_id(tenant_id)

    held =
      case :ets.lookup(table, {:settings, normalized_id}) do
        [{_key, %{features_off: off}}] -> Atom.to_string(id) not in off
        _unknown -> nil
      end

    if held != on?, do: reload_tenant(tenant_id, normalized_id, state)
    {:noreply, state}
  end

  defp reload_tenant(tenant_id, normalized_id, %{table: table} = state) do
    case Ash.get(Tenant, tenant_id, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} ->
        settings = tenant_to_settings_map(tenant, state.certificate_lookup)
        put_settings(table, normalized_id, settings, :features_changed)

      {:error, reason} ->
        Logger.error(
          "Settings of tenant #{normalized_id} could not be read after a feature switch, " <>
            "kept until the next refresh: #{inspect(reason)}"
        )
    end
  end

  # Routing-critical settings the proxy reads per request. A cache write that
  # flips one of these is either a legitimate operator change or a stale
  # writer reverting a fresh write (the bug class behind the h1-vs-bridge
  # system-test 502 flake) — log the transition with its source operation so
  # the writer is attributable from the logs either way.
  @transition_logged_keys [:outbound_protocol_preference, :inbound_protocol_preference]

  # What an upstream connection is verified against when it is dialled. A
  # pooled connection outlives a change of these, so a change retires the
  # tenant's pools (`Hooks.retire_upstream_pools/1`). Every write of a tenant's
  # settings comes through `put_settings/4`: the save on this node, and the
  # periodic reload that brings in a save made on another node.
  @upstream_trust_keys [
    :ssl_verification_mode,
    :ssl_skip_verification_hostnames,
    :key_exchange_upstream,
    :key_exchange_upstream_report_only,
    :minimum_tls_version,
    :key_exchange_exceptions
  ]

  defp put_settings(table, normalized_id, new_settings, op) do
    old_settings =
      case :ets.lookup(table, {:settings, normalized_id}) do
        [{_, old_settings}] -> old_settings
        [] -> nil
      end

    if old_settings do
      Enum.each(@transition_logged_keys, fn key ->
        old = Map.get(old_settings, key)
        new = Map.get(new_settings, key)

        if old != new do
          Logger.info(
            "SettingsCache #{op}: tenant #{normalized_id} #{key} " <>
              "#{inspect(old)} -> #{inspect(new)}"
          )
        end
      end)

      if Enum.any?(
           @upstream_trust_keys,
           &(Map.get(old_settings, &1) != Map.get(new_settings, &1))
         ) do
        retire_upstream_pools(normalized_id, op)
      end
    end

    # One insert, so a reader never sees a field disagree with the map.
    :ets.insert(table, [
      {{:settings, normalized_id}, new_settings},
      {{:body_matching_enabled, normalized_id},
       Map.get(new_settings, :body_matching_enabled, false) == true}
      | for({key, value} <- new_settings, do: {{:setting, normalized_id, key}, value})
    ])

    # A field the new settings no longer have reads as absent again.
    if old_settings do
      for key <- Map.keys(old_settings),
          not Map.has_key?(new_settings, key),
          do: :ets.delete(table, {:setting, normalized_id, key})
    end

    :ok
  end

  # Every entry `put_settings/4` writes for a tenant. The per-key entries are
  # deleted by the keys of the tenant's map, which `put_settings/4` keeps in
  # step with them, not by a `match_delete` on `{:setting, id, :_}`: that
  # scans the whole table, and `populate_ets/2` calls this once per tenant
  # gone from the database. Thousands of them (a test suite's rolled-back
  # tenants, a bulk deletion) made one refresh quadratic: 3,000 took 20 s,
  # past `refresh_sync/1`'s call timeout, while every other caller of this
  # process waited behind it.
  defp delete_settings(table, normalized_id) do
    case :ets.lookup(table, {:settings, normalized_id}) do
      [{_, settings}] ->
        Enum.each(Map.keys(settings), &:ets.delete(table, {:setting, normalized_id, &1}))

      [] ->
        :ok
    end

    :ets.delete(table, {:settings, normalized_id})
    :ets.delete(table, {:body_matching_enabled, normalized_id})
    :ets.delete(table, {:conventions, normalized_id})
    :ets.delete(table, {:recipes, normalized_id})
    drop_context_overrides_entry(table, normalized_id)
  end

  # Best-effort: the settings are cached whatever happens here. A pool
  # manager that does not answer within the call's timeout is logged.
  defp retire_upstream_pools(tenant_id, op) do
    {:ok, _status} = Hooks.retire_upstream_pools(tenant_id)

    Logger.info(
      "SettingsCache #{op}: tenant #{tenant_id} upstream verification changed, pools retired"
    )
  catch
    :exit, reason ->
      Logger.warning(
        "SettingsCache #{op}: could not retire the pools of tenant #{tenant_id} after an " <>
          "upstream verification change: #{inspect(reason)}"
      )
  end

  # Populate ETS table with tenant settings
  # Uses atomic insert-or-update to avoid race conditions
  # (delete_all_objects would create a window where ETS is empty)
  defp populate_ets(table, tenant_settings) do
    # Get current tenant IDs in ETS before update
    current_keys =
      :ets.match(table, {{:settings, :"$1"}, :_})
      |> List.flatten()
      |> MapSet.new()

    # Insert/update all tenants from database
    new_keys =
      Enum.reduce(tenant_settings, MapSet.new(), fn {tenant_id, settings}, acc ->
        put_settings(table, tenant_id, settings, :full_refresh)
        MapSet.put(acc, tenant_id)
      end)

    # Remove tenants that no longer exist in database
    # (This happens AFTER inserts, so there's no empty window)
    stale_keys = MapSet.difference(current_keys, new_keys)

    # A tenant that is gone needs no override generation either: no reader
    # of its rows is left to compare against it.
    Enum.each(stale_keys, fn tenant_id ->
      delete_settings(table, tenant_id)
      :ets.delete(table, {:context_overrides_generation, tenant_id})
    end)

    # Each tenant's conventions, recipes and context overrides are read
    # again at their next use, so a change another node wrote is seen here
    # within one refresh. The overrides are dropped through their
    # generation (`put_context_overrides/3`), so a read that began before
    # this refresh cannot cache rows older than another node's write.
    :ets.match_delete(table, {{:conventions, :_}, :_})
    :ets.match_delete(table, {{:recipes, :_}, :_})
    Enum.each(new_keys, &drop_context_overrides_entry(table, &1))
  end

  # Private Functions

  # A save puts the tenant in the cache as the saver has it, and the rows are
  # kept for a start without the database by reading them. A second later the save
  # has been committed, and several have become one read.
  defp keep_rows_soon(%{table: @default_table} = state) do
    if KeptReads.keeping?() and not Map.has_key?(state, :keep_rows_timer),
      do: Map.put(state, :keep_rows_timer, Process.send_after(self(), :keep_rows, 1_000)),
      else: state
  end

  defp keep_rows_soon(state), do: state

  # `{:ok, settings_by_tenant}`, or `{:error, reason}` when the read failed.
  # A failed read is NOT an empty tenant list: `populate_ets/2` deletes
  # every cached tenant the list does not name, so returning `%{}` here
  # emptied the whole cache at the first refresh of a database outage
  # (found 2026-11-02), and every reader fell back to its default.
  defp load_tenant_settings(certificate_lookup) do
    with {:ok, settings} <- read_and_keep(certificate_lookup) do
      Logger.info("Loaded settings for #{map_size(settings)} tenants")
      {:ok, settings}
    end
  end

  defp read_and_keep(certificate_lookup),
    do: KeptReads.read({:tenant_settings}, fn -> read_tenant_settings(certificate_lookup) end)

  defp read_tenant_settings(certificate_lookup) do
    query = Tenant

    case Ash.read(query, actor: Alternera.SystemActor.new()) do
      {:ok, tenants} ->
        result =
          Map.new(tenants, fn tenant ->
            settings = tenant_to_settings_map(tenant, certificate_lookup)
            Logger.debug("Loading settings for tenant #{tenant.id}: #{inspect(settings)}")
            {tenant.id, settings}
          end)

        {:ok, result}

      {:error, reason} ->
        Logger.error("Failed to load tenant settings: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp tenant_to_settings_map(tenant, certificate_lookup) do
    active_certificate_id =
      if certificate_lookup do
        get_active_certificate_id_for_tenant(tenant.id)
      else
        :no_active_cert
      end

    base_settings(tenant)
    |> Map.merge(masking_settings(tenant))
    |> Map.merge(redaction_settings(tenant))
    |> Map.merge(protocol_settings(tenant, active_certificate_id))
    |> Map.merge(rate_limit_settings(tenant))
    |> Map.merge(rate_limit_persist_settings(tenant))
    |> Map.merge(monitor_settings(tenant))
    |> Map.merge(store_settings(tenant))
    |> Map.merge(pool_tuning_settings(tenant))
    |> Map.merge(storage_tuning_settings(tenant))
    |> Map.merge(testing_settings(tenant))
    |> Map.put(:auto_pause_on_expand, false)
    |> Map.put(:timezone, "UTC")
  end

  defp base_settings(tenant) do
    %{
      # Read by `ConnectionTracker.close_disabled_tenants/0`, which is how a
      # node that did not take the disabling write closes the tenant's
      # established connections.
      disabled: tenant.disabled == true,
      # `Alternera.TenantFeatures.off?/2`, asked per request.
      features_off: tenant.features_off,
      ignored_hosts: tenant.ignored_hosts || [],
      recording_mode: tenant.recording_mode || :record_all,
      recorded_hosts: tenant.recorded_hosts || [],
      save_large_payload_to_file_domains: tenant.save_large_payload_to_file_domains || [],
      websocket_close_on_recording_stop: tenant.websocket_close_on_recording_stop == true,
      pipeline_calls_send_traceparent: tenant.pipeline_calls_send_traceparent == true,
      correlation_header: tenant.correlation_header,
      # Read at the recording buffers' watermark while the database is
      # away (`Proxy.RecordingWatermark`, `Proxy.RecordingOutage`).
      database_outage_policy: tenant.database_outage_policy || :hold,
      spool_full_policy: tenant.spool_full_policy || :hold,
      enable_response_decompression: tenant.enable_response_decompression != false
    }
  end

  defp masking_settings(tenant) do
    %{
      mask_headers: tenant.mask_headers || [],
      mask_query_params: tenant.mask_query_params || [],
      mask_body_patterns: tenant.mask_body_patterns || [],
      allow_filter_on_masked_data: tenant.allow_filter_on_masked_data || false,
      assistant_data_access: tenant.assistant_data_access || :config_only,
      # Derived: the union of both mask lists, downcased once at cache-build
      # time. `DataMasker.sensitive_key?/2` checks membership per rendered
      # key, so it must not pay a list rebuild per call.
      configured_mask_keys:
        MapSet.new(
          (tenant.mask_headers || []) ++ (tenant.mask_query_params || []),
          &String.downcase/1
        )
    }
  end

  defp redaction_settings(tenant) do
    %{
      redaction_enabled: tenant.redaction_enabled || false,
      redact_headers: tenant.redact_headers || [],
      redact_query_params: tenant.redact_query_params || [],
      redact_body_patterns: tenant.redact_body_patterns || []
    }
  end

  @default_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @default_outbound_protocols [:http1, :https1, :h2c, :h2]

  defp protocol_settings(tenant, active_certificate_id) do
    allowed_inbound = tenant.allowed_inbound_protocols || @default_inbound_protocols
    allowed_outbound = tenant.allowed_outbound_protocols || @default_outbound_protocols

    Map.merge(
      protocol_control_settings(tenant, allowed_inbound, allowed_outbound),
      ssl_and_retry_settings(tenant, active_certificate_id)
    )
  end

  defp protocol_control_settings(tenant, allowed_inbound, allowed_outbound) do
    %{
      # Normalize :auto → :http1/:http1_only for backwards compatibility with existing DB records
      outbound_protocol_preference: normalize_outbound_pref(tenant.outbound_protocol_preference),
      inbound_protocol_preference: normalize_inbound_pref(tenant.inbound_protocol_preference),
      websocket_enabled: tenant.websocket_enabled || false,
      allowed_inbound_protocols: allowed_inbound,
      allowed_outbound_protocols: allowed_outbound,
      protocol_bridging: tenant.protocol_bridging || :any,
      allowed_protocol_bridges: tenant.allowed_protocol_bridges || [],
      allowed_inbound_protocols_set: MapSet.new(allowed_inbound),
      allowed_outbound_protocols_set: MapSet.new(allowed_outbound),
      # T109: Bridge operator controls (FR-013). Nil from DB → :auto/:error default.
      streaming_bridge_h2_to_h1: tenant.streaming_bridge_h2_to_h1 || :auto,
      streaming_bridge_h1_to_h2: tenant.streaming_bridge_h1_to_h2 || :auto,
      bridge_refusal_action: tenant.bridge_refusal_action || :error,
      # Spec 065: what the answer to an unanswered pipeline failure tells
      # the client (`Pipelines.ErrorAnswer`).
      pipeline_error_detail: tenant.pipeline_error_detail || :none
    }
    |> Map.merge(reverse_proxy_settings(tenant))
    |> Map.merge(body_settings(tenant))
  end

  # Spec 023-streaming-proxy: the inspection cap, the explicit body-matching
  # switch and its cap, and the body-transformations switch; spec 046: the
  # threshold above which a held body is spooled.
  defp body_settings(tenant) do
    %{
      body_inspect_max_bytes: tenant.body_inspect_max_bytes || 1_048_576,
      body_matching_enabled: tenant.body_matching_enabled || false,
      body_transformations_enabled: tenant.body_transformations_enabled || false,
      body_match_max_bytes: tenant.body_match_max_bytes || 65_536,
      spool_threshold_bytes: tenant.spool_threshold_bytes || Defaults.spool_threshold_bytes(),
      script_cache_max_entries:
        tenant.script_cache_max_entries || Defaults.script_cache_max_entries()
    }
  end

  # Feature 026: reverse-proxy gating layer 3 (tenant enable switch) +
  # per-tenant site cap. Read by Proxy.SiteCache off
  # ctx.tenant_settings (or a direct SettingsCache.get_settings/1 lookup) —
  # operator-set only.
  defp reverse_proxy_settings(tenant) do
    %{
      reverse_proxy_enabled: tenant.reverse_proxy_enabled || false,
      max_reverse_sites: tenant.max_reverse_sites || 10
    }
  end

  defp normalize_outbound_pref(:auto), do: :http1
  defp normalize_outbound_pref(:prefer_http2), do: :http2
  defp normalize_outbound_pref(nil), do: :http1
  defp normalize_outbound_pref(pref), do: pref

  defp normalize_inbound_pref(:auto), do: :http1
  defp normalize_inbound_pref(:http1_only), do: :http1
  defp normalize_inbound_pref(:prefer_http2), do: :http2
  defp normalize_inbound_pref(nil), do: :http1
  defp normalize_inbound_pref(pref), do: pref

  defp ssl_and_retry_settings(tenant, active_certificate_id) do
    %{
      retry_policy: tenant.retry_policy || :safe,
      active_certificate_id: active_certificate_id,
      ssl_verification_mode: tenant.ssl_verification_mode || :verify_peer,
      ssl_skip_verification_hostnames: tenant.ssl_skip_verification_hostnames || [],
      key_exchange_upstream: tenant.key_exchange_upstream || :prefer,
      key_exchange_upstream_report_only: tenant.key_exchange_upstream_report_only != false,
      key_exchange_client: tenant.key_exchange_client || :prefer,
      key_exchange_client_report_only: tenant.key_exchange_client_report_only != false,
      minimum_tls_version: tenant.minimum_tls_version || :tls12,
      key_exchange_exceptions: tenant.key_exchange_exceptions || []
    }
  end

  defp rate_limit_settings(tenant) do
    %{
      rate_limit_enabled: tenant.rate_limit_enabled || false,
      rate_limit_http_per_second: tenant.rate_limit_http_per_second,
      rate_limit_http_per_minute: tenant.rate_limit_http_per_minute,
      rate_limit_http_per_hour: tenant.rate_limit_http_per_hour,
      rate_limit_http_per_day: tenant.rate_limit_http_per_day,
      rate_limit_http_per_week: tenant.rate_limit_http_per_week,
      rate_limit_http_per_month: tenant.rate_limit_http_per_month,
      rate_limit_websocket_per_second: tenant.rate_limit_websocket_per_second,
      rate_limit_websocket_per_minute: tenant.rate_limit_websocket_per_minute,
      rate_limit_websocket_per_hour: tenant.rate_limit_websocket_per_hour,
      rate_limit_websocket_per_day: tenant.rate_limit_websocket_per_day,
      rate_limit_websocket_per_week: tenant.rate_limit_websocket_per_week,
      rate_limit_websocket_per_month: tenant.rate_limit_websocket_per_month
    }
  end

  defp rate_limit_persist_settings(tenant) do
    %{
      rate_limit_persist_second: tenant.rate_limit_persist_second || false,
      rate_limit_persist_minute: tenant.rate_limit_persist_minute || false,
      rate_limit_persist_hour: tenant.rate_limit_persist_hour || true,
      rate_limit_persist_day: tenant.rate_limit_persist_day || true,
      rate_limit_persist_week: tenant.rate_limit_persist_week || true,
      rate_limit_persist_month: tenant.rate_limit_persist_month || true
    }
  end

  defp monitor_settings(tenant) do
    %{
      monitor_max_scan_rows: tenant.monitor_max_scan_rows,
      search_sort_row_threshold: tenant.search_sort_row_threshold
    }
  end

  defp store_settings(tenant) do
    %{
      store_default_ttl_seconds: tenant.store_default_ttl_seconds,
      store_max_entries: tenant.store_max_entries,
      store_max_value_bytes: tenant.store_max_value_bytes,
      store_tenant_max_bytes: tenant.store_tenant_max_bytes,
      store_tenant_max_entries: tenant.store_tenant_max_entries,
      cache_max_body_bytes: tenant.cache_max_body_bytes,
      cache_spill_threshold_bytes: tenant.cache_spill_threshold_bytes,
      cache_wait_ms: tenant.cache_wait_ms,
      max_async_runs: tenant.max_async_runs
    }
  end

  defp pool_tuning_settings(tenant) do
    # Pool tuning settings - nil values mean "use global default"
    %{
      http1_pool_timeout_ms: tenant.http1_pool_timeout_ms,
      http1_idle_timeout_ms: tenant.http1_idle_timeout_ms,
      # H2 holder selection: connection cap per upstream key, the busy
      # threshold, and the H1 fallback at the cap
      http2_max_connections_per_host: tenant.http2_max_connections_per_host,
      http2_busy_threshold: tenant.http2_busy_threshold,
      http2_fallback_to_http1: tenant.http2_fallback_to_http1,
      # Idle close of an upstream H2 connection with no open stream
      http2_idle_timeout_ms: tenant.http2_idle_timeout_ms,
      read_timeout_ms: tenant.read_timeout_ms,
      # Inbound request-body rate floor (bytes/sec) - nil means global default, 0 disables
      inbound_body_min_rate_bytes_per_sec: tenant.inbound_body_min_rate_bytes_per_sec,
      # Connection quota - nil or 0 means unlimited
      max_concurrent_connections: tenant.max_concurrent_connections,
      # Inbound HTTP/2 max concurrent streams per connection - nil means use global default
      inbound_http2_max_concurrent_streams: tenant.inbound_http2_max_concurrent_streams,
      # Streaming H1 NimblePool worker count per (host, port, scheme) - nil means use global default of 16
      streaming_h1_pool_size: tenant.streaming_h1_pool_size,
      # Compiled pipeline/mock/spy versions kept per kind (0 = all); read by the
      # version dropdowns on every compilation-status refresh.
      compiled_versions_to_keep: tenant.compiled_versions_to_keep,
      # Read per request by `Pipelines.Releases.control?/1`
      release_control: tenant.release_control,
      # Upstream connect (TCP/TLS/H2 handshake) timeout - nil means use global default of 10s
      upstream_connect_timeout_ms: tenant.upstream_connect_timeout_ms
    }
  end

  # Recording size limits (`Settings.get_storage_setting/2`) - nil means use
  # the global default, 0 means no limit
  defp storage_tuning_settings(tenant) do
    %{
      body_max_size_bytes: tenant.body_max_size_bytes,
      websocket_max_body_size_bytes: tenant.websocket_max_body_size_bytes,
      # What the tenant may store (`StorageLimits.max_bytes/2`)
      recorded_files_max_bytes: tenant.recorded_files_max_bytes,
      documents_max_bytes: tenant.documents_max_bytes,
      simulation_copies_max_bytes: tenant.simulation_copies_max_bytes
    }
  end

  defp testing_settings(tenant) do
    %{
      strip_mock_response_headers: tenant.strip_mock_response_headers || [],
      default_test_organize_by: tenant.default_test_organize_by || [],
      default_pipeline_organize_by: tenant.default_pipeline_organize_by || [],
      default_search_organize_by: tenant.default_search_organize_by || [],
      auto_mock_create_enabled: tenant.auto_mock_create_enabled == true,
      auto_mock_update_enabled: tenant.auto_mock_update_enabled == true,
      auto_mock_delete_enabled: tenant.auto_mock_delete_enabled == true,
      mock_staleness_enabled: tenant.mock_staleness_enabled != false,
      pipeline_test_staleness_enabled: tenant.pipeline_test_staleness_enabled != false,
      # Read on the assertion hot path, so it rides the ETS cache rather than
      # costing a tenant load per evaluated request.
      assertion_ignored_field_patterns: tenant.assertion_ignored_field_patterns || []
    }
  end

  defp schedule_refresh(interval \\ nil) do
    Process.send_after(self(), :scheduled_refresh, interval || refresh_interval())
  end

  # Reload every tenant's settings into ETS. Shared by the cast and the call
  # (`refresh_sync/0`); a failed load keeps the current cache, which the
  # periodic reload retries.
  defp reload_from_database(%{table: table} = state) do
    case safe_load_tenant_settings(loader(state), state.certificate_lookup) do
      {:ok, tenant_settings} ->
        populate_ets(table, tenant_settings)

        Logger.info(
          "Settings cache refreshed with settings for #{map_size(tenant_settings)} tenants"
        )

        %{state | tenant_count: map_size(tenant_settings)}

      :error ->
        state
    end
  end

  # A DB outage during load must degrade (stale cache + retry), not crash
  # this process — it is a rest_for_one dependency of the listener.
  # `Map.get`: a state that predates `loader` (a code reload under a
  # running node) loads from the database as before.
  defp loader(state), do: Map.get(state, :loader, &load_tenant_settings/1)

  defp safe_load_tenant_settings(loader, certificate_lookup) do
    case loader.(certificate_lookup) do
      {:ok, tenant_settings} -> {:ok, tenant_settings}
      {:error, _reason} -> :error
    end
  rescue
    error ->
      Logger.error("Settings cache load failed (keeping current cache): #{inspect(error)}")
      :error
  catch
    :exit, reason ->
      Logger.error("Settings cache load exited (keeping current cache): #{inspect(reason)}")
      :error
  end

  # Helper function to get active certificate ID from database for a specific tenant
  defp get_active_certificate_id_for_tenant(tenant_id) do
    case Hooks.active_certificate(tenant_id) do
      {:ok, tenant_cert} when not is_nil(tenant_cert) ->
        tenant_cert.id

      {:ok, nil} ->
        # Genuinely no active certificate for this tenant.
        :no_active_cert

      {:error, error} ->
        # Never swallow silently — a real error here means the tenant is wrongly
        # served the system CA (this masked the TenantRequired bug above).
        #
        # The one exception is a test-sandbox ownership failure: this GenServer
        # is reached by `cast` from processes that carry no sandbox connection
        # (a LiveView under test, a spawned compiler), so the read is refused
        # for reasons that have nothing to do with certificates. Reporting it
        # at :error buried the log in a failure no deployment can have.
        if SandboxError.ownership?(error) do
          Logger.debug(
            "Skipping active-certificate lookup for tenant #{inspect(tenant_id)}: " <>
              "no sandbox connection in this process (test artifact)"
          )
        else
          Logger.error(
            "Failed to resolve active certificate for tenant #{inspect(tenant_id)}: #{inspect(error)}"
          )
        end

        :no_active_cert
    end
  end
end
