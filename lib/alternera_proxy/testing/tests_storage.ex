defmodule AlterneraProxy.Testing.TestsStorage do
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
  - `AlterneraProxy.Testing.CompiledTestModule` - Stores bytecode and metadata
  - `AlterneraProxy.Testing.TestCompilationStatus` - Tracks compilation state

  ## Version Management

  Each tenant can have multiple compiled versions per test type (mock/spy), with
  one optionally marked as active per type (the `active_versions` map). Clearing
  a type's active version means "use interpreted tests" for that type.
  The compiled_enabled toggle allows quick disable without losing version selection.
  """

  require Logger
  alias AlterneraProxy.Testing.{CompiledTestModule, TestCompilationStatus}
  alias AlterneraProxy.Testing.TestMatcher

  # ETS cache for compilation status - avoids DB query per request
  @compilation_status_cache :test_compilation_status_cache
  # 1 minute TTL
  @cache_ttl_ms 60_000
  # How long a failed read answers for: the stale status (or `:not_found`)
  # it had, re-armed for this long, or the failure itself when it had none.
  @failed_read_ttl_ms 5_000
  # How long a read may take when a stale status or a failed read stands
  # behind it: past it the read is given up and that answers.
  @fallback_read_ms 2_000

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
         |> Ash.create(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id) do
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
      :miss -> fetch_and_cache_status(tenant_id, nil, false)
      {:stale, stale} -> fetch_and_cache_status(tenant_id, stale, true)
      :failed_before -> fetch_and_cache_status(tenant_id, nil, true)
      # A query failure, from a cache entry written before only successes and
      # :not_found were cached. Without this clause it raised CaseClauseError,
      # which `H2HolderCodec.match_before_dispatch/3` rescues as a miss — so a
      # single failed read stopped every mock and spy for the tenant for the
      # cache's lifetime, and the "mock dispatch failed" warning that exists
      # for this case never ran.
      {:error, _reason} = result -> result
    end
  end

  defp cacheable_status?({:ok, _}), do: true
  defp cacheable_status?({:error, :not_found}), do: true
  defp cacheable_status?(_), do: false

  # A fresh row answers; an expired one stays in the table as the stale
  # answer a failed read falls back to (`fetch_and_cache_status/3`), and an
  # expired failure says the last read failed, so the next one is bounded.
  defp check_status_cache(tenant_id) do
    if :ets.whereis(@compilation_status_cache) == :undefined do
      :miss
    else
      case :ets.lookup(@compilation_status_cache, tenant_id) do
        [{^tenant_id, result, expiry}] ->
          cond do
            System.monotonic_time(:millisecond) < expiry -> result
            cacheable_status?(result) -> {:stale, result}
            true -> :failed_before
          end

        [] ->
          :miss
      end
    end
  end

  # `bounded?` when a stale status or a read that failed a moment ago stands
  # behind this one: with the database away a read waits out the pool's
  # queue (seconds), so it gets `@fallback_read_ms` and is then given up.
  defp fetch_and_cache_status(tenant_id, stale, bounded?) do
    read = fn ->
      TestCompilationStatus.by_tenant(tenant_id,
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant_id
      )
    end

    result =
      case if(bounded?, do: read_within(read), else: read.()) do
        {:ok, [status]} ->
          {:ok, status}

        {:ok, []} ->
          {:error, :not_found}

        {:error, error} ->
          Logger.error(
            "Failed to get test compilation status for tenant #{tenant_id}: #{inspect(error)}" <>
              if(stale, do: " — answering with the status cached before", else: "")
          )

          {:error, error}
      end

    # Cache a status, and :not_found too (a tenant that has never compiled is
    # the common case and must not query every request), for the TTL. A
    # query FAILURE says nothing about the tenant: the status cached before
    # answers for it, re-armed for a short while so an outage costs one read
    # per tenant every few seconds rather than two per request, and without
    # one the failure itself answers for that while (until 2026-11-02 it was
    # never cached, and every request paid the read).
    cache_status(tenant_id, result, stale)
  end

  defp read_within(read) do
    # The task catches what the read raises, so that a raising read answers
    # like a slow one instead of taking the linked request down with it.
    task =
      Task.async(fn ->
        try do
          read.()
        catch
          kind, reason -> {:caught, {kind, reason}}
        end
      end)

    case Task.yield(task, @fallback_read_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:caught, reason}} -> {:error, reason}
      {:ok, outcome} -> outcome
      {:exit, reason} -> {:error, {:exit, reason}}
      nil -> {:error, {:timeout, @fallback_read_ms}}
    end
  end

  defp cache_status(tenant_id, result, stale) do
    if :ets.whereis(@compilation_status_cache) != :undefined do
      now = System.monotonic_time(:millisecond)

      cond do
        cacheable_status?(result) ->
          :ets.insert(@compilation_status_cache, {tenant_id, result, now + @cache_ttl_ms})

        stale != nil ->
          :ets.insert(@compilation_status_cache, {tenant_id, stale, now + @failed_read_ttl_ms})

        true ->
          :ets.insert(@compilation_status_cache, {tenant_id, result, now + @failed_read_ttl_ms})
      end
    end

    if cacheable_status?(result) or stale == nil, do: result, else: stale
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
        |> Ash.create(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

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
          |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, :not_found} ->
          # Create new status record
          create_attrs = Map.put(attrs, :tenant_id, tenant_id)

          TestCompilationStatus
          |> Ash.Changeset.for_create(:create, create_attrs)
          |> Ash.create(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    # Invalidate cache after update to ensure fresh data on next read
    invalidate_cache(tenant_id)
    result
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
          |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, :not_found} ->
          # Create with the enabled setting
          TestCompilationStatus
          |> Ash.Changeset.for_create(:create, %{tenant_id: tenant_id, compiled_enabled: enabled})
          |> Ash.create(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_activation_caches(tenant_id)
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
           actor: AlterneraProxy.SystemActor.new(),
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
           actor: AlterneraProxy.SystemActor.new(),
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
           actor: AlterneraProxy.SystemActor.new(),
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
  `:runtime_toggling`, and `:inserted_at`. Bytecode and source are not loaded.
  """
  @spec list_version_details_by_type(binary(), atom()) :: {:ok, [map()]} | {:error, term()}
  def list_version_details_by_type(tenant_id, test_type) do
    query =
      CompiledTestModule
      |> Ash.Query.for_read(
        :versions_by_tenant_and_type,
        %{tenant_id: tenant_id, test_type: test_type},
        actor: AlterneraProxy.SystemActor.new(),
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
              runtime_toggling: metadata_runtime_toggling(metadata),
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
  Whether a compiled version honors runtime enable/disable toggling, from its
  stored metadata. Loads only the metadata column (no bytecode/source).
  Versions compiled before the `runtime_toggling` option default to true.

  ## Returns
  - `{:ok, boolean}` - Successfully determined
  - `{:error, reason}` - Version not found or query failed
  """
  @spec version_runtime_toggling?(binary(), integer(), atom()) ::
          {:ok, boolean()} | {:error, term()}
  def version_runtime_toggling?(tenant_id, version, test_type) do
    query =
      CompiledTestModule
      |> Ash.Query.for_read(
        :by_tenant_version_and_type,
        %{tenant_id: tenant_id, version: version, test_type: test_type},
        actor: AlterneraProxy.SystemActor.new(),
        tenant: tenant_id
      )
      |> Ash.Query.select([:metadata])

    case Ash.read(query) do
      {:ok, [module]} ->
        {:ok, metadata_runtime_toggling(module.metadata || %{})}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read #{test_type} version metadata for tenant #{tenant_id} " <>
            "version #{version}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # Metadata round-trips through JSONB, so keys may be strings or atoms.
  defp metadata_runtime_toggling(metadata) do
    Map.get(metadata, "runtime_toggling", Map.get(metadata, :runtime_toggling, true))
  end

  @doc """
  Whether the tenant's ACTIVE compiled version for `test_type` is static
  (compiled with `runtime_toggling: false`), meaning enable/disable toggles
  have no effect on compiled matching until a recompile.

  Returns `{:static, version}` when compiled matching is enabled and the
  active version is static; `:runtime_toggled` otherwise (including when
  there is no active version, or lookups fail — failures are logged by the
  underlying reads). UI surfaces use this to warn on toggle.
  """
  @spec active_version_static(binary(), atom()) :: {:static, integer()} | :runtime_toggled
  def active_version_static(tenant_id, test_type) do
    with {:ok, true} <- compiled_enabled?(tenant_id),
         {:ok, version} when is_integer(version) <-
           get_active_version_by_type(tenant_id, test_type),
         {:ok, false} <- version_runtime_toggling?(tenant_id, version, test_type) do
      {:static, version}
    else
      _ -> :runtime_toggled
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
           actor: AlterneraProxy.SystemActor.new(),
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
        case Ash.destroy(module, actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id) do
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
          |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_activation_caches(tenant_id)
    result
  end

  # Switching the active version (or turning compiled matching on/off) changes
  # which module answers, but TestMatcher's host no-match cache is keyed by the
  # request's version OVERRIDE — `:default` for ordinary traffic — not by the
  # active version. The key therefore does not move when the version does, and
  # a "this host has no tests" entry cached under the old version would keep
  # short-circuiting requests against the newly activated module until some
  # unrelated Test CRUD write happened to flush it.
  defp invalidate_activation_caches(tenant_id) do
    invalidate_cache(tenant_id)
    TestMatcher.invalidate_host_no_match_cache(tenant_id)
    :ok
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
            error_message: nil,
            # The compiler stamps the module with the same value; the status
            # keeps it so `needs_recompile?` can tell after an upgrade.
            semantics_version: AlterneraProxy.Matching.semantics_version()
          }

          status
          |> Ash.Changeset.for_update(:update, attrs)
          |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        {:error, error} ->
          {:error, error}
      end

    invalidate_cache(tenant_id)
    result
  end

  defp update_available_versions_by_type(tenant_id, test_type) do
    case list_versions_by_type(tenant_id, test_type) do
      {:ok, versions} -> put_available_versions_by_type(tenant_id, test_type, versions)
      _ -> :ok
    end
  end

  @doc """
  Writes `available_versions_by_type[test_type] = versions` on the compilation
  status (read-modify-write on a fresh row, cache invalidated before and
  after). Used after a version is deleted — single delete or
  `AlterneraProxy.CompiledVersionPruner` — so the version pickers stop listing
  dead versions. Logs and returns `{:error, _}` on failure.
  """
  @spec put_available_versions_by_type(binary(), atom(), [integer()]) ::
          {:ok, term()} | {:error, term()} | :ok
  def put_available_versions_by_type(tenant_id, test_type, versions) do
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
          |> Ash.update(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id)

        invalidate_cache(tenant_id)

        with {:error, error} <- result do
          Logger.error(
            "Failed to update available #{test_type} versions for tenant #{tenant_id}: #{inspect(error)}"
          )

          result
        end

      _ ->
        :ok
    end
  end
end
