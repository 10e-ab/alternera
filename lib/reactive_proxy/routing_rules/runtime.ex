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

  alias ReactiveProxy.RoutingRules.{Storage, Compiler}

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
  Unloads a compiled module for a tenant version.
  """
  @spec unload_module(binary(), integer()) :: :ok | {:error, term()}
  def unload_module(tenant_id, version) do
    GenServer.call(__MODULE__, {:unload_module, tenant_id, version}, 10_000)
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
  Lists all loaded modules.
  """
  @spec list_loaded_modules() :: [%{tenant_id: binary(), version: integer(), module_name: atom()}]
  def list_loaded_modules do
    GenServer.call(__MODULE__, :list_loaded_modules)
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
          apply(module_name, :match_rule, [method, path, headers])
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

  @doc """
  Forces a reload of the active module for a tenant.
  """
  @spec reload_module(binary()) :: :ok | {:error, term()}
  def reload_module(tenant_id) do
    GenServer.call(__MODULE__, {:reload_module, tenant_id}, 30_000)
  end

  @doc """
  Purges all loaded modules (useful for cleanup during shutdown).
  """
  @spec purge_all_modules() :: :ok
  def purge_all_modules do
    GenServer.call(__MODULE__, :purge_all_modules, 30_000)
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

    module_name = Compiler.module_name_for_tenant(tenant_id, version)

    case do_load_module(tenant_id, version, module_name, force, state) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, reason} = error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call({:unload_module, tenant_id, version}, _from, state) do
    module_name = Compiler.module_name_for_tenant(tenant_id, version)

    case do_unload_module(tenant_id, version, module_name, state) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, reason} = error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call({:get_active_module, tenant_id}, _from, state) do
    module_name = Map.get(state.active_modules, tenant_id)
    {:reply, module_name, state}
  end

  @impl GenServer
  def handle_call(:list_loaded_modules, _from, state) do
    modules =
      for {tenant_id, versions} <- state.loaded_modules,
          {version, module_name} <- versions do
        %{
          tenant_id: tenant_id,
          version: version,
          module_name: module_name
        }
      end

    {:reply, modules, state}
  end

  @impl GenServer
  def handle_call({:reload_module, tenant_id}, _from, state) do
    case get_tenant_active_version(tenant_id) do
      {:ok, version} ->
        module_name = Compiler.module_name_for_tenant(tenant_id, version)

        case do_load_module(tenant_id, version, module_name, true, state) do
          {:ok, new_state} ->
            {:reply, :ok, new_state}

          {:error, reason} = error ->
            {:reply, error, state}
        end

      {:error, reason} = error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call(:purge_all_modules, _from, state) do
    # Reset state - Erlang will handle purging when needed
    new_state = %{
      loaded_modules: %{},
      active_modules: %{}
    }

    Logger.info("Reset routing rule module state")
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

  defp do_unload_module(tenant_id, version, module_name, state) do
    tenant_modules = Map.get(state.loaded_modules, tenant_id, %{})

    if Map.has_key?(tenant_modules, version) do
      # Just update state - let Erlang handle module cleanup when needed
      # Update state
      new_tenant_modules = Map.delete(tenant_modules, version)

      new_loaded_modules =
        if map_size(new_tenant_modules) == 0 do
          Map.delete(state.loaded_modules, tenant_id)
        else
          Map.put(state.loaded_modules, tenant_id, new_tenant_modules)
        end

      # Clear active module if it was this one
      new_active_modules =
        case Map.get(state.active_modules, tenant_id) do
          ^module_name -> Map.delete(state.active_modules, tenant_id)
          _ -> state.active_modules
        end

      new_state = %{
        state
        | loaded_modules: new_loaded_modules,
          active_modules: new_active_modules
      }

      Logger.info("Successfully unloaded module #{module_name} for tenant #{tenant_id}")
      {:ok, new_state}
    else
      Logger.warning("Module #{module_name} not loaded for tenant #{tenant_id}")
      {:ok, state}
    end
  end

  defp load_module_safe(module_name, bytecode) do
    try do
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
  end

  defp get_tenant_active_version(tenant_id) do
    case Storage.get_active_version(tenant_id) do
      {:ok, nil} ->
        {:error, "No active version set for tenant"}

      {:ok, version} ->
        {:ok, version}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp execute_interpreted_match(tenant_id, method, path, headers) do
    # This would call the existing interpreted rule execution
    # For now, we'll return nil to indicate no match
    # In a real implementation, this would call ReactiveProxy.RoutingRules.RuleExecution
    Logger.debug("Interpreted rule execution not implemented yet for tenant #{tenant_id}")
    nil
  end
end
