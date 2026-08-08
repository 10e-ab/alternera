defmodule ReactiveProxy.Testing.TestsStorage do
  @moduledoc """
  Handles persistence and retrieval of compiled BEAM bytecode for tests.

  This module provides a high-level interface for storing and retrieving compiled
  test modules in the database. It manages:

  - Storing BEAM bytecode and source code
  - Version management and cleanup
  - Compilation status tracking
  - Enable/disable toggle for compiled tests
  - Multi-tenant isolation

  ## Database Schema

  Uses the following Ash resources:
  - `ReactiveProxy.Testing.CompiledTestModule` - Stores bytecode and metadata
  - `ReactiveProxy.Testing.TestCompilationStatus` - Tracks compilation state

  ## Version Management

  Each tenant can have multiple compiled versions, with one optionally marked
  as active. Setting active_version to nil means "use interpreted tests".
  The compiled_enabled toggle allows quick disable without losing version selection.
  """

  require Logger
  alias ReactiveProxy.Testing.{CompiledTestModule, TestCompilationStatus}

  # ETS cache for compilation status - avoids DB query per request
  @compilation_status_cache :test_compilation_status_cache
  # 1 minute TTL
  @cache_ttl_ms 60_000

  @doc """
  Initialize ETS cache for compilation status.
  Should be called during application startup.
  """
  def init_cache do
    if :ets.whereis(@compilation_status_cache) == :undefined do
      :ets.new(@compilation_status_cache, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true}
      ])
    end

    :ok
  end

  @doc """
  Invalidate cached compilation status for a tenant.
  Call this when status changes.
  """
  def invalidate_cache(tenant_id) do
    if :ets.whereis(@compilation_status_cache) != :undefined do
      :ets.delete(@compilation_status_cache, tenant_id)
    end

    :ok
  end

  @doc """
  Stores compiled bytecode and metadata in the database.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `version` - Version number (integer)
  - `module_name` - Compiled module name (atom or string)
  - `bytecode` - BEAM bytecode (binary)
  - `source_code` - Optional source code (string)
  - `metadata` - Compilation metadata (map), should include :test_type

  ## Returns
  - `:ok` - Successfully stored
  - `{:error, reason}` - Storage failed
  """
  @spec store_bytecode(
          binary(),
          integer(),
          atom() | String.t(),
          binary(),
          String.t() | nil,
          map()
        ) ::
          :ok | {:error, term()}
  def store_bytecode(
        tenant_id,
        version,
        module_name,
        bytecode,
        source_code \\ nil,
        metadata \\ %{}
      ) do
    # Extract test_type from metadata
    test_type = Map.get(metadata, :test_type) || Map.get(metadata, "test_type") || :mock

    attrs = %{
      tenant_id: tenant_id,
      module_name: to_string(module_name),
      version: version,
      test_type: test_type,
      beam_bytecode: bytecode,
      source_code: source_code,
      metadata: metadata
    }

    case CompiledTestModule
         |> Ash.Changeset.for_create(:create, attrs)
         |> Ash.create(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, _module} ->
        Logger.info(
          "Successfully stored #{test_type} bytecode for tenant #{tenant_id} version #{version}"
        )

        :ok

      {:error, error} ->
        Logger.error(
          "Failed to store #{test_type} bytecode for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Retrieves bytecode for a specific tenant and version.

  ## Returns
  - `{:ok, bytecode}` - Successfully retrieved
  - `{:error, reason}` - Retrieval failed or not found
  """
  @spec get_bytecode(binary(), integer()) :: {:ok, binary()} | {:error, term()}
  def get_bytecode(tenant_id, version) do
    case CompiledTestModule.by_tenant_and_version(tenant_id, version,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.beam_bytecode}

      {:ok, []} ->
        Logger.warning("No compiled test module found for tenant #{tenant_id} version #{version}")
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get test bytecode for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Retrieves a compiled module record with all metadata.

  ## Returns
  - `{:ok, module}` - Successfully retrieved
  - `{:error, reason}` - Retrieval failed or not found
  """
  @spec get_module(binary(), integer()) :: {:ok, CompiledTestModule.t()} | {:error, term()}
  def get_module(tenant_id, version) do
    case CompiledTestModule.by_tenant_and_version(tenant_id, version,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get test module for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Lists all versions available for a tenant.

  ## Returns
  - `{:ok, [version]}` - List of version numbers
  - `{:error, reason}` - Query failed
  """
  @spec list_versions(binary()) :: {:ok, [integer()]} | {:error, term()}
  def list_versions(tenant_id) do
    case CompiledTestModule.versions_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, modules} ->
        versions = Enum.map(modules, & &1.version)
        {:ok, versions}

      {:error, error} ->
        Logger.error("Failed to list test versions for tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Gets the latest version number for a tenant.

  ## Returns
  - `{:ok, version}` - Latest version number
  - `{:ok, nil}` - No versions exist
  - `{:error, reason}` - Query failed
  """
  @spec get_latest_version(binary()) :: {:ok, integer() | nil} | {:error, term()}
  def get_latest_version(tenant_id) do
    case CompiledTestModule.latest_by_tenant(tenant_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.version}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Failed to get latest test version for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Deletes a specific version for a tenant.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `version` - Version number to delete

  ## Returns
  - `:ok` - Successfully deleted
  - `{:error, reason}` - Deletion failed
  """
  @spec delete_version(binary(), integer()) :: :ok | {:error, term()}
  def delete_version(tenant_id, version) do
    case get_module(tenant_id, version) do
      {:ok, module} ->
        case Ash.destroy(module, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
          :ok ->
            Logger.info("Deleted test version #{version} for tenant #{tenant_id}")
            # Update available_versions in compilation status
            update_available_versions(tenant_id)
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to delete test version #{version} for tenant #{tenant_id}: #{inspect(error)}"
            )

            {:error, error}
        end

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Cleans up old versions, keeping only the latest N versions.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `keep_count` - Number of versions to keep (default: 3)

  ## Returns
  - `{:ok, deleted_count}` - Number of versions deleted
  - `{:error, reason}` - Cleanup failed
  """
  @spec cleanup_old_versions(binary(), integer()) :: {:ok, integer()} | {:error, term()}
  def cleanup_old_versions(tenant_id, keep_count \\ 3) do
    case CompiledTestModule.cleanup_old_versions(tenant_id, keep_count,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, %{deleted_count: count}} ->
        Logger.info("Cleaned up #{count} old test versions for tenant #{tenant_id}")
        # Update available_versions in compilation status
        update_available_versions(tenant_id)
        {:ok, count}

      {:error, error} ->
        Logger.error(
          "Failed to cleanup old test versions for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp update_available_versions(tenant_id) do
    case list_versions(tenant_id) do
      {:ok, versions} ->
        update_compilation_status(tenant_id, %{available_versions: versions})

      _ ->
        :ok
    end
  end

  # Compilation Status Management

  @doc """
  Gets the compilation status for a tenant.
  Uses ETS cache to avoid DB query on every request.

  ## Returns
  - `{:ok, status}` - Compilation status record
  - `{:error, reason}` - Query failed or not found
  """
  @spec get_compilation_status(binary()) :: {:ok, TestCompilationStatus.t()} | {:error, term()}
  def get_compilation_status(tenant_id) do
    # Check ETS cache first
    case check_status_cache(tenant_id) do
      {:ok, _} = result -> result
      {:error, :not_found} = result -> result
      :miss -> fetch_and_cache_status(tenant_id)
    end
  end

  defp check_status_cache(tenant_id) do
    if :ets.whereis(@compilation_status_cache) == :undefined do
      :miss
    else
      case :ets.lookup(@compilation_status_cache, tenant_id) do
        [{^tenant_id, result, expiry}] ->
          if System.monotonic_time(:millisecond) < expiry do
            result
          else
            :ets.delete(@compilation_status_cache, tenant_id)
            :miss
          end

        [] ->
          :miss
      end
    end
  end

  defp fetch_and_cache_status(tenant_id) do
    result =
      case TestCompilationStatus.by_tenant(tenant_id,
             actor: ReactiveProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, [status]} ->
          {:ok, status}

        {:ok, []} ->
          {:error, :not_found}

        {:error, error} ->
          Logger.error(
            "Failed to get test compilation status for tenant #{tenant_id}: #{inspect(error)}"
          )

          {:error, error}
      end

    # Cache the result (including :not_found to avoid repeated DB queries)
    if :ets.whereis(@compilation_status_cache) != :undefined do
      expiry = System.monotonic_time(:millisecond) + @cache_ttl_ms
      :ets.insert(@compilation_status_cache, {tenant_id, result, expiry})
    end

    result
  end

  @doc """
  Gets or creates compilation status for a tenant.

  ## Returns
  - `{:ok, status}` - Compilation status record
  - `{:error, reason}` - Query/create failed
  """
  @spec get_or_create_compilation_status(binary()) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def get_or_create_compilation_status(tenant_id) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        {:ok, status}

      {:error, :not_found} ->
        TestCompilationStatus
        |> Ash.Changeset.for_create(:create, %{tenant_id: tenant_id})
        |> Ash.create(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Creates or updates compilation status for a tenant.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `attrs` - Status attributes map

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec update_compilation_status(binary(), map()) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def update_compilation_status(tenant_id, attrs) do
    # Invalidate cache before update
    invalidate_cache(tenant_id)

    result =
      case get_compilation_status(tenant_id) do
        {:ok, status} ->
          status
          |> Ash.Changeset.for_update(:update, attrs)
          |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, :not_found} ->
          # Create new status record
          create_attrs = Map.put(attrs, :tenant_id, tenant_id)

          TestCompilationStatus
          |> Ash.Changeset.for_create(:create, create_attrs)
          |> Ash.create(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    # Invalidate cache after update to ensure fresh data on next read
    invalidate_cache(tenant_id)
    result
  end

  @doc """
  Records a successful compilation.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `version` - Compiled version number
  - `tests_hash` - Hash of the compiled tests
  - `compilation_time_us` - Compilation duration in microseconds

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec record_successful_compilation(binary(), integer(), String.t() | nil, integer()) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def record_successful_compilation(tenant_id, version, tests_hash, compilation_time_us) do
    # Read fresh state for the read-modify-write of available_versions —
    # a cached status here would drop versions recorded since it was cached
    invalidate_cache(tenant_id)

    # Get current available versions and add the new one
    current_versions =
      case get_compilation_status(tenant_id) do
        {:ok, status} -> status.available_versions || []
        {:error, :not_found} -> []
        {:error, _} -> []
      end

    new_versions = Enum.uniq([version | current_versions]) |> Enum.sort(:desc)

    attrs = %{
      status: "compiled",
      compiled_at: DateTime.utc_now(),
      compilation_time_us: compilation_time_us,
      module_version: version,
      tests_hash: tests_hash,
      available_versions: new_versions,
      error_message: nil
    }

    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  Records a failed compilation.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `error_message` - Error description

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec record_failed_compilation(binary(), String.t()) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def record_failed_compilation(tenant_id, error_message) do
    attrs = %{
      status: "failed",
      error_message: error_message
    }

    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  Sets the active version for a tenant.

  Setting to nil means "use interpreted tests".

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_active_version(binary(), integer() | nil) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def set_active_version(tenant_id, version) do
    invalidate_cache(tenant_id)

    result =
      case get_compilation_status(tenant_id) do
        {:ok, status} ->
          status
          |> Ash.Changeset.for_update(:set_active_version, %{active_version: version})
          |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, error} ->
          {:error, error}
      end

    invalidate_cache(tenant_id)
    result
  end

  @doc """
  Gets the active version for a tenant.

  ## Returns
  - `{:ok, version}` - Active version number or nil
  - `{:error, reason}` - Query failed
  """
  @spec get_active_version(binary()) :: {:ok, integer() | nil} | {:error, term()}
  def get_active_version(tenant_id) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        {:ok, status.active_version}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Enables or disables compiled test execution.

  When disabled, the system uses interpreted matching regardless of active_version.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `enabled` - Boolean to enable/disable

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_compiled_enabled(binary(), boolean()) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def set_compiled_enabled(tenant_id, enabled) do
    invalidate_cache(tenant_id)

    result =
      case get_compilation_status(tenant_id) do
        {:ok, status} ->
          status
          |> Ash.Changeset.for_update(:set_compiled_enabled, %{compiled_enabled: enabled})
          |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, :not_found} ->
          # Create with the enabled setting
          TestCompilationStatus
          |> Ash.Changeset.for_create(:create, %{tenant_id: tenant_id, compiled_enabled: enabled})
          |> Ash.create(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_cache(tenant_id)
    result
  end

  @doc """
  Checks if compiled tests are enabled for a tenant.

  ## Returns
  - `{:ok, boolean}` - True if compiled tests are enabled
  - `{:error, reason}` - Query failed
  """
  @spec compiled_enabled?(binary()) :: {:ok, boolean()} | {:error, term()}
  def compiled_enabled?(tenant_id) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        {:ok, status.compiled_enabled}

      {:error, :not_found} ->
        # Default is enabled
        {:ok, true}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Checks if compiled tests should be used for a tenant.

  Returns true only if:
  1. compiled_enabled is true
  2. active_version is set (not nil)

  ## Returns
  - `{:ok, boolean}` - True if should use compiled tests
  - `{:error, reason}` - Query failed
  """
  @spec should_use_compiled?(binary()) :: {:ok, boolean()} | {:error, term()}
  def should_use_compiled?(tenant_id) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        {:ok, status.compiled_enabled && status.active_version != nil}

      {:error, :not_found} ->
        {:ok, false}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Checks if compilation is currently in progress for a tenant.

  ## Returns
  - `{:ok, boolean}` - True if compiling
  - `{:error, reason}` - Query failed
  """
  @spec compiling?(binary()) :: {:ok, boolean()} | {:error, term()}
  def compiling?(tenant_id) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        {:ok, status.status == "compiling"}

      {:error, :not_found} ->
        {:ok, false}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Sets the compilation status to "compiling".

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_compiling(binary()) :: {:ok, TestCompilationStatus.t()} | {:error, term()}
  def set_compiling(tenant_id) do
    attrs = %{
      status: "compiling",
      error_message: nil
    }

    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  Calculates a hash of the tests for change detection.

  ## Parameters
  - `tests` - List of test records

  ## Returns
  - String hash
  """
  @spec calculate_tests_hash([map()]) :: String.t()
  def calculate_tests_hash(tests) do
    tests
    |> Enum.map(fn test ->
      # Include relevant fields for hash (support both string and atom keys)
      %{
        id: test["id"] || test[:id],
        type: test["type"] || test[:type],
        enabled: test["enabled"] || test[:enabled],
        priority: test["priority"] || test[:priority],
        conditions: test["conditions"] || test[:conditions],
        updated_at: test["updated_at"] || test[:updated_at]
      }
    end)
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  # Test Type-Specific Functions

  @doc """
  Gets bytecode for a specific tenant, version, and test type.

  ## Returns
  - `{:ok, bytecode}` - Successfully retrieved
  - `{:error, reason}` - Retrieval failed or not found
  """
  @spec get_bytecode_by_type(binary(), integer(), atom()) :: {:ok, binary()} | {:error, term()}
  def get_bytecode_by_type(tenant_id, version, test_type) do
    case CompiledTestModule.by_tenant_version_and_type(tenant_id, version, test_type,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.beam_bytecode}

      {:ok, []} ->
        Logger.warning(
          "No compiled #{test_type} module found for tenant #{tenant_id} version #{version}"
        )

        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get #{test_type} bytecode for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Gets a compiled module record by tenant, version, and test type.

  ## Returns
  - `{:ok, module}` - Successfully retrieved
  - `{:error, reason}` - Retrieval failed or not found
  """
  @spec get_module_by_type(binary(), integer(), atom()) ::
          {:ok, CompiledTestModule.t()} | {:error, term()}
  def get_module_by_type(tenant_id, version, test_type) do
    case CompiledTestModule.by_tenant_version_and_type(tenant_id, version, test_type,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get #{test_type} module for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Lists all versions available for a tenant and test type.

  ## Returns
  - `{:ok, [version]}` - List of version numbers
  - `{:error, reason}` - Query failed
  """
  @spec list_versions_by_type(binary(), atom()) :: {:ok, [integer()]} | {:error, term()}
  def list_versions_by_type(tenant_id, test_type) do
    case CompiledTestModule.versions_by_tenant_and_type(tenant_id, test_type,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, modules} ->
        versions = Enum.map(modules, & &1.version)
        {:ok, versions}

      {:error, error} ->
        Logger.error(
          "Failed to list #{test_type} versions for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Lists compiled versions for a tenant and test type with display details.

  Returns one map per version (newest first) with `:version`, `:name` (the
  optional label given at compile time), `:tests_count`, `:include_disabled`,
  and `:inserted_at`. Bytecode and source are not loaded.
  """
  @spec list_version_details_by_type(binary(), atom()) :: {:ok, [map()]} | {:error, term()}
  def list_version_details_by_type(tenant_id, test_type) do
    query =
      CompiledTestModule
      |> Ash.Query.for_read(
        :versions_by_tenant_and_type,
        %{tenant_id: tenant_id, test_type: test_type},
        actor: ReactiveProxy.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:version, :metadata, :inserted_at])

    case Ash.read(query) do
      {:ok, modules} ->
        details =
          Enum.map(modules, fn module ->
            metadata = module.metadata || %{}

            %{
              version: module.version,
              name: Map.get(metadata, "name") || Map.get(metadata, :name),
              tests_count: Map.get(metadata, "tests_count") || Map.get(metadata, :tests_count),
              include_disabled:
                Map.get(metadata, "include_disabled", Map.get(metadata, :include_disabled, true)),
              inserted_at: module.inserted_at
            }
          end)

        {:ok, details}

      {:error, error} ->
        Logger.error(
          "Failed to list #{test_type} version details for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Gets the latest version number for a tenant and test type.

  ## Returns
  - `{:ok, version}` - Latest version number
  - `{:ok, nil}` - No versions exist
  - `{:error, reason}` - Query failed
  """
  @spec get_latest_version_by_type(binary(), atom()) :: {:ok, integer() | nil} | {:error, term()}
  def get_latest_version_by_type(tenant_id, test_type) do
    case CompiledTestModule.latest_by_tenant_and_type(tenant_id, test_type,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.version}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Failed to get latest #{test_type} version for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Deletes a specific version for a tenant and test type.

  ## Returns
  - `:ok` - Successfully deleted
  - `{:error, reason}` - Deletion failed
  """
  @spec delete_version_by_type(binary(), integer(), atom()) :: :ok | {:error, term()}
  def delete_version_by_type(tenant_id, version, test_type) do
    case get_module_by_type(tenant_id, version, test_type) do
      {:ok, module} ->
        case Ash.destroy(module, actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
          :ok ->
            Logger.info("Deleted #{test_type} version #{version} for tenant #{tenant_id}")
            update_available_versions_by_type(tenant_id, test_type)
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to delete #{test_type} version #{version} for tenant #{tenant_id}: #{inspect(error)}"
            )

            {:error, error}
        end

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Sets the active version for a tenant and test type.

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_active_version_by_type(binary(), atom(), integer() | nil) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def set_active_version_by_type(tenant_id, test_type, version) do
    # Read fresh state for the read-modify-write of the active_versions map —
    # a cached status here would clobber the other test type's activation
    invalidate_cache(tenant_id)

    result =
      case get_or_create_compilation_status(tenant_id) do
        {:ok, status} ->
          current_active_versions = status.active_versions || %{}
          type_key = to_string(test_type)

          new_active_versions =
            if version do
              Map.put(current_active_versions, type_key, version)
            else
              Map.delete(current_active_versions, type_key)
            end

          status
          |> Ash.Changeset.for_update(:update, %{active_versions: new_active_versions})
          |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_cache(tenant_id)
    result
  end

  @doc """
  Gets the active version for a tenant and test type.

  ## Returns
  - `{:ok, version}` - Active version number or nil
  - `{:error, reason}` - Query failed
  """
  @spec get_active_version_by_type(binary(), atom()) :: {:ok, integer() | nil} | {:error, term()}
  def get_active_version_by_type(tenant_id, test_type) do
    case get_compilation_status(tenant_id) do
      {:ok, status} ->
        active_versions = status.active_versions || %{}
        type_key = to_string(test_type)
        {:ok, Map.get(active_versions, type_key)}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Records a successful compilation for a specific test type.

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec record_successful_compilation_by_type(
          binary(),
          atom(),
          integer(),
          String.t() | nil,
          integer()
        ) ::
          {:ok, TestCompilationStatus.t()} | {:error, term()}
  def record_successful_compilation_by_type(
        tenant_id,
        test_type,
        version,
        tests_hash,
        compilation_time_us
      ) do
    # Read fresh state for the read-modify-write of available_versions_by_type —
    # a cached status here would clobber the other test type's recorded versions
    # (e.g. compiling mocks then spies dropped the new mock version)
    invalidate_cache(tenant_id)

    result =
      case get_or_create_compilation_status(tenant_id) do
        {:ok, status} ->
          type_key = to_string(test_type)

          # Update available versions by type
          current_versions_by_type = status.available_versions_by_type || %{}
          current_type_versions = Map.get(current_versions_by_type, type_key, [])
          new_type_versions = Enum.uniq([version | current_type_versions]) |> Enum.sort(:desc)

          new_versions_by_type = Map.put(current_versions_by_type, type_key, new_type_versions)

          attrs = %{
            status: "compiled",
            compiled_at: DateTime.utc_now(),
            compilation_time_us: compilation_time_us,
            module_version: version,
            tests_hash: tests_hash,
            available_versions_by_type: new_versions_by_type,
            error_message: nil
          }

          status
          |> Ash.Changeset.for_update(:update, attrs)
          |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_cache(tenant_id)
    result
  end

  defp update_available_versions_by_type(tenant_id, test_type) do
    case list_versions_by_type(tenant_id, test_type) do
      {:ok, versions} ->
        # Read fresh state for the read-modify-write of the per-type version map
        invalidate_cache(tenant_id)

        case get_compilation_status(tenant_id) do
          {:ok, status} ->
            type_key = to_string(test_type)
            current_versions_by_type = status.available_versions_by_type || %{}
            new_versions_by_type = Map.put(current_versions_by_type, type_key, versions)

            result =
              status
              |> Ash.Changeset.for_update(:update, %{
                available_versions_by_type: new_versions_by_type
              })
              |> Ash.update(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

            invalidate_cache(tenant_id)
            result

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end
end
