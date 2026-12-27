defmodule Alternera.Pipelines.CompilationSupervisor do
  @moduledoc """
  GenServer that manages the compilation process for pipelines with proper timeout handling.

  This supervisor coordinates the complete compilation pipeline:
  1. Fetches pipelines for a tenant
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

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Runtime
  alias Alternera.Pipelines.Storage
  alias PubSub
  @compilation_timeout 60_000

  # H6 (multi-instance): a concurrent compile of the SAME tenant on ANOTHER node
  # can allocate the same next version and win the unique (tenant_id, version)
  # insert, failing ours. This GenServer already serializes same-node compiles,
  # so the race is purely cross-node. On a version conflict we recompute the
  # version and retry (the version is baked into the module name + bytecode, so
  # we must recompile rather than just re-store). Bounded to avoid a hot loop
  # under pathological contention.
  @version_conflict_max_attempts 3

  # Client API

  @doc """
  Starts the compilation supervisor.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts compilation for a tenant's pipelines.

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
    # Pipeline compilation is a licensed feature. Gate at this single choke point so
    # every caller (LiveView, MCP `compile_pipelines`, test controller) is covered —
    # interpreted pipeline evaluation stays free, only compilation is blocked.
    if Alternera.Licensing.feature_enabled?(:compiled_pipelines) do
      do_compile_tenant(tenant_id, opts)
    else
      Logger.warning(
        "Pipeline compilation blocked for tenant #{tenant_id}: :compiled_pipelines feature not enabled"
      )

      {:error, :feature_not_enabled}
    end
  end

  defp do_compile_tenant(tenant_id, opts) do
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
        {caller, _tag},
        state
      ) do
    # A synchronous compile runs in this process on the caller's behalf: in
    # the test build it takes the caller's `$callers` chain for the length of
    # the call, so the caller's SQL sandbox and `ScopedEnv` overrides reach
    # it (and the tasks it starts), and puts its own back after. A no-op
    # outside the test build (see `Alternera.ScopedEnv`).
    own = Process.get(:"$callers")
    Alternera.ScopedEnv.adopt_callers(Alternera.ScopedEnv.callers_of(caller))

    try do
      case start_compilation_sync(tenant_id, force, load_after_compile, compiler_options, state) do
        {:ok, new_state} ->
          {:reply, :ok, new_state}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    after
      if own, do: Process.put(:"$callers", own), else: Process.delete(:"$callers")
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
          compilation_time_us: status.compilation_time_us,
          error_message: status.error_message,
          pipelines_hash: status.pipelines_hash,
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
      # Run the compile job under the app's Task.Supervisor (temporary, so a
      # crash is not restarted — the :DOWN handler records the failure) instead
      # of a bare spawn_monitor: jobs are visible in the supervision tree and
      # terminated on shutdown rather than orphaned if this GenServer dies.
      # async_nolink (not start_child + Process.monitor) so the monitor is in
      # place before the task runs — a monitor attached after the fact could
      # deliver :DOWN with :noproc for an already-finished task, which the
      # :DOWN handler would misrecord as a failed compilation. The task never
      # sends the {ref, result} reply (it exits instead of returning), so the
      # only message this GenServer gets is the :DOWN.
      task =
        Task.Supervisor.async_nolink(Alternera.TaskSupervisor, fn ->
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
        pid: task.pid,
        ref: task.ref,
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

    under = built_under(tenant_id)

    with {:ok, _status} <- Storage.set_compiling(tenant_id),
         {:ok, pipelines} <- fetch_tenant_pipelines(tenant_id),
         {:ok, version} <-
           compile_and_store_with_retry(tenant_id, pipelines, live_build(compiler_options)),
         :ok <-
           activate_unless_released(
             tenant_id,
             version,
             {pipelines, under},
             load_after_compile,
             compiler_options
           ) do
      Logger.info("Successfully completed compilation for tenant #{tenant_id} version #{version}")

      # Broadcast compilation success
      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "pipelines:#{tenant_id}",
        {:compilation_completed, %{tenant_id: tenant_id, version: version, status: :success}}
      )

      :ok
    else
      {:error, reason} ->
        Logger.error("Compilation failed for tenant #{tenant_id}: #{inspect(reason)}")
        Storage.record_failed_compilation(tenant_id, "Compilation failed: #{inspect(reason)}")

        # Broadcast compilation failure
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          "pipelines:#{tenant_id}",
          {:compilation_completed, %{tenant_id: tenant_id, status: :failed, error: reason}}
        )

        {:error, reason}
    end
  end

  defp fetch_tenant_pipelines(tenant_id) do
    # What everyone gets: a compile never takes in an unreleased candidate.
    case Pipelines.Releases.live_pipelines(tenant_id) do
      {:ok, pipelines} ->
        # Convert to maps for compilation
        pipeline_maps = Enum.map(pipelines, &pipeline_to_map/1)
        {:ok, pipeline_maps}

      :error ->
        {:error, "Failed to fetch pipelines"}
    end
  end

  @doc """
  Compiles `pipelines` (stored pipelines, each at the revision it runs) into
  a new version of the tenant's compiled modules, stored and not made
  active: a named environment's set (`Pipelines.EnvironmentCompiles`).
  The version takes the next number, as a compile of the tenant's own set
  does, and leaves the tenant's compilation status alone, so its version
  pickers do not list it. `opts`: `:schemas` and `:api_versions`, what the
  steps read (`Compiler.compile_pipelines/3`), `:compiler_options`, and
  `:metadata`, kept with the version. `{:ok, version}` or `{:error, reason}`
  (logged).
  """
  @spec compile_set(String.t(), [map()], keyword()) :: {:ok, pos_integer()} | {:error, term()}
  def compile_set(tenant_id, pipelines, opts) do
    build = %{
      compiler_options: Keyword.get(opts, :compiler_options, %{}),
      compile: Keyword.take(opts, [:schemas, :api_versions]),
      metadata: Keyword.get(opts, :metadata, %{}),
      record_status?: false
    }

    case compile_and_store_with_retry(tenant_id, Enum.map(pipelines, &pipeline_to_map/1), build) do
      {:ok, version} ->
        {:ok, version}

      {:error, reason} ->
        Logger.error("Failed to compile a set of tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp live_build(compiler_options),
    do: %{compiler_options: compiler_options, compile: [], metadata: %{}, record_status?: true}

  defp pipeline_to_map(pipeline) do
    %{
      "id" => pipeline.id,
      # The saved state compiled: each execution of it records this.
      "revision" => pipeline.revision,
      "name" => pipeline.name,
      "host_pattern" => pipeline.host_pattern,
      "priority" => pipeline.priority,
      "enabled" => pipeline.enabled,
      "private" => pipeline.private,
      "conditions" => pipeline.conditions || [],
      "before" => pipeline.before || [],
      "implementation" => pipeline.implementation || [],
      "after" => pipeline.after || [],
      "on_error" => pipeline.on_error || [],
      "parameters" => pipeline.parameters || [],
      "context" => pipeline.context || [],
      "deadline_ms" => pipeline.deadline_ms,
      "body_max_bytes" => pipeline.body_max_bytes,
      "over_limit" => pipeline.over_limit,
      "failure_log_level" => pipeline.failure_log_level,
      "request_body_index" => pipeline.request_body_index,
      "response_body_index" => pipeline.response_body_index,
      "access_groups" => pipeline.access_groups,
      "access_clients" => pipeline.access_clients,
      "access_scopes" => pipeline.access_scopes
    }
  end

  # Allocate a version, compile, and store — retrying on a cross-node version
  # conflict (H6). Only a *store* failure whose version now exists (a concurrent
  # compile won the insert) is retried; get_next_version/compile failures and
  # genuine store failures (e.g. DB down) propagate unchanged. Returns
  # `{:ok, version}` for the version that was actually stored.
  defp compile_and_store_with_retry(tenant_id, pipelines, build, attempt \\ 1) do
    with {:ok, version} <- get_next_version(tenant_id),
         {:ok, compiled} <- compile_pipelines_with_timeout(tenant_id, pipelines, version, build) do
      case store_compiled_module(tenant_id, version, compiled, pipelines, build) do
        :ok ->
          {:ok, version}

        {:error, reason} ->
          if attempt < @version_conflict_max_attempts and version_taken?(tenant_id, version) do
            Logger.warning(
              "[compile] version #{version} for tenant #{tenant_id} was taken by a concurrent " <>
                "(cross-node) compile — retrying (attempt #{attempt}/#{@version_conflict_max_attempts})"
            )

            compile_and_store_with_retry(tenant_id, pipelines, build, attempt + 1)
          else
            {:error, reason}
          end
      end
    end
  end

  # Distinguishes the cross-node race (our version was taken by a winning
  # concurrent insert) from a genuine store failure: if a module for this
  # version now exists, our store failed because another node beat us to it.
  defp version_taken?(tenant_id, version) do
    match?({:ok, _module}, Storage.get_module(tenant_id, version))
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

  defp compile_pipelines_with_timeout(tenant_id, pipelines, version, build) do
    task =
      Task.async(fn ->
        # Include compiler options in the compilation
        options =
          [version: version, include_source: true, optimize: true]
          |> Keyword.put(:compiler_options, build.compiler_options)
          |> Keyword.merge(build.compile)

        # Use the pipelines compiler for optimized pattern matching
        Pipelines.Compiler.compile_pipelines(tenant_id, pipelines, options)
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

  defp store_compiled_module(tenant_id, version, compiled, pipelines, build) do
    compiler_options = build.compiler_options

    # Add compiler options to metadata, and the revision of every pipeline
    # compiled (id => revision): which saved states the version runs, kept
    # with the version row (the pruner deletes old ones), read by none of
    # the request path.
    metadata_with_options =
      compiled.metadata
      |> Map.put(:compiler_options, compiler_options)
      |> Map.put(:pipeline_revisions, Map.new(pipelines, &{&1["id"], &1["revision"]}))
      # The plugins pinned on or off when it was built: a node that boots with
      # other pins compiles the tenant again (`PluginSwitches.follow_pins/0`).
      |> Map.put(:plugin_pins, Pipelines.PluginSwitches.pins_signature())
      |> Map.merge(build.metadata)

    Logger.debug(
      "[store_compiled_module] tenant=#{tenant_id} version=#{version} compiler_options=#{inspect(compiler_options)} metadata_with_options=#{inspect(metadata_with_options)}"
    )

    with :ok <-
           Storage.store_bytecode(
             tenant_id,
             version,
             compiled.module_name,
             compiled.bytecode,
             compiled[:source],
             metadata_with_options
           ),
         {:ok, _status} <- record_status(tenant_id, version, compiled, build) do
      :ok
    else
      {:error, error} ->
        Logger.error("Failed to store compiled module for tenant #{tenant_id}: #{inspect(error)}")
        {:error, "Failed to store compiled module: #{inspect(error)}"}
    end
  end

  # The tenant's status records its own compiles; a named environment's
  # set is recorded on its activation (`Pipelines.EnvironmentCompiles`).
  defp record_status(tenant_id, version, compiled, %{record_status?: true}),
    do:
      Storage.record_successful_compilation(
        tenant_id,
        version,
        compiled.metadata.compilation_time_us
      )

  defp record_status(_tenant_id, _version, _compiled, %{record_status?: false}),
    do: {:ok, :not_recorded}

  # What decides a tenant's set beside what is stored: the plugins that are off,
  # and the pipelines a migration holds back.
  defp built_under(tenant_id),
    do:
      {Pipelines.PluginSwitches.fingerprint(tenant_id), Pipelines.MigrationUnit.holds(tenant_id)}

  # A release, a plugin turned on or off, or a migration's switch of who
  # answers, while this compile ran: what it
  # built is no longer what everyone gets, and the release's own compile was
  # refused as a second one for this tenant. So this one goes round again
  # from the new set.
  defp activate_unless_released(
         tenant_id,
         version,
         {pipelines, under},
         load_after_compile,
         options
       ) do
    if Pipelines.Releases.compiled_current?(tenant_id, pipelines) and
         built_under(tenant_id) == under do
      maybe_load_module(tenant_id, version, load_after_compile)
    else
      Logger.info(
        "Tenant #{tenant_id} released, switched or moved during compile; compiling again"
      )

      do_compile_tenant(tenant_id, load_after_compile, options)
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
