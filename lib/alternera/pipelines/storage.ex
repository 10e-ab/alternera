defmodule Alternera.Pipelines.Storage do
  @moduledoc """
  Handles persistence and retrieval of compiled BEAM bytecode using Ash resources.

  This module provides a high-level interface for storing and retrieving compiled
  pipeline modules in the database. It manages:

  - Storing BEAM bytecode and source code
  - Version management and cleanup
  - Compilation status tracking
  - Multi-tenant isolation

  ## Database Schema

  Uses the following Ash resources:
  - `Alternera.Pipelines.CompiledModule` - Stores bytecode and metadata
  - `Alternera.Pipelines.CompilationStatus` - Tracks compilation state

  ## Version Management

  Each tenant can have multiple compiled versions, with one optionally marked
  as active. Setting active_version to nil means "use interpreted pipelines".
  """

  require Logger
  alias Alternera.Pipelines
  alias Alternera.Pipelines.CompilationStatus
  alias Alternera.Pipelines.CompiledModule

  @doc """
  Stores compiled bytecode and metadata in the database.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `version` - Version number (integer)
  - `module_name` - Compiled module name (atom)
  - `bytecode` - BEAM bytecode (binary)
  - `source_code` - Optional source code (string); one longer than
    `CompiledModule.max_source_length/0` is stored as nil, with a warning
  - `metadata` - Compilation metadata (map)

  ## Returns
  - `:ok` - Successfully stored
  - `{:error, reason}` - Storage failed
  """
  @spec store_bytecode(binary(), integer(), atom(), binary(), String.t() | nil, map()) ::
          :ok | {:error, term()}
  def store_bytecode(
        tenant_id,
        version,
        module_name,
        bytecode,
        source_code \\ nil,
        metadata \\ %{}
      ) do
    attrs = %{
      tenant_id: tenant_id,
      module_name: to_string(module_name),
      version: version,
      beam_bytecode: bytecode,
      source_code: storable_source(source_code, tenant_id, version),
      metadata: metadata
    }

    case CompiledModule.create_compiled_module(attrs,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, _module} ->
        Logger.info("Successfully stored bytecode for tenant #{tenant_id} version #{version}")
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to store bytecode for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # The source is only kept for the "download source" button, so a source
  # over the column's cap must not fail the compile: the version is stored
  # without it and the button says it is not available.
  defp storable_source(source, tenant_id, version) when is_binary(source) do
    length = String.length(source)

    if length > CompiledModule.max_source_length() do
      Logger.warning(
        "Compiled source for tenant #{tenant_id} version #{version} is #{length} characters, " <>
          "over the #{CompiledModule.max_source_length()} cap; storing the version without it"
      )

      nil
    else
      source
    end
  end

  defp storable_source(source, _tenant_id, _version), do: source

  @doc """
  Retrieves bytecode for a specific tenant and version.

  ## Returns
  - `{:ok, bytecode}` - Successfully retrieved
  - `{:error, reason}` - Retrieval failed or not found
  """
  @spec get_bytecode(binary(), integer()) :: {:ok, binary()} | {:error, term()}
  def get_bytecode(tenant_id, version) do
    case CompiledModule.get_module_by_version(tenant_id, version,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.beam_bytecode}

      {:ok, []} ->
        Logger.warning("No compiled module found for tenant #{tenant_id} version #{version}")
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get bytecode for tenant #{tenant_id} version #{version}: #{inspect(error)}"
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
  @spec get_module(binary(), integer()) :: {:ok, CompiledModule.t()} | {:error, term()}
  def get_module(tenant_id, version) do
    case CompiledModule.get_module_by_version(tenant_id, version,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get module for tenant #{tenant_id} version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Maps every compiled version of a tenant to its operator-supplied version
  name (versions compiled without a name are omitted).

  Reads `:version` and `:metadata` ONLY. The alternative — asking
  `get_module/2` for a name per version — loads the whole row including
  `:beam_bytecode`, so rendering a dropdown of N versions dragged N BEAM
  blobs (tens of KB each) out of the database to print N short strings.

  ## Returns
  - `{:ok, %{version => name}}`
  - `{:error, reason}` - Query failed
  """
  @spec list_version_names(binary()) :: {:ok, %{integer() => String.t()}} | {:error, term()}
  def list_version_names(tenant_id) do
    query =
      CompiledModule
      |> Ash.Query.for_read(:versions_by_tenant, %{tenant_id: tenant_id},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:version, :metadata])

    case Ash.read(query) do
      {:ok, modules} ->
        {:ok, Map.new(modules, &{&1.version, version_name_from_metadata(&1.metadata)})}

      {:error, error} ->
        Logger.error("Failed to list version names for tenant #{tenant_id}: #{inspect(error)}")

        {:error, error}
    end
  end

  defp version_name_from_metadata(metadata) when is_map(metadata) do
    options =
      Map.get(metadata, :compiler_options) || Map.get(metadata, "compiler_options", %{})

    name =
      if is_map(options) do
        Map.get(options, :version_name) || Map.get(options, "version_name")
      end

    if is_binary(name) and name != "", do: name
  end

  defp version_name_from_metadata(_metadata), do: nil

  @doc """
  The compiler options one compiled version was built with (`record_execution`,
  `record_exchanges`, `debug_mode`, `version_name`), as stored in its
  metadata; `%{}` when the metadata carries none.

  Reads `:version` and `:metadata` ONLY, like `list_version_names/1`: the
  status bar's badges ask for the selected version's options, and
  `get_module/2` would drag the version's `:beam_bytecode` out of the
  database to print three badges.

  ## Returns
  - `{:ok, options}`
  - `{:error, :not_found}` - No such version
  - `{:error, reason}` - Query failed
  """
  @spec version_compiler_options(binary(), integer()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def version_compiler_options(tenant_id, version) do
    query =
      CompiledModule
      |> Ash.Query.for_read(:by_tenant_and_version, %{tenant_id: tenant_id, version: version},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:version, :metadata])

    case Ash.read(query) do
      {:ok, [module]} ->
        {:ok, compiler_options_from_metadata(module.metadata)}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read compiler options of version #{version} for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  The plugin pins the tenant's active compiled version was built under
  (`PluginSwitches.pins_signature/0`): `{:ok, nil}` with no active version,
  `{:ok, []}` for one built before pins were recorded.
  """
  @spec active_version_plugin_pins(binary()) :: {:ok, [String.t()] | nil} | {:error, term()}
  def active_version_plugin_pins(tenant_id) do
    with {:ok, %{active_version: version}} when is_integer(version) <-
           get_compilation_status(tenant_id),
         {:ok, metadata} <- version_metadata(tenant_id, version) do
      {:ok, Map.get(metadata, :plugin_pins) || Map.get(metadata, "plugin_pins") || []}
    else
      {:ok, _no_active} -> {:ok, nil}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp version_metadata(tenant_id, version) do
    query =
      CompiledModule
      |> Ash.Query.for_read(:by_tenant_and_version, %{tenant_id: tenant_id, version: version},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:version, :metadata])

    case Ash.read(query) do
      {:ok, [module]} ->
        {:ok, if(is_map(module.metadata), do: module.metadata, else: %{})}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read metadata of version #{version} for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Metadata written through JSON comes back with string keys, metadata set
  # in-process with atoms; both spellings are read.
  defp compiler_options_from_metadata(metadata) when is_map(metadata) do
    options =
      Map.get(metadata, :compiler_options) || Map.get(metadata, "compiler_options", %{})

    if is_map(options), do: options, else: %{}
  end

  defp compiler_options_from_metadata(_metadata), do: %{}

  @doc """
  Gets the latest version number for a tenant.

  ## Returns
  - `{:ok, version}` - Latest version number
  - `{:ok, nil}` - No versions exist
  - `{:error, reason}` - Query failed
  """
  @spec get_latest_version(binary()) :: {:ok, integer() | nil} | {:error, term()}
  def get_latest_version(tenant_id) do
    case CompiledModule.get_latest_module(tenant_id,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        {:ok, module.version}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error("Failed to get latest version for tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Deletes a specific version for a tenant.

  ## Returns
  - `:ok` - Successfully deleted
  - `{:error, reason}` - Deletion failed
  """
  @spec delete_version(binary(), integer()) :: :ok | {:error, term()}
  def delete_version(tenant_id, version) do
    case CompiledModule.get_module_by_version(tenant_id, version,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [module]} ->
        case CompiledModule.delete_compiled_module(module,
               actor: Alternera.SystemActor.new(),
               tenant: tenant_id
             ) do
          :ok ->
            Logger.info("Successfully deleted version #{version} for tenant #{tenant_id}")
            # Update available_versions in compilation status
            update_available_versions_after_delete(tenant_id, version)
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to delete version #{version} for tenant #{tenant_id}: #{inspect(error)}"
            )

            {:error, error}
        end

      {:ok, []} ->
        Logger.warning("Version #{version} not found for tenant #{tenant_id}")
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to find version #{version} for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp update_available_versions_after_delete(tenant_id, deleted_version) do
    case CompilationStatus.get_compilation_status_by_tenant(tenant_id,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [status]} ->
        # Remove the deleted version from available_versions
        updated_versions = Enum.reject(status.available_versions || [], &(&1 == deleted_version))

        case CompilationStatus.update_compilation_status(
               status,
               %{available_versions: updated_versions},
               actor: Alternera.SystemActor.new(),
               tenant: tenant_id
             ) do
          {:ok, _} ->
            Logger.debug("Updated available_versions after deleting version #{deleted_version}")

          {:error, error} ->
            Logger.error("Failed to update available_versions: #{inspect(error)}")
        end

      _ ->
        :ok
    end
  end

  # Compilation Status Management

  @doc """
  Gets the compilation status for a tenant.

  ## Returns
  - `{:ok, status}` - Compilation status record
  - `{:error, reason}` - Query failed or not found
  """
  @spec get_compilation_status(binary()) :: {:ok, CompilationStatus.t()} | {:error, term()}
  def get_compilation_status(tenant_id) do
    case CompilationStatus.get_compilation_status_by_tenant(tenant_id,
           actor: Alternera.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, [status]} ->
        {:ok, status}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to get compilation status for tenant #{tenant_id}: #{inspect(error)}"
        )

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
          {:ok, CompilationStatus.t()} | {:error, term()}
  def update_compilation_status(tenant_id, attrs) do
    result =
      case get_compilation_status(tenant_id) do
        {:ok, status} ->
          case CompilationStatus.update_compilation_status(status, attrs,
                 actor: Alternera.SystemActor.new(),
                 tenant: tenant_id
               ) do
            {:ok, updated_status} ->
              {:ok, updated_status}

            {:error, error} ->
              Logger.error(
                "Failed to update compilation status for tenant #{tenant_id}: #{inspect(error)}"
              )

              {:error, error}
          end

        {:error, :not_found} ->
          # Create new status record
          create_attrs = Map.put(attrs, :tenant_id, tenant_id)

          case CompilationStatus.create_compilation_status(create_attrs,
                 actor: Alternera.SystemActor.new(),
                 tenant: tenant_id
               ) do
            {:ok, status} ->
              {:ok, status}

            {:error, error} ->
              Logger.error(
                "Failed to create compilation status for tenant #{tenant_id}: #{inspect(error)}"
              )

              {:error, error}
          end

        {:error, error} ->
          {:error, error}
      end

    # Refresh the cached evaluation mode when the status actually changed.
    # The :update action refreshes it itself (after_transaction), so this
    # mainly covers the create branch — but it must not run unconditionally:
    # a bare invalidate here would discard the entry the action just primed,
    # putting the compilation-status read back on the request path.
    case result do
      {:ok, _} -> Pipelines.Evaluator.refresh_eval_mode_cache(tenant_id)
      _ -> :ok
    end

    result
  end

  @doc """
  Records a successful compilation.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `version` - Compiled version number
  - `pipelines_hash` - Hash of the compiled pipelines
  - `compilation_time_us` - Compilation duration in microseconds

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec record_successful_compilation(binary(), integer(), integer()) ::
          {:ok, CompilationStatus.t()} | {:error, term()}
  def record_successful_compilation(tenant_id, version, compilation_time_us) do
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
      available_versions: new_versions,
      error_message: nil,
      # The compiler stamps the module with the same value; the status keeps
      # it so `needs_recompile?` can tell after an upgrade.
      semantics_version: Alternera.Matching.semantics_version()
    }

    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  Records a failed compilation.

  `compiled_at` and `compilation_time_us` describe the last SUCCESSFUL
  compile and are left alone: the failure is carried by `status` and
  `error_message`, and the versions already compiled keep serving.

  ## Parameters
  - `tenant_id` - UUID of the tenant
  - `error_message` - Error description

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec record_failed_compilation(binary(), String.t()) ::
          {:ok, CompilationStatus.t()} | {:error, term()}
  def record_failed_compilation(tenant_id, error_message) do
    attrs = %{
      status: "failed",
      error_message: error_message
    }

    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  When the compiled module for `version` was stored, or `{:error, :not_found}`.

  Selects only the timestamp so the version's bytecode stays in the
  database. The pipelines page compares a pipeline's `updated_at` against this to
  decide whether the ACTIVE version is stale, which `compiled_at` on the
  status cannot tell: that is the time of the latest compile, whichever
  version it produced.
  """
  @spec version_compiled_at(binary(), integer()) ::
          {:ok, DateTime.t()} | {:error, :not_found | term()}
  def version_compiled_at(tenant_id, version) do
    query =
      CompiledModule
      |> Ash.Query.for_read(:by_tenant_and_version, %{tenant_id: tenant_id, version: version},
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:version, :inserted_at])

    case Ash.read(query) do
      {:ok, [module]} ->
        {:ok, module.inserted_at}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read compiled version #{version} for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Sets the active version for a tenant.

  Setting to nil means "use interpreted pipelines".

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_active_version(binary(), integer() | nil) ::
          {:ok, CompilationStatus.t()} | {:error, term()}
  def set_active_version(tenant_id, version) do
    attrs = %{active_version: version}
    # Cache invalidation happens in update_compilation_status
    update_compilation_status(tenant_id, attrs)
  end

  @doc """
  Sets the compilation status to "compiling".

  ## Returns
  - `{:ok, status}` - Updated status record
  - `{:error, reason}` - Update failed
  """
  @spec set_compiling(binary()) :: {:ok, CompilationStatus.t()} | {:error, term()}
  def set_compiling(tenant_id) do
    attrs = %{
      status: "compiling",
      error_message: nil
    }

    update_compilation_status(tenant_id, attrs)
  end
end
