defmodule Alternera.Testing.Test do
  @moduledoc """
  Test resource for creating mocks and assertions for testing purposes.

  Supports both mock-style tests (return specific responses) and assertion-style tests
  (verify certain conditions are met). Can be created from existing requests or as
  standalone tests with custom conditions.
  """

  require Logger
  require Ash.Query
  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.StorageLimits
  alias Alternera.StorageUsage
  alias Alternera.Testing.TestFromExchange
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsRuntime

  # Threshold for storing bodies on disk vs inline (64KB)
  # Bodies larger than this are stored on disk to enable streaming
  @inline_threshold 64 * 1024

  # The vocabulary `:response_content_encoding` accepts, derived from the one
  # serve-time coding list in `Compression` plus `negotiate`, which is not a
  # coding but an instruction to pick one from the client's Accept-Encoding.
  # A STRING pattern, not a `~r//` literal: Spark's `:regex_as_mfa` takes a
  # binary, and OTP 28 forbids compiling a regex at compile time.
  @serve_time_encoding_list Enum.join(Compression.serve_time_encodings(), ", ")
  @serve_time_encoding_pattern "\\A(#{Enum.join(Compression.serve_time_encodings() ++ ["negotiate"], "|")})\\z"

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  # Common fields accepted by both create and update actions
  # Extracted to avoid duplication and ensure consistency
  @test_fields [
    :name,
    :description,
    :type,
    :enabled,
    :use_host_auth,
    :priority,
    :host_pattern,
    :conditions,
    :assertions,
    :response_delay_ms,
    :concurrency_limit,
    :queue_size,
    :queue_timeout_ms,
    :over_limit_status,
    :answer_over_pipeline,
    :request_headers,
    :query_params,
    :request_text_body,
    :request_binary_body,
    :request_body_file_path,
    :request_content_type,
    :request_body_size,
    :request_storage_type,
    :request_is_truncated,
    :status_code,
    :response_headers,
    :response_text_body,
    :response_binary_body,
    :response_body_file_path,
    :response_content_type,
    :response_content_encoding,
    :response_script,
    :response_body_size,
    :response_storage_type,
    :response_is_truncated,
    :response_time_us,
    :client_ip,
    :user_agent,
    :created_from_request_id,
    :last_staleness_check_at,
    :update_available,
    :last_updated_from_exchange_id,
    :labels,
    :similarity_config,
    :url_pattern_config,
    :ignored_diff_patterns,
    # Request test fields
    :target_url,
    :target_method,
    :timeout_ms,
    :cron_schedule,
    :schedule_enabled,
    :environment_id,
    :last_executed_at,
    :last_execution_status,
    # Snapshot fields
    :source_exchange_snapshot,
    :source_exchange_snapshot_at
  ]

  postgres do
    table "tests"
    repo Alternera.Repo
  end

  json_api do
    # A filter or a sort runs on the stored values, before `MaskApiResults`
    # masks them, so which rows come back would tell a reader who sees them
    # masked whether a secret contains what they guessed. `HttpExchange` is
    # closed the same way.
    derive_filter? false
    derive_sort? false
    type "test"

    routes do
      base "/tenants/:tenant_id/tests"
      get :api_get
      post :create
      patch :update
      delete :destroy
      # `derive_sort? false` above does not reach the route: ash_json_api reads
      # the resource option under the key `:derive_sort`, so it is set here too.
      index :api_read, derive_sort?: false
      post :create_from_exchange, route: "/from-exchange"
    end
  end

  paper_trail do
    change_tracking_mode(:changes_only)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    metadata :api_key_name, :string, allow_nil?: true

    version_extensions(
      extensions: [AshJsonApi.Resource],
      authorizers: [Ash.Policy.Authorizer]
    )

    mixin(
      {Alternera.PaperTrail.VersionJsonApi, :build,
       [
         [
           type: "test-version",
           base: "/tenants/:tenant_id/test-versions",
           table: "tests_versions",
           prepare: Alternera.Testing.Preparations.MaskVersionChanges
         ]
       ]}
    )

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_actions([:record_staleness_state])

    ignore_attributes([
      :inserted_at,
      :updated_at,
      :last_staleness_check_at,
      :last_executed_at,
      :last_execution_status,
      :update_available,
      :last_updated_from_exchange_id,
      :source_exchange_snapshot,
      :source_exchange_snapshot_at
    ])
  end

  code_interface do
    domain Alternera.Testing
    define :create
    define :update
    define :record_staleness_state
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      require_atomic? false

      # Invalidate test matcher caches after deletion (after_transaction to avoid
      # race where a concurrent reader repopulates the cache before the commit)
      change after_transaction(fn
               changeset, {:ok, record}, _context ->
                 # A compiled module's clauses still contain this id, and the
                 # enabled overlay only ever held rows for EXISTING tests — so
                 # without this a compiled tenant keeps serving a deleted mock
                 # inline, with no DB read that could fail closed.
                 _ =
                   TestsRuntime.set_test_enabled(hook_tenant(changeset, record), record.id, false)

                 refresh_matcher_after_write(changeset, record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)

      change after_transaction(fn changeset, result, _context ->
               release_destroyed_body_file(changeset, result)
             end)

      change {Alternera.Testing.Changes.BroadcastTestChange, []}

      # Its live-editing draft goes with it.
      change {Alternera.Pipelines.Changes.DiscardEditingDraft, kind: :test}

      # Last: what the JSON:API answers with. See the module.
      change Alternera.Testing.Changes.MaskApiResult
    end

    create :create do
      primary? true
      accept [:tenant_id | @test_fields]

      # A caller who reads this tenant's tests masked (JSON:API, MCP) must not
      # be able to write the mask token back as a literal value — restore it
      # to the stored value, or refuse, before anything below reads the
      # incoming response/condition data. See TestMasking.restore/3. A no-op
      # for a caller who reads unmasked, and harmless for the internal
      # (system-actor) writers that never send the mask token.
      change {Alternera.Testing.Changes.RestoreMaskedWrites, []}

      # "*" and the other any-host spellings are stored as nil.
      change {Alternera.Testing.Changes.NormalizeHostPattern, []}

      # Automatically store large response bodies to disk and set storage type
      change fn changeset, _context ->
        changeset = maybe_store_large_response_body_to_file(changeset)

        cond do
          # If storage_type is already set (including by file storage above), don't override
          Ash.Changeset.get_attribute(changeset, :response_storage_type) ->
            changeset

          # If response_text_body is provided, set storage_type to :inline_text
          Ash.Changeset.get_attribute(changeset, :response_text_body) ->
            Ash.Changeset.change_attribute(changeset, :response_storage_type, :inline_text)

          # If response_binary_body is provided, set storage_type to :inline_binary
          Ash.Changeset.get_attribute(changeset, :response_binary_body) ->
            Ash.Changeset.change_attribute(changeset, :response_storage_type, :inline_binary)

          # If response_body_file_path is provided, set storage_type to :file
          Ash.Changeset.get_attribute(changeset, :response_body_file_path) ->
            Ash.Changeset.change_attribute(changeset, :response_storage_type, :file)

          true ->
            changeset
        end
      end

      # Invalidate test matcher caches after creation (after_transaction to avoid
      # race where a concurrent reader repopulates the cache before the commit)
      change after_transaction(fn
               changeset, {:ok, record}, _context ->
                 refresh_matcher_after_write(changeset, record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)

      change {Alternera.Testing.Changes.BroadcastTestChange, []}

      # Last: what the JSON:API answers with. See the module.
      change Alternera.Testing.Changes.MaskApiResult
    end

    update :update do
      primary? true
      require_atomic? false
      accept @test_fields

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The test's updated_at as you last read it; the update is refused if the test changed since."
      end

      validate Alternera.Testing.Validations.ExpectedUpdatedAt

      change {Alternera.Editing.RecheckUpdatedAt,
              validation: Alternera.Testing.Validations.ExpectedUpdatedAt}

      # See the :create action above — restore a masked-read caller's mask
      # token before anything else reads the incoming values.
      change {Alternera.Testing.Changes.RestoreMaskedWrites, []}

      # "*" and the other any-host spellings are stored as nil.
      change {Alternera.Testing.Changes.NormalizeHostPattern, []}

      # Automatically store large response bodies to disk and set storage type
      change fn changeset, _context ->
        changeset = maybe_store_large_response_body_to_file(changeset)

        cond do
          # If storage_type is being explicitly set, don't override
          Ash.Changeset.changing_attribute?(changeset, :response_storage_type) ->
            changeset

          # If response_text_body is being changed, set storage_type to :inline_text
          Ash.Changeset.changing_attribute?(changeset, :response_text_body) ->
            changeset
            |> Ash.Changeset.change_attribute(:response_storage_type, :inline_text)
            |> drop_stale_body_file_path(:response_text_body)

          # If response_binary_body is being changed, set storage_type to :inline_binary
          Ash.Changeset.changing_attribute?(changeset, :response_binary_body) ->
            changeset
            |> Ash.Changeset.change_attribute(:response_storage_type, :inline_binary)
            |> drop_stale_body_file_path(:response_binary_body)

          # If response_body_file_path is being changed, set storage_type to :file
          Ash.Changeset.changing_attribute?(changeset, :response_body_file_path) ->
            Ash.Changeset.change_attribute(changeset, :response_storage_type, :file)

          true ->
            changeset
        end
      end

      # A rule written during review must retire the candidates it already
      # covers, not leave them pending for someone to open and watch resolve.
      change {Alternera.Testing.Changes.SweepCoveredCandidates, scope: :test}

      change after_transaction(fn changeset, result, _context ->
               release_superseded_body_file(changeset, result)
             end)

      # Invalidate test matcher caches after update (after_transaction to avoid
      # race where a concurrent reader repopulates the cache before the commit)
      change after_transaction(fn
               changeset, {:ok, record}, _context ->
                 push_enabled_overlay(changeset, record)
                 refresh_matcher_after_write(changeset, record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)

      change {Alternera.Testing.Changes.BroadcastTestChange, []}

      # Last: what the JSON:API answers with. See the module.
      change Alternera.Testing.Changes.MaskApiResult
    end

    read :list_by_priority do
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end

    read :list_enabled do
      filter expr(enabled == true)
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end

    read :api_read do
      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, inserted_at: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, default_limit: 100, max_page_size: 1000

      # JSON:API only: masks the response for a caller who may not see the
      # tenant's recorded values unmasked. The internal :read action below
      # stays raw for the web test editor, which needs the real values.
      prepare Alternera.Testing.Preparations.MaskApiResults
    end

    read :api_get do
      description "One test, masked for a caller who may not see recorded values unmasked."

      prepare Alternera.Testing.Preparations.MaskApiResults
    end

    create :create_from_exchange do
      description "Create a test from an existing HTTP exchange"

      argument :exchange_id, :uuid do
        allow_nil? false
        description "UUID of the HTTP exchange to create test from"
      end

      argument :type, :atom do
        allow_nil? false
        constraints one_of: [:mock, :spy, :probe]
        description "Type of test to create: mock, spy, or probe"
      end

      argument :name, :string do
        description "Optional custom name for the test"
      end

      argument :enabled, :boolean do
        default true
        description "Whether this test is active"
      end

      argument :priority, :integer do
        default 100
        description "Priority for test ordering"
      end

      change fn changeset, context ->
        exchange_id = Ash.Changeset.get_argument(changeset, :exchange_id)
        type = Ash.Changeset.get_argument(changeset, :type)
        custom_name = Ash.Changeset.get_argument(changeset, :name)
        enabled = Ash.Changeset.get_argument(changeset, :enabled)
        priority = Ash.Changeset.get_argument(changeset, :priority)

        tenant_id = context.tenant

        # Fetch the exchange
        case Ash.get(Alternera.Proxy.HttpExchange, exchange_id,
               actor: Alternera.SystemActor.new(),
               tenant: tenant_id
             ) do
          {:ok, nil} ->
            Ash.Changeset.add_error(changeset, field: :exchange_id, message: "Exchange not found")

          {:ok, exchange} ->
            cond do
              # Feature 038: an aborted exchange is not what the endpoint serves.
              not TestFromExchange.completed?(exchange) ->
                Ash.Changeset.add_error(changeset,
                  field: :exchange_id,
                  message: TestFromExchange.not_completed_message(exchange)
                )

              (type == :mock and exchange.status_code) &&
                  not TestFromExchange.mockable_status?(exchange) ->
                Ash.Changeset.add_error(changeset,
                  field: :exchange_id,
                  message: TestFromExchange.not_mockable_status_message(exchange)
                )

              exchange.status_code ->
                exchange
                |> TestFromExchange.params(type, tenant_id,
                  name: custom_name,
                  enabled: enabled,
                  priority: priority
                )
                |> Enum.reduce(changeset, fn {attribute, value}, changeset ->
                  Ash.Changeset.change_attribute(changeset, attribute, value)
                end)

              true ->
                Ash.Changeset.add_error(changeset,
                  field: :exchange_id,
                  message: "Exchange has no response yet"
                )
            end

          {:error, _} ->
            Ash.Changeset.add_error(changeset, field: :exchange_id, message: "Exchange not found")
        end
      end

      # Invalidate test matcher caches after creation (after_transaction to avoid
      # race where a concurrent reader repopulates the cache before the commit)
      change after_transaction(fn
               changeset, {:ok, record}, _context ->
                 refresh_matcher_after_write(changeset, record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)

      change {Alternera.Testing.Changes.BroadcastTestChange, []}

      # Last: what the JSON:API answers with. See the module.
      change Alternera.Testing.Changes.MaskApiResult
    end

    # Housekeeping writes: the staleness scan's own bookkeeping and the badge
    # that follows the pending-candidate count. Both attributes are
    # paper-trail-ignored, so routing them through `:update` produced a version
    # row per write whose recorded `changes` was empty — the scan did nothing
    # but grow `tests_versions` with contentless rows, which then show up in
    # the test's version history and on the `test-versions` route. `:update`'s
    # remaining hooks have nothing to do here either: no body is being written,
    # and neither attribute takes part in matching, so the matcher caches and
    # tenant flags do not need refreshing. (The candidate sweep was already
    # inert — it is gated on `ignored_diff_patterns` changing.)
    update :record_staleness_state do
      description "Record a staleness check's timestamp and update-available badge"
      accept [:last_staleness_check_at, :update_available]
      require_atomic? false
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (test execution, matching, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # While probes are off, existing probes are invisible to every user-facing
    # reader (the UI, JSON:API, MCP, super admins included): a read filter,
    # not a refusal. The system actor above still sees them.
    policy action_type(:read) do
      authorize_if {Alternera.Policies.FeatureFlagEnabled, flag: :probes_enabled, log?: false}

      authorize_if expr(type != :probe)
    end

    # Probes are an unfinished feature behind `Features.probes_enabled?/0`.
    # Ahead of the super-admin bypass so no user-facing actor — JSON:API,
    # MCP, the editor — can create a probe, or turn a test into one, while
    # the flag is off. The system actor above stays exempt.
    policy [action_type([:create, :update]), {Alternera.Policies.WritesProbeType, []}] do
      forbid_unless {Alternera.Policies.FeatureFlagEnabled, flag: :probes_enabled}
      authorize_if always()
    end

    # Super admins can manage all tests — licensed check, not the bare
    # `is_super_admin` flag (see Alternera.Proxy.HttpExchange for why).
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Every create action (`:create`, `:create_from_exchange`) needs the role
    # update and destroy need. A mock serves its stored response unmasked and
    # answers the tenant's live traffic, so a role that reads recorded traffic
    # masked must not be able to make one. An API-key actor needs that
    # effective role, a session actor an enabled membership with it; the
    # membership is read by a check because the record, and so
    # `tenant.memberships`, does not exist on create.
    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    # Tenant admins and developers can update/destroy tests in their tenant
    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    # Log viewers can read tests in their tenant
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  changes do
    change Alternera.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]
  end

  @doc false
  # `tests.user_agent`, `request_content_type` and `response_content_type` are
  # varchar(255) (the 2025-09-21 create-table migration used `add :_, :string`;
  # the resource snapshot says `text`, so codegen never notices the drift), while
  # the values are copied verbatim from an exchange, where the same columns are
  # `text`. Anything longer failed the whole insert with 22001 and the test was
  # silently never created.
  #
  # The meaning of all three is in the PREFIX — a user-agent product token, or
  # `application/json;odata.metadata=minimal` — so a tail cut is the right shape
  # here. `name` is NOT capped: it is the mock's identity and its column is text.
  @varchar_limit 255

  def cap_metadata(value) when is_binary(value), do: String.slice(value, 0, @varchar_limit)
  def cap_metadata(value), do: value

  # Every write hook derives the tenant from the CHANGESET, never from
  # `record.tenant_id`: the record is whatever the caller selected, and a list
  # view's narrow select leaves `tenant_id` as `%Ash.NotLoaded{}` — which is
  # exactly how the tree view's bulk enable/disable/delete came to invalidate
  # nothing while the proxy kept serving a stale test list. Ash guarantees the
  # tenant on the changeset for this attribute-multitenant resource, on single
  # and bulk paths alike. The record is only a fallback.
  defp hook_tenant(changeset, record) do
    cond do
      is_binary(changeset.to_tenant) -> changeset.to_tenant
      is_binary(changeset.tenant) -> changeset.tenant
      is_binary(record.tenant_id) -> record.tenant_id
      true -> nil
    end
  end

  # The one place a Test write refreshes the proxy's view of the tenant's tests.
  #
  # A bulk caller that will refresh ONCE after the whole batch passes
  # `context: %{matcher_refresh: :deferred}`; per-record refreshes there would
  # cost a full-tenant read (with bodies) plus a tenant UPDATE per row. The
  # enabled overlay push in `:update`/`:destroy` is NOT deferred — it is per
  # test by nature and cheap.
  defp refresh_matcher_after_write(changeset, record) do
    if changeset.context[:matcher_refresh] == :deferred do
      :ok
    else
      tenant = hook_tenant(changeset, record)
      TestMatcher.invalidate_for_tenant(tenant)
    end
  end

  # Compiled modules read enabled state from the runtime's ETS overlay, not the
  # DB, so any writer that changes `enabled` — MCP, JSON:API, the importer, a
  # scenario step, the editor — must push it there or a compiled tenant keeps
  # the old value until the next module load. Reading the NEW value off the
  # changeset means this works whatever the caller selected.
  defp push_enabled_overlay(changeset, record) do
    if Ash.Changeset.changing_attribute?(changeset, :enabled) do
      enabled = Ash.Changeset.get_attribute(changeset, :enabled)

      if is_boolean(enabled) do
        _ = TestsRuntime.set_test_enabled(hook_tenant(changeset, record), record.id, enabled)
      end
    end

    :ok
  end

  # Two independent normalizations of a mock's response body:
  #
  #   1. an inline body over the threshold is spilled to disk, and
  #   2. a file path that points OUTSIDE this mock's own storage directory
  #      (chiefly `AutoMockCreator` copying an http_exchange's body file) is
  #      copied in, so the mock owns its bytes.
  #
  # (2) matters because exchange body files live under the partitioned
  # `tenants/<id>/body_storage/<date>/` tree that `Partition.FileCleanup`
  # deletes wholesale on the retention schedule. A mock that merely
  # REFERENCED one kept working until retention ran and then started serving
  # an empty body — with no error anywhere, since the path is still inside
  # the storage root and only the file is gone.
  defp maybe_store_large_response_body_to_file(changeset) do
    changeset
    |> spill_large_inline_response_body()
    |> adopt_foreign_response_body_file()
  end

  # Copy a newly-supplied body file into this mock's own directory. Only a
  # CHANGING path is considered — same rationale as `validate_body_file_paths/1`:
  # re-adopting the persisted value on every unrelated edit would copy the file
  # again on each `enabled` toggle.
  defp adopt_foreign_response_body_file(changeset) do
    path = Ash.Changeset.get_attribute(changeset, :response_body_file_path)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    with true <- Ash.Changeset.changing_attribute?(changeset, :response_body_file_path),
         true <- is_binary(path) and path != "",
         false <- owned_body_file?(path, tenant_id),
         true <- BodyStorage.within_tenant_storage?(path, tenant_id) do
      copy_body_file_into_mock_storage(changeset, path, tenant_id)
    else
      _ -> changeset
    end
  end

  defp owned_body_file?(path, tenant_id) do
    Path.expand(Path.dirname(path)) == Path.expand(mock_body_dir(tenant_id))
  end

  defp copy_body_file_into_mock_storage(changeset, source_path, tenant_id) do
    destination = mock_body_file_path(tenant_id)

    case File.stat(source_path) do
      {:ok, %File.Stat{size: size}} ->
        changeset
        |> Ash.Changeset.change_attribute(:response_body_file_path, destination)
        |> Ash.Changeset.change_attribute(:response_body_size, size)
        |> Ash.Changeset.change_attribute(:response_storage_type, :file)
        |> with_new_body_file(
          destination,
          tenant_id,
          &adopt(&1, source_path, destination, tenant_id)
        )

      # Keep the original path.
      {:error, reason} ->
        Logger.error("Mock response body #{source_path} cannot be read: #{inspect(reason)}")
        changeset
    end
  end

  defp adopt(changeset, source_path, destination, tenant_id) do
    case import_body_file(source_path, destination, tenant_id) do
      {:ok, _stored} ->
        changeset

      {:error, {:no_room, message}} ->
        Ash.Changeset.add_error(changeset, field: :response_body_file_path, message: message)

      # Logged by import_body_file/3; keep the original path.
      {:error, _reason} ->
        Ash.Changeset.force_change_attribute(changeset, :response_body_file_path, source_path)
    end
  end

  @doc """
  Copy a file from outside this mock's storage directory (an exchange body
  file, or an editor upload living in LiveView's temp dir) into the tenant's
  mock body directory, so the mock owns its bytes.

  Callers save the returned path as `response_body_file_path`; it is already
  owned, so `adopt_foreign_response_body_file/1` leaves it alone.

  The source is linked where it can be: it is never written to again, so a
  second name for it is a copy that takes no space, however many mocks answer
  with one recorded body, and it stays when retention removes the first. One
  on another filesystem (an upload's temp file) is copied: `File.cp/2`
  streams, as a mock body can be tens of MB and must not be read into memory.

  Refused with `{:no_room, message}` when the tenant's limit on body files is
  reached or the disk is low (`StorageUsage.claim/2`).
  """
  @spec import_response_body_file(Path.t(), String.t() | nil) ::
          {:ok, %{path: Path.t(), size: non_neg_integer()}} | {:error, term()}
  def import_response_body_file(source_path, tenant_id) when is_binary(source_path),
    do: import_body_file(source_path, mock_body_file_path(tenant_id), tenant_id)

  defp import_body_file(source_path, destination, tenant_id) do
    with {:ok, %File.Stat{size: size}} <- File.stat(source_path),
         :ok <- claim_room(tenant_id, size),
         :ok <- File.mkdir_p(Path.dirname(destination)),
         :ok <- link_or_copy(source_path, destination, tenant_id, size) do
      {:ok, %{path: destination, size: size}}
    else
      {:error, {:no_room, _message}} = refused ->
        refused

      {:error, reason} ->
        Logger.error(
          "Failed to copy mock response body #{source_path} -> #{destination}: " <>
            inspect(reason)
        )

        {:error, reason}
    end
  end

  # A link to one of the tenant's own files takes no space, so its claim goes
  # back. An upload's temp file is not one: its name goes, and the bytes stay
  # under the mock's.
  defp link_or_copy(source, destination, tenant_id, size) do
    case File.ln(source, destination) do
      :ok ->
        if BodyStorage.within_tenant_storage?(source, tenant_id),
          do: StorageUsage.release(tenant_id, size),
          else: :ok

      {:error, _another_filesystem} ->
        with {:error, reason} <- File.cp(source, destination) do
          StorageUsage.release(tenant_id, size)
          {:error, reason}
        end
    end
  end

  defp claim_room(tenant_id, bytes) do
    case StorageUsage.claim(tenant_id, bytes) do
      :ok ->
        :ok

      {:error, :tenant_full} ->
        limit = StorageLimits.max_bytes(tenant_id, :recorded_files)

        {:error,
         {:no_room,
          "does not fit: the tenant's stored body files may take " <>
            "#{StorageLimits.said(limit)} in all"}}

      {:error, :disk_low} ->
        {:error, {:no_room, "cannot be stored now: the server's disk is almost full"}}
    end
  end

  # An inline body over the threshold is written to disk so the mock streams
  # it instead of holding it in the row (and in the compiled module — the
  # compiler inlines every inline column as a literal). Text and binary
  # bodies both spill: the importer rehydrates a non-UTF-8 `body_ref` into
  # `response_binary_body`, and before this covered binary a 30 MB PDF body
  # round-tripped export → import into a 30 MB bytea column.
  defp spill_large_inline_response_body(changeset) do
    changeset
    |> spill_large_inline_body(:response_text_body)
    |> spill_large_inline_body(:response_binary_body)
  end

  defp spill_large_inline_body(changeset, attribute) do
    body = Ash.Changeset.get_attribute(changeset, attribute)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    cond do
      # No concrete body to evaluate — nil, empty, or an unloaded attribute
      # (`%Ash.NotLoaded{}`) when the record was fetched with a restricted
      # `select`. `byte_size/1` would raise on NotLoaded, so guard on
      # `is_binary/1` before measuring.
      not is_binary(body) or body == "" ->
        changeset

      # Body is under threshold - keep inline
      byte_size(body) <= @inline_threshold ->
        changeset

      # Body exceeds threshold - store to file
      true ->
        file_path = mock_body_file_path(tenant_id)

        changeset
        |> Ash.Changeset.change_attribute(:response_body_file_path, file_path)
        |> Ash.Changeset.change_attribute(:response_body_size, byte_size(body))
        |> Ash.Changeset.change_attribute(:response_storage_type, :file)
        |> Ash.Changeset.change_attribute(attribute, nil)
        |> with_new_body_file(
          file_path,
          tenant_id,
          &spill(&1, attribute, body, tenant_id, file_path)
        )
    end
  end

  defp spill(changeset, attribute, body, tenant_id, file_path) do
    case write_body_file(file_path, body, tenant_id) do
      :ok ->
        changeset

      {:error, {:no_room, message}} ->
        Ash.Changeset.add_error(changeset, field: attribute, message: message)

      {:error, reason} ->
        Logger.error(
          "Failed to store large #{attribute} to file: #{inspect(reason)}. Keeping inline."
        )

        Ash.Changeset.force_change_attributes(changeset, %{
          attribute => body,
          response_body_file_path: nil,
          response_storage_type:
            if(attribute == :response_text_body, do: :inline_text, else: :inline_binary)
        })
    end
  end

  # The new file is written when the row is about to be, by `write`, and
  # removed when the row is not written. So a changeset that a validation or
  # a policy refuses, or that is only built (a form's), leaves nothing on disk.
  defp with_new_body_file(changeset, file_path, tenant_id, write) do
    changeset
    |> Ash.Changeset.before_action(write)
    |> Ash.Changeset.after_transaction(fn
      _changeset, {:ok, record} ->
        {:ok, record}

      _changeset, {:error, error} ->
        remove_unsaved_body_file(file_path, tenant_id)
        {:error, error}
    end)
  end

  defp remove_unsaved_body_file(file_path, tenant_id) do
    case File.rm(file_path) do
      :ok ->
        StorageUsage.measure_soon(tenant_id)

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to delete unsaved mock body #{file_path}: #{inspect(reason)}")
    end
  end

  defp write_body_file(file_path, body, tenant_id) do
    with :ok <- claim_room(tenant_id, byte_size(body)) do
      File.mkdir_p!(Path.dirname(file_path))

      case File.write(file_path, body) do
        :ok ->
          :ok

        {:error, reason} ->
          StorageUsage.release(tenant_id, byte_size(body))
          {:error, reason}
      end
    end
  end

  # The directory this tenant's mock bodies live in — deliberately NOT the
  # partitioned exchange-body tree, which retention deletes on a schedule.
  defp mock_body_dir(tenant_id), do: Path.join(body_storage_dir(), tenant_id || "default")

  defp mock_body_file_path(tenant_id) do
    timestamp = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
    random = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)
    Path.join(mock_body_dir(tenant_id), "mock_response_#{timestamp}_#{random}.bin")
  end

  defp body_storage_dir do
    Application.get_env(:alternera, :storage_paths, [])[:body_storage_dir] ||
      "priv/body_storage"
  end

  validations do
    validate fn changeset, _context ->
      type = Ash.Changeset.get_attribute(changeset, :type)
      target_url = Ash.Changeset.get_attribute(changeset, :target_url)

      if type == :probe and (is_nil(target_url) or target_url == "") do
        {:error, field: :target_url, message: "is required for request tests"}
      else
        :ok
      end
    end

    # Only a mock answers, so only a mock can answer over a pipeline. Checked
    # on every write, so turning a mock into a spy or probe that still carries
    # the flag is refused too.
    validate fn changeset, _context ->
      type = Ash.Changeset.get_attribute(changeset, :type)

      if Ash.Changeset.get_attribute(changeset, :answer_over_pipeline) == true and
           type != :mock do
        {:error,
         field: :answer_over_pipeline,
         message: "only a mock can answer requests a pipeline answers itself"}
      else
        :ok
      end
    end

    # Both body-file columns are in `accept` (AutoMockCreator copies them off an
    # exchange), which makes them settable over JSON:API, MCP and the editor
    # form. The readers hand the path straight to File.read / stream it back as
    # a mock response, so an unconstrained path is an arbitrary file read.
    validate fn changeset, _context -> validate_body_file_paths(changeset) end

    validate {Alternera.Testing.Validations.HostPattern, []}
    validate Alternera.Matching.Validations.NoHostConditions

    validate {Alternera.Testing.Validations.BodyConditionNeedsOtherCondition, []}
    validate Alternera.Testing.Validations.ResponseScript
    validate Alternera.Testing.Validations.StatusCode

    # A key that reads the tenant's data masked writes no response script
    # and no comparison of a masked value (`MaskedAuthor`); a person
    # signed in is not checked.
    validate Alternera.Testing.Validations.MaskedAuthor

    # A json_schema assertion's registry names exist (`AssertionSchemas`).
    validate {Alternera.Testing.Validations.AssertionSchemas, field: :assertions},
      before_action?: true

    # The tenant's rules for test names (`Pipelines.Conventions`).
    validate {Alternera.Pipelines.Validations.Convention, field: :name, kind: :test_name}
  end

  # A file-backed mock that shrinks back to an inline body used to keep its
  # old `response_body_file_path` next to the inline value — harmless to the
  # readers (they gate on storage type) but it hid the fact that the file was
  # now orphaned. Clear the path so the reclaim hook below can delete it.
  # Only when a real inline body arrives: `nil` means "no body", and a
  # file-backed mock being told it has no body keeps its file until someone
  # says otherwise.
  defp drop_stale_body_file_path(changeset, inline_attribute) do
    if is_binary(Ash.Changeset.get_attribute(changeset, inline_attribute)) and
         is_binary(Ash.Changeset.get_attribute(changeset, :response_body_file_path)) do
      changeset
      |> Ash.Changeset.change_attribute(:response_body_file_path, nil)
      |> Ash.Changeset.change_attribute(:response_body_size, nil)
    else
      changeset
    end
  end

  # A mock's body file is replaced whenever a new body spills, an upload is
  # saved, or the path is nil'd (drift review). Nothing else reclaims the old
  # file: `BodyStorage.cleanup_orphaned_files/1` never descends into the
  # per-tenant mock directory and `Partition.FileCleanup` deliberately skips
  # it, so every replacement leaked a file for good. Runs after the
  # transaction so a rolled-back write keeps its file, and only touches files
  # in this tenant's mock directory (adopted exchange files are copied in,
  # never referenced, so an owned path is a mock's own bytes) that no other
  # test row still references — a path set over the API can be shared.
  defp release_superseded_body_file(changeset, {:ok, record}) do
    old_path = changeset.data.response_body_file_path
    new_path = record.response_body_file_path

    if is_binary(old_path) and old_path != new_path do
      release_owned_body_file(old_path, hook_tenant(changeset, record), record.id)
    end

    {:ok, record}
  end

  defp release_superseded_body_file(_changeset, {:error, error}), do: {:error, error}

  defp release_destroyed_body_file(changeset, {:ok, record}) do
    # Tenant from the changeset, not the record: under a list view's narrow
    # select `record.tenant_id` is NotLoaded and the owner check below would
    # silently skip the reclaim — a leaked file per file-backed mock deleted.
    if is_binary(record.response_body_file_path) do
      release_owned_body_file(
        record.response_body_file_path,
        hook_tenant(changeset, record),
        record.id
      )
    end

    {:ok, record}
  end

  defp release_destroyed_body_file(_changeset, {:error, error}), do: {:error, error}

  # Known window: the reference check and the `File.rm` run after this row's
  # transaction committed, so a concurrent write that adopts the SAME owned
  # path in between (only possible by handing another test's path to the API
  # verbatim — every in-app writer copies) can lose its file. That surfaces
  # as the editor's "missing or unreadable" state, not as a crash, and is
  # accepted over serialising every test write on a filesystem check.
  defp release_owned_body_file(path, tenant_id, test_id) when is_binary(tenant_id) do
    if owned_body_file?(path, tenant_id) and
         not referenced_by_another_test?(path, tenant_id, test_id) do
      case File.rm(path) do
        :ok ->
          StorageUsage.measure_soon(tenant_id)

        # Already gone (the editor's "missing file" state) — nothing to reclaim.
        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Failed to delete superseded mock body file #{path} for test #{test_id}: " <>
              inspect(reason)
          )
      end
    end

    :ok
  end

  # tenant_id nil / NotLoaded (a destroy on a partially-selected record):
  # we cannot prove ownership, so leave the file alone.
  defp release_owned_body_file(_path, _tenant_id, _test_id), do: :ok

  defp referenced_by_another_test?(path, tenant_id, test_id) do
    __MODULE__
    |> Ash.Query.filter(response_body_file_path == ^path and id != ^test_id)
    |> Ash.exists?(tenant: tenant_id, authorize?: false)
  end

  # Only a NEWLY supplied path is rejected. `get_attribute/2` falls back to the
  # persisted value when the field is not part of the change, so validating
  # unconditionally would make a row that already holds an out-of-root path —
  # the "predates the validation" case the read sinks exist for — impossible to
  # edit at all: renaming it or toggling `enabled` would re-trip on the stored
  # value. Such rows serve an empty body and can be repaired by writing a good
  # path; they must not be frozen.
  defp validate_body_file_paths(changeset) do
    Enum.find_value(
      [:request_body_file_path, :response_body_file_path],
      :ok,
      fn field -> validate_body_file_path(changeset, field) end
    )
  end

  #
  # The path must lie in THIS tenant's part of the storage root, not merely
  # inside the root: every tenant's bodies share it, and a mock pointing at
  # another tenant's file would copy it into this tenant's mock storage
  # (`adopt_foreign_response_body_file/1`) and serve it.
  defp validate_body_file_path(changeset, field) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    with true <- Ash.Changeset.changing_attribute?(changeset, field),
         path when is_binary(path) and path != "" <-
           Ash.Changeset.get_attribute(changeset, field),
         false <- BodyStorage.within_tenant_storage?(path, tenant_id) do
      Logger.error(
        "[Test] Rejected #{field} outside the tenant's body storage for tenant " <>
          "#{inspect(tenant_id)}: #{path}"
      )

      {:error, field: field, message: "must point inside this tenant's body storage directory"}
    else
      _ -> nil
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      public? true
      description "Optional name for the test"
    end

    attribute :description, :string do
      public? true
      description "Optional description of what this test is for"
    end

    attribute :type, :atom do
      allow_nil? false
      default :mock
      public? true
      constraints one_of: [:mock, :spy, :probe]

      description "Type of test: :mock returns responses, :spy observes and validates traffic, :probe actively tests endpoints"
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether this test is active"
    end

    attribute :use_host_auth, :boolean do
      allow_nil? false
      default true
      public? true

      description "Whether host-bound authorization profiles inject a token for this probe (default on; off supports deliberate bad-auth tests)"
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
      description "Priority for test ordering (lower numbers = higher priority)"
    end

    attribute :host_pattern, :string do
      allow_nil? true
      public? true
      constraints max_length: 255

      description "The host this test answers for (nil = any host): an exact host " <>
                    "(api.example.com) or *.example.com for every host below example.com, " <>
                    "without a port (match one with a port condition). Checked before the " <>
                    "conditions; Alternera.HostPattern.validate_match_host/1 is the rule."
    end

    attribute :conditions, :map do
      public? true
      default %{}
      description "JSONB field for matching conditions (method, url patterns, headers, etc.)"
    end

    attribute :assertions, :map do
      public? true
      default %{}

      description "JSONB field for assertion configurations (what to verify for assert-type tests)"
    end

    attribute :response_delay_ms, :integer do
      public? true
      default 0
      description "Configurable delay in milliseconds before returning response"
    end

    attribute :concurrency_limit, :integer do
      public? true
      constraints min: 1, max: 100_000

      description "Mocks only. How many requests this mock answers at once, on each " <>
                    "proxy node, counted from the response script through the response " <>
                    "delay. Past it a request waits in the queue (queue_size) or is " <>
                    "refused (over_limit_status). Empty for no limit."
    end

    attribute :queue_size, :integer do
      public? true
      constraints min: 0, max: 10_000

      description "Mocks only. How many requests may wait, in arrival order, for a free " <>
                    "place under concurrency_limit. Past it a request is refused at once. " <>
                    "Empty or 0 for no queue."
    end

    attribute :queue_timeout_ms, :integer do
      public? true
      constraints min: 0, max: 60_000

      description "Mocks only. How long a request may wait in the queue, in " <>
                    "milliseconds, before it is refused. Empty for 30000."
    end

    attribute :over_limit_status, :integer do
      public? true
      constraints min: 200, max: 599

      description "Mocks only. The status of the answer a request gets when the queue " <>
                    "is full or its wait runs out. Empty for 503."
    end

    attribute :answer_over_pipeline, :boolean do
      allow_nil? false
      default false
      public? true

      description "Mocks only. When true, the mock also answers a request a pipeline " <>
                    "answers itself (a Respond step, an Implementation of its own, an On " <>
                    "error answer on the request): the pipelines' request sides still run, " <>
                    "the mock's answer replaces the pipeline's, and the response sides of " <>
                    "the pipelines outside the answering one run on it. A failure (a Fail " <>
                    "step, a failure closed, auth_failed) is never replaced."
    end

    # Request fields (inherited from Mock)
    attribute :request_headers, :map do
      public? true
      default %{}
      description "Request headers as key-value pairs"
    end

    attribute :query_params, :map do
      public? true
      default %{}
      description "URL query parameters as key-value pairs"
    end

    # Request body storage fields
    attribute :request_text_body, :string do
      public? true
      description "Text-based request body content (for small text bodies)"
    end

    attribute :request_binary_body, :binary do
      public? false
      description "Binary request body content (for small binary bodies). Not exposed via API."
    end

    attribute :request_body_file_path, :string do
      public? true
      description "Path to disk file containing large request body content"
    end

    attribute :request_content_type, :string do
      public? true
      description "Content-Type of the request body"
    end

    attribute :request_body_size, :integer do
      public? true
      default 0
      description "Original size of the request body in bytes"
    end

    attribute :request_storage_type, :atom do
      public? true
      description "How the request body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :request_is_truncated, :boolean do
      public? true
      default false
      description "Whether the request body was truncated due to size limits"
    end

    # Response fields
    attribute :status_code, :integer do
      allow_nil? false
      public? true
      description "HTTP status code (200, 404, etc.); a mock's is a final status, 200..599"
    end

    attribute :response_headers, :map do
      public? true
      default %{}
      description "Response headers as key-value pairs"
    end

    # Response body storage fields
    attribute :response_text_body, :string do
      public? true
      description "Text-based response body content (for small text bodies)"
    end

    attribute :response_binary_body, :binary do
      public? false
      description "Binary response body content (for small binary bodies). Not exposed via API."
    end

    attribute :response_body_file_path, :string do
      public? true
      description "Path to disk file containing large response body content"
    end

    attribute :response_content_type, :string do
      public? true
      description "Content-Type of the response body"
    end

    # A mock built from a response the recorder decompressed stores plaintext
    # and drops the recorded `content-encoding` header (see
    # `TestFromExchange.response_headers/3`). This field remembers the encoding
    # the origin used so the mock can be re-compressed at serve time and the
    # replay keeps the origin's framing. Honoured only when the request's
    # Accept-Encoding accepts it; nil serves the body exactly as stored.
    # `negotiate` picks from the client's Accept-Encoding instead of insisting
    # on the origin's coding (opt-in; creation never prefills it).
    attribute :response_content_encoding, :string do
      public? true
      allow_nil? true
      constraints match: @serve_time_encoding_pattern

      description "Content-Encoding re-applied to the mock body at serve time (#{@serve_time_encoding_list}), or negotiate to pick the client's preferred coding; nil serves the body as stored"
    end

    # A Lua script run on every serve of a mock (`Testing.MockScript`): it
    # reads the request and the stored response and returns the body to
    # send, setting `outputs.status` and `outputs.headers` to change the
    # rest. Nil serves the stored response as it is.
    attribute :response_script, :string do
      public? true
      allow_nil? true

      description "Lua script run on each serve of a mock: reads req (the request) and res (the stored response), returns the body to send (and optionally its content type); outputs.status and outputs.headers change the status and headers. Nil serves the stored response"
    end

    attribute :response_body_size, :integer do
      public? true
      default 0
      description "Original size of the response body in bytes"
    end

    attribute :response_storage_type, :atom do
      public? true
      description "How the response body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :response_is_truncated, :boolean do
      public? true
      default false
      description "Whether the response body was truncated due to size limits"
    end

    attribute :response_time_us, :integer do
      public? true
      description "Time taken to receive response in milliseconds"
    end

    # Additional metadata
    attribute :client_ip, :string do
      public? true
      description "IP address of the client making the request"
    end

    attribute :user_agent, :string do
      public? true
      description "User-Agent header value"
    end

    attribute :created_from_request_id, :uuid do
      public? true
      description "ID of the original request this test was created from"
    end

    # Staleness tracking fields
    attribute :last_staleness_check_at, :utc_datetime_usec do
      public? true
      description "Last time this test was checked for staleness/updates"
    end

    attribute :update_available, :boolean do
      public? true
      default false
      description "Whether update candidates are available for this test"
    end

    attribute :last_updated_from_exchange_id, :uuid do
      public? true
      description "ID of the exchange that was used for the last update"
    end

    attribute :labels, :map do
      public? true
      default %{}
      description "Key-value labels for organizing and filtering tests"
    end

    attribute :similarity_config, :map do
      public? true
      default %{}
      description "Custom similarity matching configuration for this test"
    end

    attribute :url_pattern_config, :map do
      public? true
      default %{}
      description "URL pattern configuration for finding similar exchanges"
    end

    attribute :ignored_diff_patterns, :map do
      public? true
      default %{}

      description """
      Configuration for ignoring specific diff patterns when checking for staleness.

      Structure:
      %{
        "body" => %{
          "ignore_all" => false,
          "ignored_field_patterns" => [
            %{"path" => "$.metadata.timestamp", "reason" => "Dynamic field"}
          ],
          "ignored_size_change_threshold" => 100
        },
        "headers" => %{
          "ignored" => [
            %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
          ],
          "ignored_patterns" => [
            %{"pattern" => "x-trace-*", "reason" => "All trace headers are dynamic"}
          ]
        },
        "status_code" => %{
          "ignore_changes" => false,
          "ignored_transitions" => [%{"from" => 200, "to" => 201}]
        }
      }
      """
    end

    # Request test fields (for type == :probe)
    attribute :target_url, :string do
      public? true
      description "Full URL to execute for request-type tests"
    end

    attribute :target_method, :string do
      public? true
      default "GET"
      description "HTTP method for request-type tests (GET, POST, PUT, PATCH, DELETE)"
    end

    attribute :timeout_ms, :integer do
      public? true
      default 30_000
      description "Timeout in milliseconds for request-type tests"
    end

    attribute :cron_schedule, :string do
      public? true
      description "Cron expression for scheduled execution (e.g., '*/5 * * * *')"
    end

    attribute :schedule_enabled, :boolean do
      public? true
      default false
      description "Whether scheduled execution is enabled for this test"
    end

    attribute :environment_id, :uuid do
      public? true

      description "Environment to use for variable substitution. If nil, only global variables are used."
    end

    attribute :last_executed_at, :utc_datetime_usec do
      public? true
      description "Timestamp of the last execution"
    end

    attribute :last_execution_status, :atom do
      public? true
      constraints one_of: [:success, :failure, :error, :timeout]
      description "Status of the last execution"
    end

    # Exchange snapshot fields (for partition-based cleanup)
    attribute :source_exchange_snapshot, :map do
      public? true
      description "Snapshot of the source exchange data for autocomplete after exchange deletion"
    end

    attribute :source_exchange_snapshot_at, :utc_datetime_usec do
      public? true
      description "Timestamp when the source exchange snapshot was captured"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :executions, Alternera.Testing.TestExecution do
      public? true
      description "All executions of this test"
    end

    has_many :update_candidates, Alternera.Testing.TestUpdateCandidate do
      # Not public: a candidate's diff is recorded traffic, and a public
      # relationship can be named in the JSON:API's `fields[test]`, which
      # reads it through the primary `:read`, unmasked.
      public? false
      description "Available update candidates for this test"
    end
  end

  aggregates do
    count :match_count, :executions do
      public? true
      description "Number of times this test has been executed (calculated on-demand)"
    end

    first :last_execution_result, :executions, :execution_result do
      public? true
      sort inserted_at: :desc
      filter expr(inserted_at >= parent(updated_at))
      description "The result of the most recent execution (after test was updated)"
    end
  end
end
