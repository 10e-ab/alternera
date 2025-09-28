defmodule ReactiveProxy.RoutingRules.CompilationSupervisor do
  @moduledoc """
  GenServer that manages the compilation process for routing rules with proper timeout handling.

  This supervisor coordinates the complete compilation pipeline:
  1. Fetches routing rules for a tenant
  2. Compiles them using the Compiler module
  3. Stores the bytecode using the Storage module
  4. Updates compilation status
  5. Optionally loads the compiled module into runtime

  ## Features
  - 60-second timeout for compilation process
  - Comprehensive error logging as required by CLAUDE.md
  - Multi-tenant isolation
  - Graceful handling of compilation failures
  - Background compilation support
  - Prevention of concurrent compilations for the same tenant

  ## Usage

      # Start compilation for a tenant
      CompilationSupervisor.compile_tenant("tenant-uuid")

      # Check compilation status
      CompilationSupervisor.get_status("tenant-uuid")

      # Force compilation even if already in progress
      CompilationSupervisor.compile_tenant("tenant-uuid", force: true)
  """

  use GenServer
  require Logger

  alias ReactiveProxy.RoutingRules.{RulesCompiler, Storage, Runtime}

  @compilation_timeout 60_000

  # Client API

  @doc """
  Starts the compilation supervisor.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts compilation for a tenant's routing rules.

  ## Options
  - `:force` - Force compilation even if already in progress (default: false)
  - `:load_after_compile` - Load compiled module after successful compilation (default: true)
  - `:async` - Run compilation in background (default: true)

  ## Returns
  - `:ok` - Compilation started successfully
  - `{:error, :already_compiling}` - Compilation already in progress (unless force: true)
  - `{:error, reason}` - Failed to start compilation
  """
  @spec compile_tenant(binary(), keyword()) :: :ok | {:error, term()}
  def compile_tenant(tenant_id, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    load_after_compile = Keyword.get(opts, :load_after_compile, true)
    async = Keyword.get(opts, :async, true)
    compiler_options = Keyword.get(opts, :compiler_options, %{})

    if async do
      GenServer.cast(
        __MODULE__,
        {:compile_tenant, tenant_id, force, load_after_compile, compiler_options}
      )
    else
      GenServer.call(
        __MODULE__,
        {:compile_tenant, tenant_id, force, load_after_compile, compiler_options},
        @compilation_timeout + 5_000
      )
    end
  end

  @doc """
  Gets the current compilation status for a tenant.

  ## Returns
  - `{:ok, status}` - Current status map
  - `{:error, reason}` - Failed to get status
  """
  @spec get_status(binary()) :: {:ok, map()} | {:error, term()}
  def get_status(tenant_id) do
    GenServer.call(__MODULE__, {:get_status, tenant_id})
  end

  @doc """
  Lists all active compilations.

  ## Returns
  - `{:ok, [tenant_id]}` - List of tenant IDs currently compiling
  """
  @spec list_active_compilations() :: {:ok, [binary()]}
  def list_active_compilations do
    GenServer.call(__MODULE__, :list_active_compilations)
  end

  @doc """
  Cancels compilation for a tenant if in progress.

  ## Returns
  - `:ok` - Compilation cancelled or wasn't running
  - `{:error, reason}` - Failed to cancel
  """
  @spec cancel_compilation(binary()) :: :ok | {:error, term()}
  def cancel_compilation(tenant_id) do
    GenServer.call(__MODULE__, {:cancel_compilation, tenant_id})
  end

  # GenServer Implementation

  @impl GenServer
  def init(_opts) do
    # Track active compilations: %{tenant_id => %{pid, ref, started_at}}
    state = %{
      active_compilations: %{}
    }

    Logger.info("Compilation supervisor started")
    {:ok, state}
  end

  @impl GenServer
  def handle_call(
        {:compile_tenant, tenant_id, force, load_after_compile, compiler_options},
        _from,
        state
      ) do
    case start_compilation_sync(tenant_id, force, load_after_compile, compiler_options, state) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @impl GenServer
  def handle_call({:get_status, tenant_id}, _from, state) do
    case Storage.get_compilation_status(tenant_id) do
      {:ok, status} ->
        # Add information about active compilation if any
        is_active = Map.has_key?(state.active_compilations, tenant_id)

        status_map = %{
          status: status.status,
          compiled_at: status.compiled_at,
          compilation_time_ms: status.compilation_time_ms,
          error_message: status.error_message,
          rules_hash: status.rules_hash,
          module_version: status.module_version,
          active_version: status.active_version,
          available_versions: status.available_versions,
          is_actively_compiling: is_active
        }

        {:reply, {:ok, status_map}, state}

      {:error, :not_found} ->
        status_map = %{
          status: "idle",
          is_actively_compiling: Map.has_key?(state.active_compilations, tenant_id)
        }

        {:reply, {:ok, status_map}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_call(:list_active_compilations, _from, state) do
    tenant_ids = Map.keys(state.active_compilations)
    {:reply, {:ok, tenant_ids}, state}
  end

  @impl GenServer
  def handle_call({:cancel_compilation, tenant_id}, _from, state) do
    case Map.get(state.active_compilations, tenant_id) do
      nil ->
        {:reply, :ok, state}

      %{pid: pid} ->
        Process.exit(pid, :cancel)

        new_state = %{
          state
          | active_compilations: Map.delete(state.active_compilations, tenant_id)
        }

        Logger.info("Cancelled compilation for tenant #{tenant_id}")
        {:reply, :ok, new_state}
    end
  end

  @impl GenServer
  def handle_cast(
        {:compile_tenant, tenant_id, force, load_after_compile, compiler_options},
        state
      ) do
    case start_compilation_async(tenant_id, force, load_after_compile, compiler_options, state) do
      {:ok, new_state} ->
        {:noreply, new_state}

      {:error, reason} ->
        Logger.error(
          "Failed to start async compilation for tenant #{tenant_id}: #{inspect(reason)}"
        )

        {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    # Find and remove the compilation that finished
    {tenant_id, new_compilations} =
      Enum.find_value(state.active_compilations, {nil, state.active_compilations}, fn
        {tid, %{ref: ^ref}} ->
          {tid, Map.delete(state.active_compilations, tid)}

        _ ->
          nil
      end)

    if tenant_id do
      case reason do
        :normal ->
          Logger.info("Compilation completed successfully for tenant #{tenant_id}")

        :cancel ->
          Logger.info("Compilation cancelled for tenant #{tenant_id}")
          # Update status to cancelled
          Storage.record_failed_compilation(tenant_id, "Compilation was cancelled")

        other ->
          Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(other)}")
          # Record failure if not already done
          Storage.record_failed_compilation(
            tenant_id,
            "Compilation process failed: #{inspect(other)}"
          )
      end
    end

    new_state = %{state | active_compilations: new_compilations}
    {:noreply, new_state}
  end

  # Private helper functions

  defp start_compilation_sync(tenant_id, force, load_after_compile, compiler_options, state) do
    if Map.has_key?(state.active_compilations, tenant_id) and not force do
      {:error, :already_compiling}
    else
      case do_compile_tenant(tenant_id, load_after_compile, compiler_options) do
        :ok ->
          {:ok, state}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp start_compilation_async(tenant_id, force, load_after_compile, compiler_options, state) do
    if Map.has_key?(state.active_compilations, tenant_id) and not force do
      {:error, :already_compiling}
    else
      # Start compilation in background
      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          # In test environment, allow the spawned process to access the database sandbox
          if Application.get_env(:reactive_proxy, :sql_sandbox) do
            Ecto.Adapters.SQL.Sandbox.allow(ReactiveProxy.Repo, parent, self())
          end

          case do_compile_tenant(tenant_id, load_after_compile, compiler_options) do
            :ok ->
              exit(:normal)

            {:error, reason} ->
              Storage.record_failed_compilation(
                tenant_id,
                "Compilation failed: #{inspect(reason)}"
              )

              exit({:error, reason})
          end
        end)

      compilation_info = %{
        pid: pid,
        ref: ref,
        started_at: DateTime.utc_now()
      }

      new_compilations = Map.put(state.active_compilations, tenant_id, compilation_info)
      new_state = %{state | active_compilations: new_compilations}

      Logger.info("Started async compilation for tenant #{tenant_id}")
      {:ok, new_state}
    end
  end

  defp do_compile_tenant(tenant_id, load_after_compile, compiler_options) do
    Logger.info("Starting compilation for tenant #{tenant_id}")

    with {:ok, _status} <- Storage.set_compiling(tenant_id),
         {:ok, rules} <- fetch_tenant_rules(tenant_id),
         {:ok, version} <- get_next_version(tenant_id),
         {:ok, compiled} <-
           compile_rules_with_timeout(tenant_id, rules, version, compiler_options),
         :ok <- store_compiled_module(tenant_id, version, compiled, rules, compiler_options),
         :ok <- maybe_load_module(tenant_id, version, load_after_compile) do
      Logger.info("Successfully completed compilation for tenant #{tenant_id} version #{version}")

      # Broadcast compilation success
      Phoenix.PubSub.broadcast(
        ReactiveProxy.PubSub,
        "routing_rules:#{tenant_id}",
        {:compilation_completed, %{tenant_id: tenant_id, version: version, status: :success}}
      )

      :ok
    else
      {:error, reason} ->
        Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(reason)}")
        Storage.record_failed_compilation(tenant_id, "Compilation failed: #{inspect(reason)}")

        # Broadcast compilation failure
        Phoenix.PubSub.broadcast(
          ReactiveProxy.PubSub,
          "routing_rules:#{tenant_id}",
          {:compilation_completed, %{tenant_id: tenant_id, status: :failed, error: reason}}
        )

        {:error, reason}
    end
  end

  defp fetch_tenant_rules(tenant_id) do
    case ReactiveProxy.RoutingRules.list_enabled_rules_by_tenant(tenant_id, authorize?: false) do
      {:ok, rules} ->
        # Convert to maps for compilation
        rule_maps = Enum.map(rules, &rule_to_map/1)
        {:ok, rule_maps}

      {:error, error} ->
        Logger.error("Failed to fetch rules for tenant #{tenant_id}: #{inspect(error)}")
        {:error, "Failed to fetch routing rules: #{inspect(error)}"}
    end
  end

  defp rule_to_map(rule) do
    %{
      "id" => rule.id,
      "name" => rule.name,
      "host_pattern" => rule.host_pattern,
      "priority" => rule.priority,
      "enabled" => rule.enabled,
      "continue" => rule.continue,
      "conditions" => rule.conditions || [],
      "request_transformations" => rule.request_transformations || [],
      "response_transformations" => rule.response_transformations || [],
      "metadata" => rule.metadata || %{}
    }
  end

  defp get_next_version(tenant_id) do
    case Storage.get_latest_version(tenant_id) do
      {:ok, nil} ->
        {:ok, 1}

      {:ok, latest_version} ->
        {:ok, latest_version + 1}

      {:error, error} ->
        Logger.error("Failed to get latest version for tenant #{tenant_id}: #{inspect(error)}")
        {:error, "Failed to determine next version: #{inspect(error)}"}
    end
  end

  defp compile_rules_with_timeout(tenant_id, rules, version, compiler_options) do
    parent = self()

    task =
      Task.async(fn ->
        # In test environment, allow the task to access the database sandbox
        if Application.get_env(:reactive_proxy, :sql_sandbox) do
          Ecto.Adapters.SQL.Sandbox.allow(ReactiveProxy.Repo, parent, self())
        end

        # Include compiler options in the compilation
        options =
          [version: version, include_source: true, optimize: true]
          |> Keyword.put(:compiler_options, compiler_options)

        # Use the rules compiler for optimized pattern matching
        RulesCompiler.compile_rules(tenant_id, rules, options)
      end)

    case Task.yield(task, @compilation_timeout) || Task.shutdown(task) do
      {:ok, result} ->
        result

      nil ->
        Logger.error(
          "Compilation timeout for tenant #{tenant_id} after #{@compilation_timeout}ms"
        )

        {:error, "Compilation timeout after #{@compilation_timeout}ms"}
    end
  end

  defp store_compiled_module(tenant_id, version, compiled, _rules, compiler_options) do
    # Add compiler options to metadata
    metadata_with_options = Map.put(compiled.metadata, :compiler_options, compiler_options)

    with :ok <-
           Storage.store_bytecode(
             tenant_id,
             version,
             compiled.module_name,
             compiled.bytecode,
             compiled[:source],
             metadata_with_options
           ),
         {:ok, _status} <-
           Storage.record_successful_compilation(
             tenant_id,
             version,
             compiled.metadata.compilation_time_ms
           ) do
      :ok
    else
      {:error, error} ->
        Logger.error("Failed to store compiled module for tenant #{tenant_id}: #{inspect(error)}")
        {:error, "Failed to store compiled module: #{inspect(error)}"}
    end
  end

  defp maybe_load_module(tenant_id, version, true) do
    case Runtime.load_module(tenant_id, version) do
      :ok ->
        # Set as active version
        case Storage.set_active_version(tenant_id, version) do
          {:ok, _status} ->
            Logger.info(
              "Successfully loaded and activated version #{version} for tenant #{tenant_id}"
            )

            :ok

          {:error, error} ->
            Logger.error(
              "Failed to set active version for tenant #{tenant_id}: #{inspect(error)}"
            )

            # Don't fail the compilation for this
            :ok
        end

      {:error, error} ->
        Logger.error("Failed to load compiled module for tenant #{tenant_id}: #{inspect(error)}")
        # Don't fail the compilation for this, just log it
        :ok
    end
  end

  defp maybe_load_module(_tenant_id, _version, false), do: :ok

end
