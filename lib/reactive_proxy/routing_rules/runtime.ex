defmodule ReactiveProxy.RoutingRules.Runtime do
  @moduledoc """
  Manages runtime loading and hot-code reloading of compiled routing rule modules.

  This module handles:
  - Loading compiled BEAM bytecode into the runtime
  - Hot-code reloading for zero-downtime updates
  - Version management and fallback to interpreted rules
  - Multi-tenant module isolation

  ## Module Lifecycle

  1. Load bytecode using `:code.load_binary/3`
  2. Optionally purge old versions with `:code.purge/1`
  3. Track loaded modules for cleanup
  4. Handle graceful fallback to interpreted execution

  ## Threading and Safety

  The runtime operations are designed to be thread-safe and support
  concurrent access from multiple proxy worker processes.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.RoutingRules.{RulesCompiler, Storage}

  # Client API

  @doc """
  Starts the runtime manager.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Loads a compiled module for a tenant version.

  ## Options
  - `:force` - Force loading even if module already loaded (default: false)

  ## Returns
  - `:ok` - Module loaded successfully
  - `{:error, reason}` - Loading failed
  """
  @spec load_module(binary(), integer(), keyword()) :: :ok | {:error, term()}
  def load_module(tenant_id, version, opts \\ []) do
    GenServer.call(__MODULE__, {:load_module, tenant_id, version, opts}, 30_000)
  end

  @doc """
  Gets the current active module for a tenant.

  Returns the module name if loaded, or nil if using interpreted rules.
  """
  @spec get_active_module(binary()) :: atom() | nil
  def get_active_module(tenant_id) do
    GenServer.call(__MODULE__, {:get_active_module, tenant_id})
  end

  @doc """
  Unloads the compiled module for a tenant.

  This removes the tenant from active_modules, causing the system to
  fall back to interpreted rule evaluation. The compiled bytecode is
  not removed from storage, so the module can be reloaded later.

  This is useful for system tests that need to test interpreted rules
  or when rules have been modified and the compiled version is stale.
  """
  @spec unload_module(binary()) :: :ok
  def unload_module(tenant_id) do
    GenServer.call(__MODULE__, {:unload_module, tenant_id})
  end

  @doc """
  Executes a compiled rule match for a tenant.

  Falls back to interpreted execution if no compiled module is available.
  """
  @spec execute_match(binary(), String.t(), String.t(), list()) :: map() | nil
  def execute_match(tenant_id, method, path, headers) do
    case get_active_module(tenant_id) do
      nil ->
        # Fallback to interpreted execution
        Logger.debug("No compiled module for tenant #{tenant_id}, using interpreted rules")
        execute_interpreted_match(tenant_id, method, path, headers)

      module_name ->
        try do
          # Execute compiled rule
          module_name.match_rule(method, path, headers)
        rescue
          error ->
            Logger.error(
              "Error executing compiled rules for tenant #{tenant_id}: #{inspect(error)}"
            )

            # Fallback to interpreted execution
            execute_interpreted_match(tenant_id, method, path, headers)
        catch
          :exit, reason ->
            Logger.error(
              "Exit during compiled rule execution for tenant #{tenant_id}: #{inspect(reason)}"
            )

            execute_interpreted_match(tenant_id, method, path, headers)

          kind, reason ->
            Logger.error(
              "Unexpected error (#{kind}) during compiled rule execution for tenant #{tenant_id}: #{inspect(reason)}"
            )

            execute_interpreted_match(tenant_id, method, path, headers)
        end
    end
  end

  # GenServer Implementation

  @impl GenServer
  def init(_opts) do
    # Track loaded modules: %{tenant_id => %{version => module_name}}
    state = %{
      loaded_modules: %{},
      active_modules: %{}
    }

    Logger.info("Runtime manager started")
    {:ok, state}
  end

  @impl GenServer
  def handle_call({:load_module, tenant_id, version, opts}, _from, state) do
    force = Keyword.get(opts, :force, false)

    module_name = RulesCompiler.module_name_for_tenant(tenant_id, version)

    case do_load_module(tenant_id, version, module_name, force, state) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call({:get_active_module, tenant_id}, _from, state) do
    module_name = Map.get(state.active_modules, tenant_id)
    {:reply, module_name, state}
  end

  @impl GenServer
  def handle_call({:unload_module, tenant_id}, _from, state) do
    # Remove from active modules so get_active_module returns nil
    # This forces fallback to interpreted rules
    new_active_modules = Map.delete(state.active_modules, tenant_id)
    new_loaded_modules = Map.delete(state.loaded_modules, tenant_id)

    new_state = %{
      state
      | active_modules: new_active_modules,
        loaded_modules: new_loaded_modules
    }

    Logger.info(
      "Unloaded compiled module for tenant #{tenant_id}, falling back to interpreted rules"
    )

    {:reply, :ok, new_state}
  end

  # Private helper functions

  defp do_load_module(tenant_id, version, module_name, force, state) do
    # Check if module is already loaded
    tenant_modules = Map.get(state.loaded_modules, tenant_id, %{})

    if Map.has_key?(tenant_modules, version) and not force do
      Logger.debug("Module #{module_name} already loaded for tenant #{tenant_id}")
      {:ok, state}
    else
      case Storage.get_bytecode(tenant_id, version) do
        {:ok, bytecode} ->
          # Simply load the new module - let Erlang handle version management
          case load_module_safe(module_name, bytecode) do
            :ok ->
              # Update state
              new_tenant_modules = Map.put(tenant_modules, version, module_name)
              new_loaded_modules = Map.put(state.loaded_modules, tenant_id, new_tenant_modules)
              new_active_modules = Map.put(state.active_modules, tenant_id, module_name)

              new_state = %{
                state
                | loaded_modules: new_loaded_modules,
                  active_modules: new_active_modules
              }

              Logger.info(
                "Successfully loaded module #{module_name} for tenant #{tenant_id} version #{version}"
              )

              {:ok, new_state}

            {:error, reason} ->
              Logger.error(
                "Failed to load module #{module_name} for tenant #{tenant_id}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.error(
            "Failed to get bytecode for tenant #{tenant_id} version #{version}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp load_module_safe(module_name, bytecode) do
    case :code.load_binary(module_name, ~c"", bytecode) do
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

  defp execute_interpreted_match(tenant_id, _method, _path, _headers) do
    # This would call the existing interpreted rule execution
    # For now, we'll return nil to indicate no match
    # In a real implementation, this would call ReactiveProxy.RoutingRules.RuleExecution
    Logger.debug("Interpreted rule execution not implemented yet for tenant #{tenant_id}")
    nil
  end
end
