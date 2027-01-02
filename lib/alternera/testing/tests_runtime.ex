defmodule Alternera.Testing.TestsRuntime do
  @moduledoc """
  Manages runtime loading and hot-code reloading of compiled test modules.

  This module handles:
  - Loading compiled BEAM bytecode into the runtime
  - Hot-code reloading for zero-downtime updates
  - Version management and fallback to interpreted tests
  - Multi-tenant module isolation
  - Separate tracking of mock and spy modules
  - Checking compiled_enabled toggle before using compiled modules

  ## Module Lifecycle

  1. Check if compiled tests are enabled for tenant
  2. Load bytecode using `:code.load_binary/3`
  3. Optionally purge old versions with `:code.purge/1`
  4. Track loaded modules for cleanup
  5. Handle graceful fallback to interpreted execution

  ## Threading and Safety

  The runtime operations are designed to be thread-safe and support
  concurrent access from multiple proxy worker processes.
  """

  use GenServer
  require Logger

  alias Alternera.HttpUtils
  alias Alternera.KeptReads
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Matching
  alias Alternera.Testing.ConditionEvaluator
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsCompiler
  alias Alternera.Testing.TestsStorage

  # Client API

  @doc """
  Starts the runtime manager.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Loads a compiled module for a tenant version and test type.

  ## Options
  - `:force` - Force loading even if module already loaded (default: false)

  ## Returns
  - `:ok` - Module loaded successfully
  - `{:error, reason}` - Loading failed
  """
  @spec load_module(binary(), atom(), integer(), keyword()) :: :ok | {:error, term()}
  def load_module(tenant_id, test_type, version, opts \\ []) do
    GenServer.call(__MODULE__, {:load_module, tenant_id, test_type, version, opts}, 30_000)
  end

  @doc """
  Unloads compiled modules for a tenant (all types).

  This purges the modules from memory.
  """
  @spec unload_module(binary()) :: :ok
  def unload_module(tenant_id) do
    GenServer.call(__MODULE__, {:unload_module, tenant_id})
  end

  @doc """
  Unloads a specific compiled module for a tenant and test type.
  """
  @spec unload_module(binary(), atom()) :: :ok
  def unload_module(tenant_id, test_type) do
    GenServer.call(__MODULE__, {:unload_module, tenant_id, test_type})
  end

  @doc """
  Gets the current active module for a tenant and test type.

  Returns the module name if loaded, or nil if using interpreted tests.
  """
  @spec get_active_module(binary(), atom()) :: atom() | nil
  def get_active_module(tenant_id, test_type) do
    GenServer.call(__MODULE__, {:get_active_module, tenant_id, test_type})
  end

  @doc """
  Gets a module for a specific version (not necessarily the active one).

  Looks up loaded_modules first, then tries on-demand loading from DB.
  Returns the module name if found/loaded, or nil.
  """
  @spec get_module_for_version(binary(), atom(), integer()) :: atom() | nil
  def get_module_for_version(tenant_id, test_type, version) do
    case lookup_module({:loaded, tenant_id, test_type, version}) do
      nil ->
        GenServer.call(
          __MODULE__,
          {:get_module_for_version, tenant_id, test_type, version},
          30_000
        )

      module_name ->
        module_name
    end
  end

  # THE request-path resolver.
  #
  # The STORED active version is authoritative, never the in-memory map:
  #
  #   * compiled modules live only in memory, so after a restart the map is
  #     empty and the tenant silently dropped to interpreted matching;
  #   * conversely the map outlives a change — switching to "None
  #     (interpreted)" or to a different version left the previously loaded
  #     module in place, so traffic kept being served by it.
  #
  # The version read is ETS-cached (and invalidated on activation), so the
  # warm path is a cache hit plus a map hit in the runtime.
  defp active_module(tenant_id, test_type) do
    case TestsStorage.get_active_version_by_type(tenant_id, test_type) do
      {:ok, version} when is_integer(version) ->
        case ensure_active_module(tenant_id, test_type, version) do
          nil -> nil
          module_name -> {module_name, version}
        end

      # No active version => the tenant chose interpreted; ignore anything
      # still loaded in memory.
      _ ->
        nil
    end
  end

  @doc """
  Keeps what the tenant's compiled tests need for a start without the database:
  the code of the active ones and of those a client is set to, and which tests
  are on. The last is read each time, since switching a test on or off compiles
  nothing.
  """
  @spec warm(String.t()) :: :ok
  def warm(tenant_id) do
    active =
      for type <- [:mock, :spy],
          {:ok, version} when is_integer(version) <-
            [TestsStorage.get_active_version_by_type(tenant_id, type)],
          do: [type, version]

    chosen = for {type, version} <- SignInCopy.test_versions(tenant_id), do: [type, version]
    used = Enum.uniq(active ++ chosen)
    if used != [], do: read_enabled(tenant_id)

    for [type, version] <- used do
      KeptReads.have({:compiled_tests, tenant_id, type, version}, fn ->
        TestsStorage.get_bytecode_by_type(tenant_id, version, type)
      end)
    end

    KeptReads.retain(:compiled_tests, tenant_id, used)
  end

  @doc """
  Returns the active compiled module for a tenant/test type, loading it from
  stored bytecode if it is not in memory yet. Returns nil when there is no
  usable module.

  A failed load is remembered so a broken or missing version cannot turn
  every request into a database read; the memo is cleared whenever that
  tenant/type is (re)loaded or activated.
  """
  @spec ensure_active_module(binary(), atom(), integer()) :: atom() | nil
  def ensure_active_module(tenant_id, test_type, version) do
    expected = TestsCompiler.module_name_for_tenant(tenant_id, version, test_type)

    case lookup_module({:active, tenant_id, test_type}) do
      ^expected -> expected
      _other -> GenServer.call(__MODULE__, {:ensure_active_module, tenant_id, test_type, version})
    end
  catch
    :exit, reason ->
      Logger.warning("[TestsRuntime] ensure_active_module failed: #{inspect(reason)}")
      nil
  end

  @doc """
  Executes a compiled mock match for a tenant.

  Falls back to interpreted execution if no compiled module is available
  or if compiled tests are disabled.

  ## Parameters
  - `tenant_id` - Tenant UUID
  - `request` - Request map with method, path, host, headers, etc.
  - `version_override` - nil (tenant default), 0 (force interpreted), or N (specific version)

  ## Returns
  - `{:ok, test, match_info}` - Mock matched
  - `{:error, :no_match}` - No mock matched
  - `{:error, :no_host_tests}` - The mock module has no test for the request's host
  - `{:fallback, :interpreted}` - Should use interpreted matching
  """
  @spec execute_mock_match(binary(), map(), integer() | nil) ::
          {:ok, map(), map()}
          | {:error, :no_match | :no_host_tests}
          | {:fallback, :interpreted}
  def execute_mock_match(tenant_id, request, version_override \\ nil) do
    case version_override do
      0 ->
        # User explicitly wants interpreted
        {:fallback, :interpreted}

      version when is_integer(version) ->
        # User wants a specific compiled version
        case get_module_for_version(tenant_id, :mock, version) do
          nil -> {:fallback, :interpreted}
          module_name -> execute_compiled_match(tenant_id, module_name, :mock, request, version)
        end

      nil ->
        # No override — use tenant default (current behavior)
        case TestsStorage.compiled_enabled?(tenant_id) do
          {:ok, true} ->
            case active_module(tenant_id, :mock) do
              nil ->
                {:fallback, :interpreted}

              {module_name, version} ->
                execute_compiled_match(tenant_id, module_name, :mock, request, version)
            end

          _ ->
            {:fallback, :interpreted}
        end
    end
  end

  @doc """
  Executes a compiled spy match for a tenant.

  ## Returns
  - `{:ok, test, match_info}` - Spy matched
  - `{:error, :no_match}` - No spy matched
  - `{:error, :no_host_tests}` - The spy module has no test for the request's host
  - `{:fallback, :interpreted}` - Should use interpreted matching
  """
  @spec execute_spy_match(binary(), map(), integer() | nil) ::
          {:ok, map(), map()}
          | {:error, :no_match | :no_host_tests}
          | {:fallback, :interpreted}
  def execute_spy_match(tenant_id, request, version_override \\ nil) do
    case version_override do
      0 ->
        {:fallback, :interpreted}

      version when is_integer(version) ->
        case get_module_for_version(tenant_id, :spy, version) do
          nil -> {:fallback, :interpreted}
          module_name -> execute_compiled_match(tenant_id, module_name, :spy, request, version)
        end

      nil ->
        case TestsStorage.compiled_enabled?(tenant_id) do
          {:ok, true} ->
            case active_module(tenant_id, :spy) do
              nil ->
                {:fallback, :interpreted}

              {module_name, version} ->
                execute_compiled_match(tenant_id, module_name, :spy, request, version)
            end

          _ ->
            {:fallback, :interpreted}
        end
    end
  end

  @doc """
  Executes compiled test matching for both mocks and spies.

  A mock answers a request whenever one matches; a spy is the answer only
  for a request no mock matches, whatever their priorities. A spy watching
  an answer a mock or a pipeline gave is looked up on its own, among the
  spies alone (`TestMatcher.find_matching_spy/3`), so the two types never
  compete for a request.

  ## Combining the two answers

  `TestMatcher` caches `{:error, :no_host_tests}` as "this host has no
  tests" and stops asking either module for that host, so the combined
  answer says `:no_host_tests` only when both modules said it. A
  `:no_match` from either side means that side has tests for the host, and
  a later request could match them, so it wins over the other side's
  `:no_host_tests`. `{:fallback, :interpreted}` sends `TestMatcher` to the
  interpreted scan, which evaluates mocks, then spies, and decides its own
  host-miss caching; a side with no active module answers it too.

  | mock / spy        | `{:ok, ..}` | `:no_match` | `:no_host_tests` | `:fallback` | no module   |
  |-------------------|-------------|-------------|------------------|-------------|-------------|
  | `{:ok, ..}`       | mock        | mock        | mock             | mock        | mock        |
  | `:no_match`       | spy         | `:no_match` | `:no_match`      | `:fallback` | `:fallback` |
  | `:no_host_tests`  | spy         | `:no_match` | `:no_host_tests` | `:fallback` | `:fallback` |
  | `:fallback`       | interpreted mock, else spy | `:fallback` | `:fallback` | `:fallback` | `:fallback` |
  | no module         | interpreted mock, else spy | `:fallback` | `:fallback` | `:fallback` | `:fallback` |

  A mock-side fallback with a matching compiled spy runs the interpreted scan
  over the enabled mocks only (`TestMatcher.find_first_interpreted_mock/2`)
  and serves the mock it finds, or the spy when it finds none. A failed mock
  lookup is logged and serves the spy. The mock lookup writes no host
  no-match entry.

  ## Parameters
  - `tenant_id` - Tenant UUID
  - `request` - Request map
  - `version_overrides` - Optional map with :mock and :spy version overrides

  ## Returns
  - `{:ok, test, match_info}` - Test matched
  - `{:error, :no_match}` - No test matched; the host has compiled tests
  - `{:error, :no_host_tests}` - Neither compiled module has a test for the host
  - `{:fallback, :interpreted}` - Should use interpreted matching
  """
  @spec execute_match(binary(), map(), map() | nil) ::
          {:ok, map(), map()}
          | {:error, :no_match | :no_host_tests}
          | {:fallback, :interpreted}
  def execute_match(tenant_id, request, version_overrides \\ nil) do
    mock_override = if version_overrides, do: version_overrides[:mock], else: nil
    spy_override = if version_overrides, do: version_overrides[:spy], else: nil

    case execute_mock_match(tenant_id, request, mock_override) do
      {:ok, mock_data, match_info} ->
        {:ok, mock_data, Map.put(match_info, :test_type, :mock)}

      {:error, :no_host_tests} ->
        try_spy_match(tenant_id, request, spy_override)

      {:error, :no_match} ->
        try_spy_after_mock_no_match(tenant_id, request, spy_override)

      {:fallback, :interpreted} ->
        try_spy_match_or_fallback(tenant_id, request, spy_override)
    end
  end

  # The mock side had no compiled module to ask and the compiled spy matched.
  # A mock answers whenever one matches, so ask the interpreted scan for the
  # first matching mock before settling for the spy.
  defp prefer_interpreted_mock(spy_result, tenant_id, request) do
    case TestMatcher.find_first_interpreted_mock(request, tenant_id) do
      {:ok, mock, match_info} ->
        {:ok, mock, Map.put(match_info, :test_type, :mock)}

      {:error, reason} when reason in [:no_match, :no_host_tests, :no_tests] ->
        spy_result

      {:error, reason} ->
        {:ok, spy_data, _spy_info} = spy_result

        Logger.error(
          "[TestsRuntime] Interpreted mock lookup failed for tenant #{tenant_id}: " <>
            "#{inspect(reason)} — serving the compiled spy #{inspect(spy_data[:id])}"
        )

        spy_result
    end
  end

  # The mock module has no tests for this host, so the spy side's answer is
  # the combined one: its :no_host_tests is cacheable as is, and a missing
  # spy module falls back so interpreted-only spies still get evaluated (the
  # interpreted path does its own host-miss caching).
  defp try_spy_match(tenant_id, request, spy_override) do
    case execute_spy_match(tenant_id, request, spy_override) do
      {:ok, spy_data, match_info} -> {:ok, spy_data, Map.put(match_info, :test_type, :spy)}
      other -> other
    end
  end

  # The mock module has tests for this host and this request missed them. A
  # spy-side :no_host_tests must not reach TestMatcher as the combined answer:
  # it would cache the host as empty and the host's mocks would never be
  # asked again.
  defp try_spy_after_mock_no_match(tenant_id, request, spy_override) do
    case try_spy_match(tenant_id, request, spy_override) do
      {:error, :no_host_tests} -> {:error, :no_match}
      other -> other
    end
  end

  defp try_spy_match_or_fallback(tenant_id, request, spy_override) do
    case execute_spy_match(tenant_id, request, spy_override) do
      {:ok, spy_data, match_info} ->
        prefer_interpreted_mock(
          {:ok, spy_data, Map.put(match_info, :test_type, :spy)},
          tenant_id,
          request
        )

      _ ->
        {:fallback, :interpreted}
    end
  end

  @doc """
  Updates the enabled state for a test in the runtime ETS table.

  This allows toggling tests without recompilation.
  """
  @spec set_test_enabled(binary(), binary(), boolean()) :: :ok
  def set_test_enabled(tenant_id, test_id, enabled) do
    GenServer.call(__MODULE__, {:set_test_enabled, tenant_id, test_id, enabled})
  catch
    # Same shape as `ensure_active_module/3`: this is called from write hooks
    # and a LiveView Task, and a bare exit (runtime restarting, 5 s timeout
    # behind a module load) would escape their `rescue` and kill the caller
    # AFTER the row committed.
    :exit, reason ->
      Logger.warning(
        "[TestsRuntime] set_test_enabled(#{test_id}=#{enabled}) failed: #{inspect(reason)} — " <>
          "the compiled runtime may serve stale enabled state until the next module load"
      )

      {:error, reason}
  end

  @doc """
  Checks if a test is enabled in the runtime ETS table.

  Returns the enabled state, or the default if not found.
  """
  @spec test_enabled?(binary(), binary(), boolean()) :: boolean()
  def test_enabled?(tenant_id, test_id, default \\ true) do
    case :ets.whereis(:tests_enabled_state) do
      :undefined ->
        # Compiled modules call this on the hot path; if the runtime is
        # restarting (table owner died) fall back to the compile-time state.
        default

      table ->
        case :ets.lookup(table, {tenant_id, test_id}) do
          [{_, enabled}] -> enabled
          [] -> default
        end
    end
  end

  # The request path asks which compiled module serves a tenant/type on every
  # proxied request — twice when body matching runs both passes, once per
  # test type. Answering that with `GenServer.call/2` sent every tenant's
  # matching through this one process's mailbox. `@modules_table` mirrors
  # the two maps the server owns so the warm path is an ETS read:
  #
  #   {{:active, tenant_id, test_type}, module_name}
  #   {{:loaded, tenant_id, test_type, version}, module_name}
  #
  # The table is `:protected` and created in `init/1`, so only this process
  # writes it and it dies with it: after a restart it is empty, the first
  # request falls through to the call, and the load re-runs the enabled-state
  # sync in `do_load_module/6`. Every change to `active_modules` or
  # `loaded_modules` goes through `put_modules/2`, which rewrites the mirror
  # for the tenants it touched. A hit is also checked against the code
  # server, so a module purged behind our back is never handed out.
  @modules_table :tests_runtime_modules

  defp lookup_module(key) do
    case :ets.whereis(@modules_table) do
      :undefined ->
        nil

      table ->
        case :ets.lookup(table, key) do
          [{^key, module_name}] ->
            if :erlang.module_loaded(module_name), do: module_name

          [] ->
            nil
        end
    end
  end

  @doc false
  # Test support: what a restart does to the module bookkeeping — both maps,
  # the remembered failures and the ETS mirror emptied — without killing a
  # process other tests share. Replacing the state alone would leave the
  # mirror answering for modules the server no longer tracks.
  def reset_loaded_state do
    GenServer.call(__MODULE__, :reset_loaded_state)
  end

  # GenServer Implementation

  @impl GenServer
  def init(_opts) do
    # Create ETS table for tracking enabled state
    # Format: {{tenant_id, test_id}, enabled}
    :ets.new(:tests_enabled_state, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@modules_table, [:named_table, :protected, :set, read_concurrency: true])

    # Track loaded modules: %{tenant_id => %{mock: %{version => module}, spy: %{version => module}}}
    state = %{
      loaded_modules: %{},
      active_modules: %{},
      # {tenant_id, test_type, version} triples whose bytecode could not be
      # loaded, so a broken version doesn't cause a DB read per request.
      failed_loads: MapSet.new()
    }

    Logger.info("Test runtime manager started with ETS enabled state tracking")
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:load_module, tenant_id, test_type, version, opts}, {caller, _tag}, state) do
    force = Keyword.get(opts, :force, false)
    module_name = TestsCompiler.module_name_for_tenant(tenant_id, version, test_type)

    on_behalf_of(caller, fn ->
      case do_load_module(tenant_id, test_type, version, module_name, force, state) do
        {:ok, new_state} ->
          {:reply, :ok, new_state}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end)
  end

  @impl GenServer
  def handle_call({:unload_module, tenant_id}, _from, state) do
    # Unload all types for tenant
    tenant_active = Map.get(state.active_modules, tenant_id, %{})

    Enum.each(tenant_active, fn {_type, module_name} ->
      safely_purge_module(module_name)
    end)

    new_active_modules = Map.delete(state.active_modules, tenant_id)
    new_loaded_modules = Map.delete(state.loaded_modules, tenant_id)

    new_state =
      put_modules(state, %{
        state
        | active_modules: new_active_modules,
          loaded_modules: new_loaded_modules
      })

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:unload_module, tenant_id, test_type}, _from, state) do
    # Unload specific type for tenant
    tenant_active = Map.get(state.active_modules, tenant_id, %{})
    tenant_loaded = Map.get(state.loaded_modules, tenant_id, %{})

    case Map.get(tenant_active, test_type) do
      nil -> :ok
      module_name -> safely_purge_module(module_name)
    end

    new_tenant_active = Map.delete(tenant_active, test_type)
    new_tenant_loaded = Map.delete(tenant_loaded, test_type)

    new_active_modules =
      if new_tenant_active == %{} do
        Map.delete(state.active_modules, tenant_id)
      else
        Map.put(state.active_modules, tenant_id, new_tenant_active)
      end

    new_loaded_modules =
      if new_tenant_loaded == %{} do
        Map.delete(state.loaded_modules, tenant_id)
      else
        Map.put(state.loaded_modules, tenant_id, new_tenant_loaded)
      end

    new_state =
      put_modules(state, %{
        state
        | active_modules: new_active_modules,
          loaded_modules: new_loaded_modules
      })

    {:reply, :ok, new_state}
  end

  @impl GenServer
  def handle_call({:ensure_active_module, tenant_id, test_type, version}, {caller, _tag}, state) do
    on_behalf_of(caller, fn -> ensure_active(tenant_id, test_type, version, state) end)
  end

  @impl GenServer
  def handle_call({:get_active_module, tenant_id, test_type}, _from, state) do
    tenant_active = Map.get(state.active_modules, tenant_id, %{})
    module_name = Map.get(tenant_active, test_type)
    {:reply, module_name, state}
  end

  @impl GenServer
  def handle_call({:get_module_for_version, tenant_id, test_type, version}, _from, state) do
    tenant_loaded = Map.get(state.loaded_modules, tenant_id, %{})
    type_loaded = Map.get(tenant_loaded, test_type, %{})

    case Map.get(type_loaded, version) do
      nil ->
        # Not loaded yet - try to load on-demand
        module_name = TestsCompiler.module_name_for_tenant(tenant_id, version, test_type)

        case do_load_module(tenant_id, test_type, version, module_name, false, state) do
          {:ok, new_state} ->
            {:reply, module_name, new_state}

          {:error, _reason} ->
            {:reply, nil, state}
        end

      module_name ->
        {:reply, module_name, state}
    end
  end

  @impl GenServer
  def handle_call({:set_test_enabled, tenant_id, test_id, enabled}, _from, state) do
    :ets.insert(:tests_enabled_state, {{tenant_id, test_id}, enabled})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_call(:reset_loaded_state, _from, state) do
    :ets.delete_all_objects(@modules_table)

    {:reply, :ok, %{state | loaded_modules: %{}, active_modules: %{}, failed_loads: MapSet.new()}}
  end

  # Private helper functions

  # The one way `active_modules` and `loaded_modules` change: take the new
  # state, rewrite the ETS mirror for every tenant whose entry differs
  # between `old` and `new`, return `new`.
  defp put_modules(old, new) do
    tenants =
      [old.active_modules, new.active_modules, old.loaded_modules, new.loaded_modules]
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.uniq()
      |> Enum.reject(fn tenant_id ->
        Map.get(old.active_modules, tenant_id) == Map.get(new.active_modules, tenant_id) and
          Map.get(old.loaded_modules, tenant_id) == Map.get(new.loaded_modules, tenant_id)
      end)

    Enum.each(tenants, fn tenant_id ->
      :ets.match_delete(@modules_table, {{:active, tenant_id, :_}, :_})
      :ets.match_delete(@modules_table, {{:loaded, tenant_id, :_, :_}, :_})

      new.active_modules
      |> Map.get(tenant_id, %{})
      |> Enum.each(fn {test_type, module_name} ->
        :ets.insert(@modules_table, {{:active, tenant_id, test_type}, module_name})
      end)

      for {test_type, versions} <- Map.get(new.loaded_modules, tenant_id, %{}),
          {version, module_name} <- versions do
        :ets.insert(@modules_table, {{:loaded, tenant_id, test_type, version}, module_name})
      end
    end)

    new
  end

  defp read_enabled(tenant_id) do
    KeptReads.read({:tests_enabled, tenant_id}, fn ->
      Alternera.Testing.Test
      |> Ash.Query.for_read(:list_by_priority, %{}, actor: Alternera.SystemActor.new())
      |> Ash.read!(tenant: tenant_id)
    end)
  end

  defp do_sync_enabled_state(tenant_id) do
    # Get all tests for tenant and update ETS
    try do
      tests = read_enabled(tenant_id)

      Enum.each(tests, fn test ->
        :ets.insert(:tests_enabled_state, {{tenant_id, test.id}, test.enabled})
      end)

      Logger.debug("Synced enabled state for #{length(tests)} tests for tenant #{tenant_id}")
    rescue
      error ->
        Logger.error("Failed to sync enabled state for tenant #{tenant_id}: #{inspect(error)}")
    end
  end

  defp remember_failed_load(state, key),
    do: %{state | failed_loads: MapSet.put(state.failed_loads, key)}

  defp forget_failed_load(state, key),
    do: %{state | failed_loads: MapSet.delete(state.failed_loads, key)}

  # A successful (re)load or activation clears every remembered failure for
  # that tenant/type, so a fixed or re-compiled version is retried at once.
  defp forget_failed_loads_for(state, tenant_id, test_type) do
    remaining =
      Enum.reject(state.failed_loads, fn {t, type, _v} ->
        t == tenant_id and type == test_type
      end)

    %{state | failed_loads: MapSet.new(remaining)}
  end

  defp do_load_module(tenant_id, test_type, version, module_name, force, state) do
    # Check if module is already loaded
    tenant_loaded = Map.get(state.loaded_modules, tenant_id, %{})
    type_loaded = Map.get(tenant_loaded, test_type, %{})

    if Map.has_key?(type_loaded, version) and not force do
      Logger.debug("#{test_type} module #{module_name} already loaded for tenant #{tenant_id}")

      # Switching back to a version still in memory makes it the active one
      # again, as a fresh load would; otherwise the mirror keeps naming the
      # other version and every request for this one falls through to a call.
      tenant_active = Map.get(state.active_modules, tenant_id, %{})

      new_active_modules =
        Map.put(state.active_modules, tenant_id, Map.put(tenant_active, test_type, module_name))

      {:ok, put_modules(state, %{state | active_modules: new_active_modules})}
    else
      case KeptReads.read({:compiled_tests, tenant_id, test_type, version}, fn ->
             TestsStorage.get_bytecode_by_type(tenant_id, version, test_type)
           end) do
        {:ok, bytecode} ->
          loaded =
            with :ok <- load_module_safe(module_name, bytecode) do
              check_semantics(tenant_id, test_type, version, module_name)
            end

          case loaded do
            :ok ->
              # Update state
              new_type_loaded = Map.put(type_loaded, version, module_name)
              new_tenant_loaded = Map.put(tenant_loaded, test_type, new_type_loaded)
              new_loaded_modules = Map.put(state.loaded_modules, tenant_id, new_tenant_loaded)

              tenant_active = Map.get(state.active_modules, tenant_id, %{})
              new_tenant_active = Map.put(tenant_active, test_type, module_name)
              new_active_modules = Map.put(state.active_modules, tenant_id, new_tenant_active)

              new_state =
                state
                |> put_modules(%{
                  state
                  | loaded_modules: new_loaded_modules,
                    active_modules: new_active_modules
                })
                |> forget_failed_loads_for(tenant_id, test_type)

              # Rebuild the tenant's runtime enable/disable overlay from the
              # database. `test_enabled?/3` falls back to the flag baked in at
              # COMPILE time whenever the ETS table has no entry, and the table
              # starts empty on every boot — so without this, a test disabled
              # through the UI toggle (which writes the DB and ETS but does not
              # recompile) came back ENABLED after a restart and resumed serving
              # traffic. Doing it here covers the lazy load that re-establishes
              # a tenant's module after a restart, which is the only path that
              # runs in that scenario.
              do_sync_enabled_state(tenant_id)

              Logger.info(
                "Successfully loaded #{test_type} module #{module_name} for tenant #{tenant_id} version #{version}"
              )

              {:ok, new_state}

            {:error, :stale_semantics} ->
              # Logged once per tenant and type by check_semantics/4; a pinned
              # version is not memoised and would log on every request here.
              {:error, :stale_semantics}

            {:error, reason} ->
              Logger.error(
                "Failed to load #{test_type} module #{module_name} for tenant #{tenant_id}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.error(
            "Failed to get #{test_type} bytecode for tenant #{tenant_id} version #{version}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  # A stored module outlives the code that generated it. One built under
  # other matching semantics (or before the stamp existed) would keep serving
  # the old answers, so it is a failed load: purged again, memoised in
  # `failed_loads` by the active path, and matched interpreted until the
  # tenant recompiles. Pinned versions come through here too.
  defp check_semantics(tenant_id, test_type, version, module_name) do
    current = Matching.semantics_version()

    stored =
      if function_exported?(module_name, :semantics_version, 0),
        do: module_name.semantics_version(),
        else: nil

    flag = {tenant_id, {:stale_semantics_logged, test_type}}

    if stored == current do
      # A current module for this tenant and type: a later stale one is news.
      :ets.delete(:tests_enabled_state, flag)
      :ok
    else
      :code.purge(module_name)
      :code.delete(module_name)
      :code.purge(module_name)

      # Once per tenant and type per node. The flag shares `:tests_enabled_state`
      # (keys `{tenant_id, test_id}`, test ids are strings) because it is the
      # public table this process owns.
      if :ets.insert_new(:tests_enabled_state, {flag, true}) do
        Logger.warning(
          "Compiled #{test_type} module for tenant #{tenant_id} version #{version} was built " <>
            "under matching semantics v#{inspect(stored)}; the proxy runs v#{current}. " <>
            "Matching interpreted until recompiled."
        )

        :telemetry.execute(
          [:alternera, :matching, :stale_module],
          %{stored: stored, current: current},
          %{tenant_id: tenant_id, kind: test_type, version: version}
        )
      end

      {:error, :stale_semantics}
    end
  end

  defp load_module_safe(module_name, bytecode) do
    case :code.load_binary(module_name, ~c"#{module_name}.beam", bytecode) do
      {:module, ^module_name} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error ->
      {:error, error}
  catch
    :exit, reason ->
      {:error, {:exit, reason}}

    kind, reason ->
      {:error, {kind, reason}}
  end

  defp safely_purge_module(module_name) do
    :code.purge(module_name)
    :code.delete(module_name)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc false
  # Test/diagnostic entry point: run a specific loaded module against a
  # request through the exact production extraction + dispatch path.
  def match_against_module(module_name, test_type, tenant_id, request) do
    execute_compiled_match(tenant_id, module_name, test_type, request, nil)
  end

  # `version` is carried so the recorded execution can say WHICH compiled
  # version served the match (nil for the diagnostic entry point above).
  defp execute_compiled_match(tenant_id, module_name, test_type, request, version) do
    {method, path, host, headers, query_params, body, scheme} =
      extract_request_components(request)

    # Fast host check: if the compiled module knows this host has no tests at all,
    # return :no_host_tests so the caller can safely cache the miss.
    if function_exported?(module_name, :has_tests_for_host?, 1) and
         not module_name.has_tests_for_host?(host) do
      {:error, :no_host_tests}
    else
      function_name = if test_type == :mock, do: :match_mock, else: :match_spy

      # Modules compiled since the parity rework take the raw request map as
      # an 8th argument (client_ip, port, query_string, bodies, ...); older
      # stored modules only understand the positional interface.
      args =
        if function_exported?(module_name, function_name, 8) do
          [method, path, host, headers, query_params, body, scheme, request]
        else
          [method, path, host, headers, query_params, body, scheme]
        end

      module_name
      |> apply(function_name, args)
      |> handle_match_result(tenant_id, test_type, version, overlay_check?(module_name))
    end
  rescue
    error ->
      log_match_error(:rescue, test_type, tenant_id, error)
      {:fallback, :interpreted}
  catch
    :exit, reason ->
      log_match_error(:exit, test_type, tenant_id, reason)
      {:fallback, :interpreted}

    kind, reason ->
      log_match_error(kind, test_type, tenant_id, reason)
      {:fallback, :interpreted}
  end

  # Extracts the positional match arguments. Each component mirrors what the
  # interpreted matcher derives from the request map, so head patterns baked
  # by the compiler reject exactly the requests the ConditionEvaluator would:
  # the path handles legacy :uri requests, and query params come from
  # query_string (the only source interpreted query conditions consult).
  # Headers call the same `HttpUtils.normalize_headers/1` the ConditionEvaluator
  # does rather than a local copy — the equivalence is the invariant compiled
  # matching rests on, so it must not depend on two implementations agreeing.
  defp extract_request_components(request) do
    method = String.upcase(to_string(request[:method] || ""))
    path = ConditionEvaluator.extract_path_from_request(request)
    host = HttpUtils.get_host_from_request(request)
    headers = HttpUtils.normalize_headers(request[:headers] || %{})
    query_params = HttpUtils.parse_query_string(request[:query_string] || "")
    body = request[:body] || request[:request_body]
    scheme = to_string(request[:scheme] || "https")
    {method, path, host, headers, query_params, body, scheme}
  end

  # Whether TestsRuntime has to apply the runtime enabled-state overlay itself.
  #
  # Modules from the current compiler answer for themselves: with runtime
  # toggling their clause bodies already call `test_enabled?/3`, and a static
  # module deliberately emits no check at all — applying one here would make a
  # UI toggle take effect immediately against a static version, which is the
  # opposite of what that mode, its docs and its UI warning promise.
  #
  # Modules compiled before `runtime_toggling?/0` existed baked only the
  # `enabled` flag into their data and relied on this wrapper for the overlay,
  # so they keep getting it.
  defp overlay_check?(module_name) do
    not function_exported?(module_name, :runtime_toggling?, 0)
  end

  defp handle_match_result({:match, data, match_info}, tenant_id, test_type, version, overlay?)
       when is_map(data) do
    test_id = data[:id]
    compile_time_enabled = Map.get(data, :enabled, true)

    runtime_enabled =
      if overlay?, do: test_enabled?(tenant_id, test_id, compile_time_enabled), else: true

    if runtime_enabled do
      match_info =
        match_info
        |> Map.put(:test_type, test_type)
        |> maybe_put_version(version)

      {:ok, data, match_info}
    else
      Logger.debug("Compiled #{test_type} matched test #{test_id} but it is disabled")
      {:error, :no_match}
    end
  end

  defp handle_match_result(nil, _tenant_id, _test_type, _version, _overlay?),
    do: {:error, :no_match}

  defp maybe_put_version(match_info, version) when is_integer(version),
    do: Map.put(match_info, :version, version)

  defp maybe_put_version(match_info, _version), do: match_info

  defp log_match_error(:rescue, test_type, tenant_id, error) do
    Logger.error(
      "Error executing compiled #{test_type} tests for tenant #{tenant_id}: #{inspect(error)}"
    )
  end

  defp log_match_error(:exit, test_type, tenant_id, reason) do
    Logger.error(
      "Exit during compiled #{test_type} test execution for tenant #{tenant_id}: #{inspect(reason)}"
    )
  end

  defp log_match_error(kind, test_type, tenant_id, reason) do
    Logger.error(
      "Unexpected error (#{kind}) during compiled #{test_type} test execution for tenant #{tenant_id}: #{inspect(reason)}"
    )
  end

  defp ensure_active(tenant_id, test_type, version, state) do
    tenant_active = Map.get(state.active_modules, tenant_id, %{})
    expected = TestsCompiler.module_name_for_tenant(tenant_id, version, test_type)

    # Match on the module for THIS version: after switching versions the map
    # still holds the previous one, which would otherwise keep serving.
    case Map.get(tenant_active, test_type) do
      ^expected ->
        {:reply, expected, state}

      _ ->
        load_key = {tenant_id, test_type, version}

        if MapSet.member?(state.failed_loads, load_key) do
          # Already tried and failed for this exact version — don't retry on
          # every request. Cleared by a successful load or an activation.
          {:reply, nil, state}
        else
          case do_load_module(tenant_id, test_type, version, expected, false, state) do
            {:ok, new_state} ->
              {:reply, expected, forget_failed_load(new_state, load_key)}

            {:error, reason} ->
              Logger.warning(
                "[TestsRuntime] Could not load active #{test_type} module for tenant " <>
                  "#{tenant_id} version #{version}: #{inspect(reason)} — using interpreted"
              )

              {:reply, nil, remember_failed_load(state, load_key)}
          end
        end
    end
  end

  # A load reads the stored bytecode from the database on the caller's
  # behalf: in the test build this process takes the caller's `$callers`
  # chain for the length of the call, so the caller's SQL sandbox reaches it,
  # and puts its own back after. A no-op outside the test build (see
  # `Alternera.ScopedEnv`).
  defp on_behalf_of(caller, fun) do
    own = Process.get(:"$callers")
    Alternera.ScopedEnv.adopt_callers(Alternera.ScopedEnv.callers_of(caller))

    try do
      fun.()
    after
      if own, do: Process.put(:"$callers", own), else: Process.delete(:"$callers")
    end
  end
end
