defmodule Alternera.Accounts.Tenant do
  @moduledoc """
  Represents a tenant (organization/account) in the multi-tenant system.
  Contains organization-wide settings for data masking, redaction, and proxy configuration.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication, AshJsonApi.Resource, AshPaperTrail.Resource]

  alias Alternera.Accounts.CorrelationHeaderName
  alias Alternera.Accounts.Hooks
  alias Alternera.Accounts.KeyExchangeExceptions
  alias Alternera.HeaderUtils
  alias Alternera.HostPattern
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Settings.Defaults

  # Focused field groups for specific update actions
  # This allows more granular updates with better validation

  @basic_fields [
    :name,
    :disabled
  ]

  @masking_fields [
    :mask_headers,
    :mask_query_params,
    :mask_body_patterns,
    :allow_filter_on_masked_data,
    :redaction_enabled,
    :redact_headers,
    :redact_query_params,
    :redact_body_patterns,
    :assistant_data_access
  ]

  @recording_fields [
    :recording_mode,
    :database_outage_policy,
    :recorded_hosts,
    :ignored_hosts,
    :save_large_payload_to_file_domains,
    :websocket_close_on_recording_stop,
    :pipeline_calls_send_traceparent,
    :correlation_header
  ]

  @protocol_fields [
    :outbound_protocol_preference,
    :inbound_protocol_preference,
    :websocket_enabled,
    :allowed_inbound_protocols,
    :allowed_outbound_protocols,
    :protocol_bridging,
    :allowed_protocol_bridges,
    :retry_policy,
    :enable_response_decompression,
    :ssl_verification_mode,
    :ssl_skip_verification_hostnames,
    :trusted_roots_dropped_policy,
    # Post-quantum key exchange policy (Alternera.SSL.KeyExchangePolicy).
    :key_exchange_upstream,
    :key_exchange_upstream_report_only,
    :key_exchange_client,
    :key_exchange_client_report_only,
    :minimum_tls_version,
    :key_exchange_exceptions,
    # Streaming inspection cap — operator-tunable.
    :body_inspect_max_bytes,
    # Operator switch + cap for matching tests on the request body.
    :body_matching_enabled,
    :body_transformations_enabled,
    :body_match_max_bytes,
    :spool_threshold_bytes,
    :script_cache_max_entries,
    :pipeline_error_detail,
    # T109: Bridge operator controls (FR-013). Tri-state semantics —
    # :auto preserves current auto-engage behaviour; :force_on pins
    # the bridge on; :disabled treats protocol mismatch as refusal.
    :streaming_bridge_h2_to_h1,
    :streaming_bridge_h1_to_h2,
    # FR-013: Action taken on bridge refusal. :error → 502;
    # :retry_on_h1 → RST_STREAM(HTTP_1_1_REQUIRED, 0xd) for H2 inbound.
    :bridge_refusal_action
  ]

  @retention_fields [
    :http_exchanges_retention,
    :websocket_sessions_retention,
    :pipeline_executions_retention,
    :test_executions_retention,
    :passthrough_stats_retention,
    :certificate_errors_retention,
    :performance_metrics_retention,
    :inbound_connections_retention,
    :outbound_connections_retention,
    :cleanup_interval_hours,
    :compiled_versions_to_keep
  ]

  # Fields gated behind the `:advanced_retention` feature. On the free tier only
  # `http_exchanges_retention` (one value that drives every table) plus the
  # storage-MB caps are settable; per-table retention, non-week partition
  # intervals, and cleanup-cadence tuning are PRO. Gated the same config-surface
  # way as rate_limiting (ChangingAnyAttribute + FeatureEnabled; reverting a
  # field to its default stays allowed even without the license).
  @advanced_retention_fields [
    :websocket_sessions_retention,
    :pipeline_executions_retention,
    :test_executions_retention,
    :passthrough_stats_retention,
    :certificate_errors_retention,
    :performance_metrics_retention,
    :inbound_connections_retention,
    :outbound_connections_retention,
    :partition_interval,
    :cleanup_interval_hours
  ]

  # Fields gated behind `:advanced_staleness`. Staleness detection itself is
  # free (a Free tenant runs on the attribute defaults); tuning any of these
  # five knobs is licensed. They share `:update_testing` with the free
  # auto-mock and organization fields.
  @advanced_staleness_fields [
    :staleness_sample_size,
    :staleness_similarity_threshold,
    :staleness_window_hours,
    :staleness_check_interval_hours,
    :staleness_max_pending_candidates
  ]

  # Fields gated behind the licensed `:masking_access` feature. They share
  # `:update_masking` with the free-tier mask/redact lists — only whether
  # search may match masked values is licensed, not masking itself.
  @masking_access_fields [:allow_filter_on_masked_data]

  @rate_limit_fields [
    :rate_limit_enabled,
    :rate_limit_http_per_second,
    :rate_limit_http_per_minute,
    :rate_limit_http_per_hour,
    :rate_limit_http_per_day,
    :rate_limit_http_per_week,
    :rate_limit_http_per_month,
    :rate_limit_websocket_per_second,
    :rate_limit_websocket_per_minute,
    :rate_limit_websocket_per_hour,
    :rate_limit_websocket_per_day,
    :rate_limit_websocket_per_week,
    :rate_limit_websocket_per_month,
    :rate_limit_persist_second,
    :rate_limit_persist_minute,
    :rate_limit_persist_hour,
    :rate_limit_persist_day,
    :rate_limit_persist_week,
    :rate_limit_persist_month
  ]

  # Every field here is read by the streaming proxy per tenant. The legacy
  # pool's knobs that the streaming path has no equivalent for
  # (`http1_pool_size`, `http2_call_timeout_ms`, `http2_queue_timeout_ms`,
  # `http2_retry_max_attempts`, `http2_retry_wait_increment_ms`) keep their
  # columns for stored rows but are no longer accepted, exported or shown.
  @pool_tuning_fields [
    :http1_pool_timeout_ms,
    :http1_idle_timeout_ms,
    :http2_max_connections_per_host,
    :http2_busy_threshold,
    :http2_fallback_to_http1,
    :http2_idle_timeout_ms,
    :read_timeout_ms,
    :inbound_body_min_rate_bytes_per_sec,
    # Not yet wired into Http2Handler — currently stored/displayed but not enforced.
    # Http2Handler reads from global :inbound config, not per-tenant settings.
    # Http2Handler caches max_concurrent_streams in GenServer state at init,
    # so per-tenant enforcement will need per-connection config injection or live lookup.
    :inbound_http2_max_concurrent_streams,
    :streaming_h1_pool_size,
    :upstream_connect_timeout_ms
  ]

  @storage_tuning_fields [
    :body_max_size_bytes,
    :websocket_max_body_size_bytes
  ]

  # How much the tenant may store (`Alternera.StorageLimits`): a super
  # admin's to set, so outside `@tenant_settings_fields` and the field
  # groups. The export, the import and the MCP settings tools, which a
  # tenant admin may use, leave them out.
  @storage_limit_fields [
    :recorded_files_max_bytes,
    :documents_max_bytes,
    :simulation_copies_max_bytes
  ]

  @monitor_fields [
    :monitor_max_scan_rows,
    :search_sort_row_threshold
  ]

  @connection_quota_fields [
    :max_concurrent_connections
  ]

  # Pipeline Store and cache limits (spec 062). Nil means the default in
  # `Settings.Defaults`; read through `Settings.store_settings/1`.
  @store_fields [
    :store_default_ttl_seconds,
    :store_max_entries,
    :store_max_value_bytes,
    :store_tenant_max_bytes,
    :store_tenant_max_entries,
    :cache_max_body_bytes,
    :cache_spill_threshold_bytes,
    :cache_wait_ms
  ]

  # Pipeline triggers: the cap on a tenant's trigger runs in flight, the
  # sum of `max_parallel` over its enabled triggers
  # (`Pipelines.Triggers.Validate`).
  @trigger_fields [:max_trigger_runs]

  # Async steps: the cap on a tenant's async runs in flight on one node
  # (`Pipelines.AsyncRuns`).
  @async_fields [:max_async_runs]

  # Feature 026: reverse-proxy gating layer 2 (tenant-level enable switch) +
  # per-tenant site cap.
  @reverse_proxy_fields [
    :reverse_proxy_enabled,
    :max_reverse_sites,
    :access_token_lifetime_s
  ]

  @testing_fields [
    :strip_mock_response_headers,
    :default_test_organize_by,
    :auto_mock_create_enabled,
    :auto_mock_update_enabled,
    :auto_mock_delete_enabled,
    :ignored_diff_patterns,
    :assertion_ignored_field_patterns,
    :mock_staleness_enabled,
    :pipeline_test_staleness_enabled,
    :staleness_sample_size,
    :staleness_similarity_threshold,
    :staleness_window_hours,
    :staleness_check_interval_hours,
    :staleness_max_pending_candidates
  ]

  # Default "Organize by" keys of the Pipelines and Search tree views. The
  # Tests default (`default_test_organize_by`) predates this group and stays
  # in `@testing_fields`, so older exports and the testing MCP tool keep
  # carrying it; the settings UI edits all three on one card.
  @tree_view_fields [
    :default_pipeline_organize_by,
    :default_search_organize_by
  ]

  # Combined fields for backwards-compatible create/update actions
  @tenant_settings_fields @basic_fields ++
                            @masking_fields ++
                            @recording_fields ++
                            @protocol_fields ++
                            @retention_fields ++
                            @rate_limit_fields ++
                            @pool_tuning_fields ++
                            @storage_tuning_fields ++
                            @monitor_fields ++
                            @connection_quota_fields ++
                            @store_fields ++
                            @trigger_fields ++
                            @async_fields ++
                            @testing_fields ++
                            @tree_view_fields ++
                            @reverse_proxy_fields

  postgres do
    table "tenants"
    repo Alternera.Repo

    # Rendered verbatim into the migration: codegen cannot convert an array
    # default on its own and would silently drop the column default to NULL.
    migration_defaults features_off: ~s(["simulator"]),
                       allowed_inbound_protocols: "nil",
                       allowed_outbound_protocols: "nil",
                       default_test_organize_by: ~s(["host", "path", "method"]),
                       default_pipeline_organize_by: ~s([]),
                       default_search_organize_by: ~s([]),
                       strip_mock_response_headers: ~s(["set-cookie"])
  end

  json_api do
    type "tenant"

    routes do
      base "/tenants"
      index :api_read
      get :read
      patch :update
      patch :update_basic, route: "/:id/basic"
      patch :update_masking, route: "/:id/masking"
      patch :update_recording, route: "/:id/recording"
      patch :update_protocol, route: "/:id/protocol"
      patch :update_retention, route: "/:id/retention"
      patch :update_rate_limits, route: "/:id/rate-limits"
      patch :update_pool_settings, route: "/:id/pool"
      patch :update_storage_settings, route: "/:id/storage"
      patch :update_storage_limits, route: "/:id/storage-limits"
      patch :update_connection_quota, route: "/:id/connection-quota"
      patch :update_monitor, route: "/:id/monitor"
      patch :update_testing, route: "/:id/testing"
      patch :update_reverse_proxy, route: "/:id/reverse-proxy"
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      # The command-line client finds a tenant by its slug.
      :slug,
      :disabled,
      :recording_mode,
      :outbound_protocol_preference,
      :inbound_protocol_preference,
      :websocket_enabled,
      :ssl_verification_mode,
      :rate_limit_enabled,
      :max_concurrent_connections,
      :inserted_at,
      :updated_at
    ]
  end

  paper_trail do
    change_tracking_mode(:changes_only)
    store_action_name?(true)
    reference_source?(false)
    # A hard delete purges the tenant's own version rows (CascadeTenantDeletion);
    # a destroy version written afterwards would be the one orphan left behind.
    create_version_on_destroy?(false)

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :update
    define :get_by_id
  end

  actions do
    defaults [:read]

    # Deleting a tenant is deliberately hard but possible: it must be disabled,
    # have no other members, and the operator must have removed its content and
    # credentials first (see Alternera.Accounts.TenantDeletion). What is
    # left — clients, recorded traffic, partitions, files, caches — goes
    # with it. The same rules apply to the admin UI, MCP and the JSON:API.
    destroy :destroy do
      primary? true
      require_atomic? false

      # `before_action?` so the blocker check runs ONCE, inside the destroy
      # transaction: memberships and pipelines have no DB backstop, so the
      # check that matters is the in-transaction one. Declared before the
      # cascade, its before_action hook is registered first and an added error
      # halts the chain before anything is purged.
      validate Alternera.Accounts.Validations.TenantDeletable, before_action?: true
      change Alternera.Accounts.Changes.CascadeTenantDeletion
      # After the commit: resource tables have no FK and may be on another database.
      change Alternera.Accounts.Changes.DeleteTenantResources
      change Alternera.Assistant.Changes.ForgetConversationsOnTenantDestroy
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare {Alternera.Accounts.Preparations.ScopeToPinnedKeyTenant, scope: :tenant}
    end

    create :create do
      primary? true
      accept @tenant_settings_fields ++ [:partition_interval, :slug]

      # A slug derived from the name, unless the caller gave one. It is set in
      # a before_action, so the input may leave it out.
      allow_nil_input [:slug]
      change Alternera.Accounts.Changes.DeriveTenantSlug

      # Apply default settings from configuration for any fields not explicitly provided
      change fn changeset, _context ->
        defaults = Defaults.all()

        # Get the attributes that were explicitly provided in params
        # params contains the raw input before processing (keys can be atoms or strings)
        provided_attrs =
          case changeset.params do
            nil ->
              MapSet.new()

            params ->
              params
              |> Map.keys()
              |> Enum.map(fn
                key when is_atom(key) -> key
                key when is_binary(key) -> String.to_existing_atom(key)
              end)
              |> MapSet.new()
          end

        Enum.reduce(defaults, changeset, fn {field, default_value}, acc ->
          # Only apply default if the field was not explicitly provided in the input
          if MapSet.member?(provided_attrs, field) do
            acc
          else
            Ash.Changeset.change_attribute(acc, field, default_value)
          end
        end)
      end

      # Create database partitions for the new tenant to prevent rows
      # from landing in the default partition
      change Alternera.Accounts.Changes.CreateTenantPartitions

      # Auto-provision a default per-tenant MITM CA so every active tenant owns
      # its own CA (async; no-op under the SQL sandbox in tests)
      change Alternera.Accounts.Changes.GenerateTenantCa

      # What a new tenant starts with above the Kernel: its built-in Saved
      # environment and its default conventions
      # (`Accounts.Hooks.tenant_created/1`).
      change after_transaction(fn
               _changeset, {:ok, tenant} = result, _context ->
                 Hooks.tenant_created(tenant.id)
                 result

               _changeset, result, _context ->
                 result
             end)
    end

    update :update do
      primary? true
      accept @tenant_settings_fields ++ [:partition_interval, :slug]
      require_atomic? false

      # A partition_interval change is deferred while old-interval partitions
      # still cover future dates — warn on every write path, not just the UI
      change Alternera.Accounts.Changes.WarnPendingIntervalTransition

      validate {Alternera.Assistant.Validations.NotByAssistant, fields: @masking_fields}

      # Tenant-wide ignore rules can cover candidates of any test — retire them
      # instead of leaving each one to resolve itself when opened
      change {Alternera.Testing.Changes.SweepCoveredCandidates, scope: :tenant}
    end

    # Focused update actions for specific concerns
    # These allow more granular updates with targeted validation

    update :update_basic do
      # The slug is identity, not a setting: outside the field groups, so the
      # export, the MCP settings tools and the settings reference leave it out.
      accept @basic_fields ++ [:slug]
      require_atomic? false
      description "Update basic tenant settings (name, slug, disabled)"
    end

    update :update_masking do
      accept @masking_fields
      require_atomic? false
      description "Update data masking and redaction settings"

      validate {Alternera.Assistant.Validations.NotByAssistant, fields: @masking_fields}
    end

    update :update_recording do
      accept @recording_fields
      require_atomic? false
      description "Update recording mode and host settings"
    end

    update :update_protocol do
      accept @protocol_fields
      require_atomic? false
      description "Update protocol preferences and SSL settings"
    end

    update :update_retention do
      accept @retention_fields
      require_atomic? false
      description "Update data retention and storage settings"
    end

    update :update_rate_limits do
      accept @rate_limit_fields
      require_atomic? false
      description "Update rate limiting configuration"
    end

    update :update_pool_settings do
      accept @pool_tuning_fields
      require_atomic? false
      description "Update connection pool tuning settings"
    end

    update :update_storage_settings do
      accept @storage_tuning_fields
      require_atomic? false
      description "Update body storage and buffer tuning settings"
    end

    update :update_storage_limits do
      accept @storage_limit_fields
      require_atomic? false
      description "Update how much the tenant may store (super admins only)"
    end

    update :update_connection_quota do
      accept @connection_quota_fields
      require_atomic? false
      description "Update connection quota settings"
    end

    update :update_monitor do
      accept @monitor_fields
      require_atomic? false
      description "Update monitor scan-cap settings"
    end

    update :update_store do
      accept @store_fields
      require_atomic? false
      description "Update pipeline Store and cache limits"
    end

    update :update_triggers do
      accept @trigger_fields
      require_atomic? false
      description "Update the pipeline triggers limit"
    end

    update :update_async do
      accept @async_fields
      require_atomic? false
      description "Update the async runs limit"
    end

    update :update_testing do
      accept @testing_fields
      require_atomic? false
      description "Update testing and auto-mock settings"

      change {Alternera.Testing.Changes.SweepCoveredCandidates, scope: :tenant}
    end

    # Through `Pipelines.Releases.turn_on/2` and `turn_off/2`, which release
    # the pipelines first; an import or an API patch of settings cannot
    # switch it.
    update :set_release_control do
      accept [:release_control]
      require_atomic? false
      description "Switch whether a saved pipeline waits for a release"

      change Alternera.Accounts.Changes.GuardReleaseControl
    end

    # Through `Alternera.TenantFeatures.put/4`, which announces the switch;
    # an import or an API patch of settings cannot make it.
    update :switch_feature do
      accept []
      require_atomic? false
      description "Turn one of the tenant's features on or off"

      argument :feature, :string do
        allow_nil? false
        # `TenantFeatures.stored_ids/0`, written out: that module names this one.
        constraints match:
                      ~r/\A(pipelines|releases|tests|migrations|resources|systems|specs|requests|alerts|observatory|simulator)\z/
      end

      argument :on?, :boolean, allow_nil?: false

      change Alternera.Accounts.Changes.SwitchFeature
    end

    update :update_tree_views do
      accept @tree_view_fields
      require_atomic? false
      description "Update the default Organize by keys of the Pipelines and Search tree views"
    end

    update :update_reverse_proxy do
      accept @reverse_proxy_fields
      require_atomic? false

      description "Update reverse-proxy enablement, the per-tenant site limit and the token endpoint's token lifetime"

      change {Alternera.Proxy.SiteCache.RefreshChange, []}
    end

    read :get_by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (admin LiveViews)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do anything
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Rate limiting is a licensed feature. `:update` and `:update_rate_limits`
    # both accept the rate-limit fields, and `:update` also accepts many
    # free-tier fields in the same request, so this only engages when a
    # rate-limit field is actually changing to a NON-default value — it must
    # not block an unrelated `:update` (e.g. renaming the tenant), and
    # reverting to the free-tier default (rate_limit_enabled: false, nil
    # thresholds) must stay possible after a license lapse.
    # This is an EXTRA gate; the role policies below (tenant_admin membership)
    # still apply on top of it.
    policy [
      action_type(:update),
      {Alternera.Policies.ChangingAnyAttribute, attributes: @rate_limit_fields}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :rate_limiting}
      authorize_if always()
    end

    # Advanced retention is a licensed feature. Same rationale as the gate
    # above: only engage when a per-table retention field, the partition
    # interval, or the cleanup cadence is changing to a non-default value.
    # `http_exchanges_retention` (the free single value) and the storage-MB caps
    # are intentionally NOT in this list, so free tenants can still set them.
    policy [
      action_type(:update),
      {Alternera.Policies.ChangingAnyAttribute, attributes: @advanced_retention_fields}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :advanced_retention}
      authorize_if always()
    end

    # Staleness detection itself stays free — a Free tenant just runs with
    # the attribute defaults. Tuning any of the five staleness_* knobs is the
    # licensed `advanced_staleness` feature, which also gates the automated
    # scheduled scan (enforced in the worker). Same rationale as the gates
    # above: only engage when one of these fields is changing to a
    # non-default value; reverting fields to their defaults stays possible
    # after a license lapse.
    policy [
      action_type(:update),
      {Alternera.Policies.ChangingAnyAttribute, attributes: @advanced_staleness_fields}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :advanced_staleness}
      authorize_if always()
    end

    # Whether search may match masked values is the licensed `:masking_access`
    # feature (masking itself, and the mask/redact lists, stay free). Same
    # rationale as the gates above: only engage when `allow_filter_on_masked_data`
    # is changing to a non-default (true) value; reverting to the restricted
    # default stays possible after a license lapse.
    policy [
      action_type(:update),
      {Alternera.Policies.ChangingAnyAttribute, attributes: @masking_access_fields}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :masking_access}
      authorize_if always()
    end

    # Disabling a tenant suspends it, so the flag is a super admin's, in
    # either direction (the super-admin and system bypasses above). Every
    # `update_*` action accepts it with the basic fields, and a tenant admin
    # used to re-enable a tenant a super admin had disabled with the same
    # PATCH the settings use.
    policy [action_type(:update), changing_attributes([:disabled])] do
      forbid_if always()
    end

    # The slug is the installation's too: its config names a tenant by it, so
    # a tenant admin who could change it could take a slug another tenant gave
    # up. A policy of its own: `changing_attributes/1` with two attributes is
    # true only when both change.
    policy [action_type(:update), changing_attributes([:slug])] do
      forbid_if always()
    end

    # What a tenant may store is measured against a disk and a database it
    # shares with the others, so its own admins cannot raise it. One policy
    # each, as for the slug.
    policy [action_type(:update), changing_attributes([:recorded_files_max_bytes])] do
      forbid_if always()
    end

    policy [action_type(:update), changing_attributes([:documents_max_bytes])] do
      forbid_if always()
    end

    policy [action_type(:update), changing_attributes([:simulation_copies_max_bytes])] do
      forbid_if always()
    end

    # Tenant admins can read and update their tenant
    policy action_type(:read) do
      authorize_if expr(exists(memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:update) do
      # An API-key actor also needs the effective role of a tenant_admin —
      # every `update_*` settings route (masking, recording, retention,
      # pool, rate limits, ...) shares this one `:update` action_type, and
      # without this bar a `log_viewer` key of a tenant_admin user could
      # PATCH any of them (Alternera.Checks.ApiKeyInsufficientRole judges
      # the key's EFFECTIVE role, capped by its user's current membership).
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Only super admins can create or destroy tenants
    policy action_type([:create, :destroy]) do
      forbid_if always()
    end
  end

  changes do
    change Alternera.Accounts.Changes.RefreshSettingsCache,
      on: [:create, :update]

    # A disable reloads the members' open pages, which admit them no longer.
    change {Alternera.Accounts.Changes.BroadcastAccessChanged, subject: :tenant},
      on: [:update]

    # Cuts the per-tab tenant cache's TTL short so a disable takes effect on the
    # next mount rather than up to five minutes later. Update only: on destroy
    # the cascade (TenantDeletion.invalidate_caches/2) evicts this cache along
    # with every other per-node cache after the transaction commits.
    change Alternera.Accounts.Changes.InvalidateTenantCache,
      on: [:update]

    # Propagates a disabled-flag flip into the proxy auth caches (IP/basic
    # auth, client certs, reverse-proxy vhosts) so a disabled tenant's
    # traffic is refused on the next request, not after the cache TTLs.
    # No-op on updates that don't change the flag. Update only, like the
    # cache drop above: a destroyed tenant cascades its clients and IPs
    # away, and the auth caches converge via their TTL/periodic reloads.
    change Alternera.Accounts.Changes.RefreshAuthCachesOnDisabledChange,
      on: [:update]

    # A successful update that changes `mask_body_patterns` means every
    # pattern in the new list passed `validate_body_patterns/2` below — it
    # compiles under `MaskedSearch.check_pattern_syntax/1` and Postgres
    # accepts it. Resolve the tenant-scoped notification that
    # `MaskedSearch.config/1` raises when it hits a bad *legacy* pattern
    # (one saved before that check existed): it may not exist for this
    # tenant, and `resolve/2` already logs failures, so the result is
    # ignored. `after_action` so it runs only for an update that got past the
    # validations and the write (inside the same transaction, so a failed
    # write never resolves anything).
    change fn changeset, _context ->
             Ash.Changeset.after_action(changeset, fn changeset, tenant ->
               if Ash.Changeset.changing_attribute?(changeset, :mask_body_patterns) do
                 SystemNotifications.resolve(
                   Hooks.mask_pattern_notification_reference(tenant.id),
                   tenant_id: tenant.id,
                   category: :security
                 )
               end

               {:ok, tenant}
             end)
           end,
           on: [:update]

    # Key exchange exceptions are stored as `KeyExchangeExceptions.validate/1`
    # returns them (patterns lower-cased, text trimmed), whichever door they
    # came through (the tab, MCP, an import): the proxy matches the stored
    # pattern as it is, so `"legacy.example.com "` would never match.
    change &__MODULE__.normalise_key_exchange_exceptions/2, on: [:create, :update]

    # The doors compare the correlation header with a head's lower-cased
    # names, so it is stored that way, whichever door it came through.
    change &__MODULE__.normalise_correlation_header/2, on: [:create, :update]
  end

  validations do
    validate {Ash.Resource.Validation.Function, [fun: &__MODULE__.validate_rate_limits/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_http_exchanges_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_websocket_sessions_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_pipeline_executions_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_test_executions_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_passthrough_stats_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_certificate_errors_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_performance_metrics_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_inbound_connections_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_outbound_connections_retention/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_allowed_inbound_protocols/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_allowed_outbound_protocols/2]}

    validate {Ash.Resource.Validation.Function,
              [fun: &__MODULE__.validate_allowed_protocol_bridges/2]}

    validate {Ash.Resource.Validation.Function, [fun: &__MODULE__.validate_body_patterns/2]}

    validate {Ash.Resource.Validation.Function, [fun: &__MODULE__.validate_host_lists/2]}

    validate {Ash.Resource.Validation.Function, [fun: &__MODULE__.validate_correlation_header/2]}
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "The tenant's name."
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
      constraints match: ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/, max_length: 63

      description "The tenant's short, stable name for the installation's config files: lower-case letters, digits and dashes. Derived from the name when the tenant is created; only a super admin changes it, and a change breaks every config that names the old one."
    end

    attribute :disabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this tenant is disabled"
    end

    # Masking settings (UI display only)
    attribute :mask_headers, {:array, :string} do
      description "List of header names that should be masked in the UI"
      default []
      public? true
    end

    attribute :mask_query_params, {:array, :string} do
      description "List of query parameter names that should be masked in the UI"
      default []
      public? true
    end

    attribute :mask_body_patterns, {:array, :string} do
      description "List of regex patterns for masking data in request/response bodies"
      default []
      public? true
    end

    attribute :allow_filter_on_masked_data, :boolean do
      description "Allow filtering/searching on masked headers and query parameters"
      default false
      public? true
    end

    attribute :assistant_data_access, :atom do
      description "What the in-app assistant may read of this tenant's recorded traffic: config_only (pipelines, tests and settings only; no traffic tools), masked (traffic as a plain member sees it, masked values stay masked), unmasked (what the asking user may see). Default config_only."
      default :config_only
      allow_nil? false
      public? true
      constraints one_of: [:config_only, :masked, :unmasked]
    end

    attribute :ignored_hosts, {:array, :string} do
      description "List of hostnames that should be passed through without SSL interception or recording"
      default []
      public? true
    end

    attribute :recording_mode, :atom do
      description "record_all (the default) records every host except those in ignored_hosts; record_selected records only the hosts in recorded_hosts."
      default :record_all
      public? true
      constraints one_of: [:record_all, :record_selected]
    end

    attribute :database_outage_policy, :atom do
      description "What this tenant's traffic does while the recording database is unreachable and a recording buffer is above its high mark: hold (default; traffic waits until the database returns, so nothing goes unrecorded), pass (traffic goes through unrecorded, the shed recordings are counted and a notification says how many when the database returns) or refuse (requests get a 503 with Retry-After before any upstream is dialled, so clients see a quick refusal instead of a stall; what is already in flight is shed as under pass). Below the high mark the three behave the same."
      default :hold
      allow_nil? false
      public? true
      constraints one_of: [:hold, :pass, :refuse]
    end

    attribute :recorded_hosts, {:array, :string} do
      description "List of hostnames that should be recorded (only used when recording_mode is :record_selected)"
      default []
      public? true
    end

    # Redaction settings (permanent data removal)
    attribute :redaction_enabled, :boolean do
      description "Enable permanent redaction of sensitive data before storage"
      default false
      public? true
    end

    attribute :redact_headers, {:array, :string} do
      description "List of header names that should be permanently redacted before storage"
      default []
      public? true
    end

    attribute :redact_query_params, {:array, :string} do
      description "List of query parameter names that should be permanently redacted before storage"
      default []
      public? true
    end

    attribute :redact_body_patterns, {:array, :string} do
      description "List of regex patterns for permanently redacting data from request/response bodies before storage"
      default []
      public? true
    end

    attribute :save_large_payload_to_file_domains, {:array, :string} do
      description "List of domain patterns whose large payloads (>64KB) should be saved to files instead of being truncated"
      default []
      public? true
    end

    attribute :websocket_close_on_recording_stop, :boolean do
      allow_nil? false
      default false
      public? true

      description "When recording of a WebSocket session stops (a malformed frame, or compressed data that inflates past the recorder's ceiling), close the session instead of relaying the rest unrecorded. Off by default: the session continues and its row carries the reason recording stopped."
    end

    attribute :pipeline_calls_send_traceparent, :boolean do
      allow_nil? false
      default false
      public? true

      description "Pipeline calls carry a W3C traceparent naming the exchange's trace, so a backend can match its logs to the proxy's recordings. A Request step's trace_context setting overrides it. This setting leaves the client's forwarded request alone; a reverse site's own Send traceparent covers that."
    end

    attribute :correlation_header, :string do
      allow_nil? true
      public? true

      constraints max_length: 100, match: ~r/\A[a-zA-Z0-9!#$%&'*+.^_`|~-]+\z/

      description "The request header whose value ties an inbound request to the backend calls made for it, for an integration that hands on an id of its own (x-correlation-id). Each exchange records the header's value, at both proxies, and it can be searched. Stored in lower case; empty means none, and only the W3C trace ties exchanges together."
    end

    attribute :outbound_protocol_preference, :atom do
      description "HTTP protocol preference for outbound connections to backend servers"
      default :http1
      public? true
      constraints one_of: [:http1, :http2]
    end

    attribute :inbound_protocol_preference, :atom do
      description "HTTP protocol preference for inbound connections to the proxy"
      default :http1
      public? true
      constraints one_of: [:http1, :http2]
    end

    attribute :websocket_enabled, :boolean do
      description "Enable WebSocket support for this tenant"
      default false
      public? true
    end

    attribute :allowed_inbound_protocols, {:array, :atom} do
      description "List of allowed inbound protocols for this tenant"
      default [:http1, :https1, :h2c, :h2, :ws, :wss]
      public? true
    end

    attribute :allowed_outbound_protocols, {:array, :atom} do
      description "List of allowed outbound protocols for this tenant"
      default [:http1, :https1, :h2c, :h2]
      public? true
    end

    attribute :protocol_bridging, :atom do
      description "Protocol bridging policy: any, same_only, upgrade_only, explicit"
      default :any
      public? true
      constraints one_of: [:any, :same_only, :upgrade_only, :explicit]
    end

    attribute :allowed_protocol_bridges, {:array, :atom} do
      description "List of allowed protocol bridges when bridging policy is explicit"
      default []
      public? true
    end

    attribute :retry_policy, :atom do
      description "HTTP retry policy for connection errors (disabled, safe, idempotent, all_methods)"
      default :safe
      public? true
      constraints one_of: [:disabled, :safe, :idempotent, :all_methods]
    end

    attribute :enable_response_decompression, :boolean do
      description "Enable automatic decompression of gzip/deflate/brotli responses for storage and inspection"
      default true
      public? true
    end

    # SSL/TLS certificate verification settings
    attribute :ssl_verification_mode, :atom do
      description "SSL certificate verification mode (verify_peer, verify_peer_custom_ca, verify_none)"
      default :verify_peer
      public? true
      constraints one_of: [:verify_peer, :verify_peer_custom_ca, :verify_none]
    end

    attribute :trusted_roots_dropped_policy, :atom do
      description "What happens, for this tenant, to a root Mozilla removed from its root store: inherit (as the installation says) or disable (turned off for this tenant). Set through Alternera.SSL.TrustStore.set_tenant_dropped_policy/3, which also turns off the removed roots the tenant trusts now."
      default :inherit
      allow_nil? false
      public? true
      constraints one_of: [:inherit, :disable]
    end

    attribute :ssl_skip_verification_hostnames, {:array, :string} do
      description "List of hostnames that should skip SSL certificate verification (supports wildcards)"
      default []
      public? true
    end

    # Post-quantum key exchange policy, read by Alternera.SSL.KeyExchangePolicy
    attribute :key_exchange_upstream, :atom do
      description "Key exchange on connections the proxy dials: prefer (offer the post-quantum hybrid first, fall back to classical) or require (only the hybrid groups and TLS 1.3)"
      default :prefer
      allow_nil? false
      public? true
      constraints one_of: [:prefer, :require]
    end

    attribute :key_exchange_upstream_report_only, :boolean do
      description "With key_exchange_upstream require: mark a connection that is not post-quantum as would refuse instead of refusing it"
      default true
      allow_nil? false
      public? true
    end

    attribute :key_exchange_client, :atom do
      description "Key exchange on connections clients open to the proxy (sites and the forward proxy's TLS toward the client): prefer or require (refuse a client that offers no hybrid group)"
      default :prefer
      allow_nil? false
      public? true
      constraints one_of: [:prefer, :require]
    end

    attribute :key_exchange_client_report_only, :boolean do
      description "With key_exchange_client require: mark a client that is not post-quantum as would refuse instead of refusing it"
      default true
      allow_nil? false
      public? true
    end

    attribute :minimum_tls_version, :atom do
      description "The lowest TLS version the proxy uses on a connection it dials or terminates for this tenant: tls12 or tls13"
      default :tls12
      allow_nil? false
      public? true
      constraints one_of: [:tls12, :tls13]
    end

    attribute :key_exchange_exceptions, {:array, :map} do
      description "Per-host exceptions to the key exchange policy: maps with pattern (exact host or *.domain), direction (upstream or client), setting (allow_classical, classical_only or require) and reason"
      default []
      allow_nil? false
      public? true
    end

    attribute :body_inspect_max_bytes, :integer do
      allow_nil? false
      default 1_048_576
      public? true
      constraints min: 0, max: Defaults.body_inspect_max_bytes_ceiling()

      description "Per-tenant cap (bytes) on how much of a request/response body the streaming path will buffer for inspection (matchers, predicates, inline assertions). Above the cap, body inspection is skipped but forwarding still proceeds. Maximum 2097152 (2 MiB), which bounds what one exchange makes the proxy hold in memory; a pipeline that needs a larger body sets its own body_max_bytes."
    end

    attribute :body_matching_enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description "Operator setting. When true, a pipeline or a test (mock or spy) may match on the request body: the proxy buffers a request body, up to body_match_max_bytes, before applying pipelines and matching tests, for requests whose method, host, path, headers and query already satisfy a pipeline or test that has a body condition. When false no request body is buffered for matching and body conditions never match."
    end

    attribute :body_transformations_enabled, :boolean do
      allow_nil? false
      default true
      public? true

      description "Operator setting. When true (the default), a pipeline's body steps run: Transform (text replace, append, prepend or regex; JSON set, remove or merge), a Script that reads or writes a body, and Map. A side whose body steps all stream (Transform with only Replace, Append and Prepend, a Script with each, Map over the root array) is changed as it passes and sent with its length left open; it is not held. Otherwise the body is held: in memory up to spool_threshold_bytes and in a file past it, up to body_inspect_max_bytes, or up to a matched pipeline's body_max_bytes when that is larger (0 is the instance's ceiling on a held body, past which a body is refused). It is decoded (gzip, deflate, br, zstd), transformed, re-compressed with its original coding and only then sent on with a new Content-Length, so the upstream (for a request) or the client (for a response) sees nothing until the whole body has arrived. A body over the tenant's cap or a pipeline's own limit, a coding the proxy cannot decode, a 206 partial response, a text/event-stream response, or a body that would pass the proxy's held-bytes budget is not held: each pipeline's over_limit decides, refuse (the default) failing its first body step with body_too_large for a size or body_unavailable otherwise, bypass forwarding the body untouched, and the pipeline execution records why; a HEAD, 204 or 304 response or a request without a body goes as it is. When false no body step runs: a refusing pipeline's body steps fail with body_unavailable, a bypassing one's are skipped and every body streams; pipelines still apply their other steps."
    end

    attribute :body_match_max_bytes, :integer do
      allow_nil? false
      default 65_536
      public? true
      constraints min: 1, max: Defaults.body_match_max_bytes_ceiling()

      description "Largest request body, in bytes, the proxy buffers before applying a pipeline or matching a test with a body condition. A larger body is forwarded without being matched on its content. Maximum 1048576 (1 MiB): the body is held in memory before the request is forwarded."
    end

    attribute :spool_threshold_bytes, :integer do
      allow_nil? false
      default Defaults.spool_threshold_bytes()
      public? true

      constraints min: Defaults.spool_threshold_min_bytes(),
                  max: Defaults.spool_threshold_max_bytes()

      description "Above this many bytes, a request or response body that a pipeline holds for its body steps is written to the body storage directory (the tenant's date directory, a `<exchange>-held-<side>` file) while the steps run, instead of kept in memory; at or below it the body stays in memory. A Configuration step's `spool_threshold_bytes` replaces it for the requests its pipeline matches. Default 1048576 (1 MiB), at least 65536 (64 KiB), at most 1073741824 (1 GiB)."
    end

    attribute :script_cache_max_entries, :integer do
      allow_nil? false
      default Defaults.script_cache_max_entries()
      public? true
      constraints min: 1, max: Defaults.script_cache_max_entries_ceiling()

      description "How many Script steps this tenant keeps ready to run. A Script step's source is compiled into a Lua state the first time it runs, and that state is kept so later runs skip the compile; this many are kept, the least recently used dropped first. Raise it when the tenant runs more distinct scripts than this, so they are not compiled again and again. Two tenants running the same source share one state. Default 256, at most 2048."
    end

    attribute :pipeline_error_detail, :atom do
      allow_nil? false
      default :none
      public? true
      constraints one_of: [:none, :pipeline, :full]

      description "What the answer to a pipeline failure that no try and no On error answered tells the client. The answer is an OData error: the error's type as code, a message, the request id the monitor shows, and an upstream's own error code and status. none (the default) adds nothing more and gives a fixed sentence as the message, except a Fail step's own message. pipeline adds the pipeline and the step that failed, and the error's own message. full also adds the call a Request step made (method and URL, a secret as its reference) and the upstream's own message. The execution record holds the whole error at every level."
    end

    # T109: Bridge operator controls (FR-013).
    attribute :streaming_bridge_h2_to_h1, :atom do
      allow_nil? true
      default :auto
      public? true
      constraints one_of: [:auto, :force_on, :disabled]

      description """
      How an HTTP/2 request reaches an HTTP/1.1-only upstream. auto (the default) bridges when the
      upstream's protocol and the tenant's outbound settings call for it; force_on always bridges when
      the protocols differ, even when the upstream offers HTTP/2; disabled refuses the request
      (bridge_refusal_action says how).
      """
    end

    attribute :streaming_bridge_h1_to_h2, :atom do
      allow_nil? true
      default :auto
      public? true
      constraints one_of: [:auto, :force_on, :disabled]

      description """
      How an HTTP/1.1 request reaches an HTTP/2 upstream. auto (the default) bridges when
      outbound_protocol_preference and allowed_outbound_protocols call for it; force_on always bridges
      when the protocols differ; disabled refuses the request with 502 and closes the connection.
      """
    end

    attribute :bridge_refusal_action, :atom do
      allow_nil? true
      default :error
      public? true
      constraints one_of: [:error, :retry_on_h1]

      description """
      What an HTTP/2 client gets when the bridging policy or a disabled bridge refuses its request.
      error (the default) answers 502, for a policy refusal and a disabled bridge alike; retry_on_h1
      resets the stream with HTTP_1_1_REQUIRED so a client that supports it retries over HTTP/1.1
      (most libraries do not; use it only with clients known to). An HTTP/1.1 client always gets error.
      """
    end

    # Feature 026: reverse-proxy support. Operator-facing settings, so they
    # belong in @reverse_proxy_fields / :update_reverse_proxy.
    attribute :reverse_proxy_enabled, :boolean do
      allow_nil? false
      default false
      public? true

      description "Serves this tenant's reverse-proxy sites. Every installation has it; no licence is needed."
    end

    attribute :max_reverse_sites, :integer do
      allow_nil? false
      default 10
      public? true
      constraints min: 0

      description "Most reverse-proxy sites this tenant may create. It is checked when a site is created, so lowering it leaves existing sites serving."
    end

    attribute :access_token_lifetime_s, :integer do
      allow_nil? false
      default 600
      public? true
      constraints min: 60, max: 3600

      description "How long an access token from the tenant's token endpoint stays valid, in seconds: 60 to 3600, 600 by default. A client asks for a new one when it runs out; there are no refresh tokens."
    end

    # Partition-based retention (weeks) for table partitioning
    # Partition-based retention (periods, unit = partition_interval). min: 0 —
    # 0 means "keep forever" (automatic time-based cleanup disabled for that
    # table). On the free tier only `http_exchanges_retention` is user-settable
    # and drives every table (see Auth/worker); the rest are `:advanced_retention`.
    attribute :http_exchanges_retention, :integer do
      description "How long HTTP exchanges are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.retention_default/0
      public? true
      constraints min: 0
    end

    attribute :websocket_sessions_retention, :integer do
      description "How long WebSocket sessions and messages are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.websocket_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :pipeline_executions_retention, :integer do
      description "How long pipeline executions are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.pipeline_executions_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :test_executions_retention, :integer do
      description "How long test executions are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.test_executions_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :passthrough_stats_retention, :integer do
      description "How long passthrough stats are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.passthrough_stats_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :certificate_errors_retention, :integer do
      description "How long certificate errors are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.certificate_errors_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :performance_metrics_retention, :integer do
      description "How long performance metrics are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.performance_metrics_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :inbound_connections_retention, :integer do
      description "How long inbound connections are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.inbound_connections_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :outbound_connections_retention, :integer do
      description "How long outbound connections are kept, in the tenant's partition unit (weeks unless the partition interval was changed); 0 keeps them forever."
      allow_nil? false
      default &Defaults.outbound_connections_retention_default/0
      public? true
      constraints min: 0
    end

    attribute :cleanup_interval_hours, :integer do
      description "Hours between data cleanup runs for this tenant, 1 to 168; empty takes the installation default of 1."
      allow_nil? true
      public? true
      constraints min: 1, max: 168
    end

    # Compiled pipeline/mock/spy module versions kept per kind by
    # Alternera.CompiledVersionPruner (DataCleanupWorker). The active
    # version and any version pinned on a client are always kept on top.
    attribute :compiled_versions_to_keep, :integer do
      description "Compiled pipeline/mock/spy versions to keep per kind; older ones are pruned by data cleanup (0 = keep every version)"
      allow_nil? false
      default &Defaults.compiled_versions_to_keep/0
      public? true
      constraints min: 0
    end

    attribute :release_control, :boolean do
      description "When true, a saved or imported pipeline waits for a release before requests in no environment run it; when false, a save goes live at once."
      allow_nil? false
      default false
      public? true
    end

    attribute :features_off, {:array, :string} do
      description "The features the tenant has off (Alternera.TenantFeatures); every other one is on."
      allow_nil? false
      # `TenantFeatures.off_by_default/0`, written out: that module names this one.
      default ["simulator"]
      public? true
    end

    attribute :pipelines_on_at, :utc_datetime_usec do
      description "When Pipelines was last turned on again (Alternera.TenantFeatures); nil when it never was off."
    end

    # Rate limiting attributes
    attribute :rate_limit_enabled, :boolean do
      description "Enable rate limiting for this tenant"
      allow_nil? false
      default false
      public? true
    end

    # HTTP rate limit thresholds
    attribute :rate_limit_http_per_second, :integer do
      description "Maximum HTTP requests per second"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_http_per_minute, :integer do
      description "Maximum HTTP requests per minute"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_http_per_hour, :integer do
      description "Maximum HTTP requests per hour"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_http_per_day, :integer do
      description "Maximum HTTP requests per day"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_http_per_week, :integer do
      description "Maximum HTTP requests per week"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_http_per_month, :integer do
      description "Maximum HTTP requests per month"
      allow_nil? true
      public? true
      constraints min: 1
    end

    # WebSocket rate limit thresholds
    attribute :rate_limit_websocket_per_second, :integer do
      description "Maximum WebSocket messages per second"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_websocket_per_minute, :integer do
      description "Maximum WebSocket messages per minute"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_websocket_per_hour, :integer do
      description "Maximum WebSocket messages per hour"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_websocket_per_day, :integer do
      description "Maximum WebSocket messages per day"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_websocket_per_week, :integer do
      description "Maximum WebSocket messages per week"
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :rate_limit_websocket_per_month, :integer do
      description "Maximum WebSocket messages per month"
      allow_nil? true
      public? true
      constraints min: 1
    end

    # Persistence configuration (which counters survive restarts)
    attribute :rate_limit_persist_second, :boolean do
      description "Persist per-second counters across restarts"
      allow_nil? false
      default false
      public? true
    end

    attribute :rate_limit_persist_minute, :boolean do
      description "Persist per-minute counters across restarts"
      allow_nil? false
      default false
      public? true
    end

    attribute :rate_limit_persist_hour, :boolean do
      description "Persist per-hour counters across restarts"
      allow_nil? false
      default true
      public? true
    end

    attribute :rate_limit_persist_day, :boolean do
      description "Persist per-day counters across restarts"
      allow_nil? false
      default true
      public? true
    end

    attribute :rate_limit_persist_week, :boolean do
      description "Persist per-week counters across restarts"
      allow_nil? false
      default true
      public? true
    end

    attribute :rate_limit_persist_month, :boolean do
      description "Persist per-month counters across restarts"
      allow_nil? false
      default true
      public? true
    end

    # Connection pool tuning settings (nullable - nil means use global default)

    # Retired: the legacy pool's size. Not accepted by any action and not read;
    # the streaming pool's size is `streaming_h1_pool_size`. Column kept.
    attribute :http1_pool_size, :integer do
      description "Retired — not read; use streaming_h1_pool_size"
      allow_nil? true
      public? true
      constraints min: 1, max: 200
    end

    attribute :http1_pool_timeout_ms, :integer do
      description "HTTP/1.1 pool checkout timeout in milliseconds (empty = installation default)"
      allow_nil? true
      public? true
      constraints min: 100, max: 60_000
    end

    attribute :http1_idle_timeout_ms, :integer do
      description "HTTP/1.1 connection idle timeout in milliseconds (empty = installation default)"
      allow_nil? true
      public? true
      constraints min: 1_000, max: 300_000
    end

    attribute :http2_max_connections_per_host, :integer do
      description "Most upstream HTTP/2 connections the proxy opens to one host (per scheme, port and client identity) for this tenant; at the limit new streams share the least-loaded connection (empty = installation default 20). A reverse site's own upstream has connections of the site's, as many again, or the site's Upstream HTTP/2 connections when it sets them"
      allow_nil? true
      public? true
      constraints min: 1, max: 50
    end

    attribute :http2_busy_threshold, :float do
      description "Share of an upstream HTTP/2 connection's advertised stream limit at which the proxy opens another connection instead of reusing it (empty = installation default 0.8)"
      allow_nil? true
      public? true
      constraints min: 0.1, max: 1.0
    end

    # Retired legacy-pool knobs: not accepted by any action and not read.
    # The streaming path has no request queue or retry loop; a stream that
    # finds no capacity is refused at once. Columns kept for stored rows.
    attribute :http2_queue_timeout_ms, :integer do
      description "Retired — not read; the streaming path has no request queue"
      allow_nil? true
      public? true
      constraints min: 0, max: 60_000
    end

    attribute :http2_retry_max_attempts, :integer do
      description "Retired — not read; the streaming path has no retry loop"
      allow_nil? true
      public? true
      constraints min: 0, max: 10
    end

    attribute :http2_retry_wait_increment_ms, :integer do
      description "Retired — not read; the streaming path has no retry loop"
      allow_nil? true
      public? true
      constraints min: 100, max: 10_000
    end

    attribute :http2_fallback_to_http1, :boolean do
      description "Serve a request over HTTP/1.1 when every upstream HTTP/2 connection to the host is at the connection limit and full; false refuses it instead (empty = installation default true)"
      allow_nil? true
      public? true
    end

    attribute :http2_idle_timeout_ms, :integer do
      description "How long an upstream HTTP/2 connection with no open stream stays open before the proxy closes it, in milliseconds (empty = installation default 30000)"
      allow_nil? true
      public? true
      constraints min: 10_000, max: 900_000
    end

    attribute :read_timeout_ms, :integer do
      description "Read timeout in milliseconds - timeout between receiving data chunks (empty = installation default)"
      allow_nil? true
      public? true
      constraints min: 1_000, max: 600_000
    end

    attribute :inbound_body_min_rate_bytes_per_sec, :integer do
      description "Minimum inbound request-body rate in bytes per second, measured only while the proxy is waiting on the client. An upload below the floor is refused. 0 disables the floor (empty = installation default)"
      allow_nil? true
      public? true
      constraints min: 0, max: 100_000_000
    end

    # Retired legacy-pool knob: not accepted by any action and not read (the
    # streaming path bounds a stream by `read_timeout_ms`). Column kept.
    attribute :http2_call_timeout_ms, :integer do
      description "Retired — not read; read_timeout_ms bounds a stream"
      allow_nil? true
      public? true
      constraints min: 1_000, max: 120_000
    end

    # Upstream connect timeout — the TCP/TLS/H2 handshake window for opening a
    # NEW outbound connection (distinct from the pool *checkout* wait in
    # http1_pool_timeout_ms). Applies to the H2 holder acquire, the H1->H2
    # bridge translator start guard, and the WebSocket upstream connect.
    attribute :upstream_connect_timeout_ms, :integer do
      description "Upstream connect (TCP/TLS/H2 handshake) timeout in milliseconds (empty = installation default 10s)"
      allow_nil? true
      public? true
      constraints min: 100, max: 120_000
    end

    # Inbound HTTP/2 stream limit
    attribute :inbound_http2_max_concurrent_streams, :integer do
      description "Max concurrent HTTP/2 streams from client (empty = installation default 128)"
      allow_nil? true
      public? true
      constraints min: 1, max: 1_000
    end

    attribute :streaming_h1_pool_size, :integer do
      description "Connections the proxy keeps per upstream host, port and scheme for HTTP/1.1 (empty = installation default of 16). Read when a pool is spawned; saving the card recreates the tenant's pools so the new size applies to the next request."
      allow_nil? true
      public? true
      constraints min: 1, max: 32
    end

    # Body storage limits
    attribute :body_max_size_bytes, :integer do
      description "Maximum body size to store in bytes (empty = installation default, 0 = no limit)"
      allow_nil? true
      public? true
      constraints min: 0, max: 524_288_000
    end

    attribute :recorded_files_max_bytes, :integer do
      description "Most bytes of body files the tenant may have on disk: recorded bodies, WebSocket messages and mocks' body files (empty = installation default of 50 GB, 0 = no limit). When it is reached, traffic is still recorded, with large bodies cut short. Super admins only."
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :documents_max_bytes, :integer do
      description "Most bytes of uploaded documents the tenant may have (empty = installation default of 5 GB, 0 = no limit). When it is reached, an upload is refused. Super admins only."
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :simulation_copies_max_bytes, :integer do
      description "Most bytes of recorded windows the tenant's simulations may keep (empty = installation default of 5 GB, 0 = no limit). When it is reached, no new window is copied. Super admins only."
      allow_nil? true
      public? true
      constraints min: 0
    end

    # WebSocket limits
    attribute :websocket_max_body_size_bytes, :integer do
      description "Maximum WebSocket message body size to store in bytes (empty = installation default, 0 = no limit)"
      allow_nil? true
      public? true
      constraints min: 0, max: 524_288_000
    end

    # Monitor settings
    attribute :monitor_max_scan_rows, :integer do
      description "Maximum rows the monitor will scan when column filters are active, and the most the HTTP tab's statistics cards cover (empty = installation default 1,000,000)"
      allow_nil? true
      public? true
      constraints min: 1_000, max: 10_000_000
    end

    attribute :search_sort_row_threshold, :integer do
      description "Largest result set the Search page sorts by a column other than Timestamp (empty = installation default, `sort_row_threshold`, 100,000)"
      allow_nil? true
      public? true
      constraints min: 1_000, max: 10_000_000
    end

    # Pipeline Store and cache settings (spec 062)
    attribute :store_default_ttl_seconds, :integer do
      description "Default time to live of a Store or cache entry in seconds, when the write names none (empty = 300; 0 = never expires)"
      allow_nil? true
      public? true
      constraints min: 0, max: 31_536_000
    end

    attribute :store_max_entries, :integer do
      description "Most entries one named store holds (empty = 10,000)"
      allow_nil? true
      public? true
      constraints min: 1, max: 1_000_000
    end

    attribute :store_max_value_bytes, :integer do
      description "Largest single Store value in bytes (empty = 1 MiB)"
      allow_nil? true
      public? true
      constraints min: 1024, max: 16_777_216
    end

    attribute :store_tenant_max_bytes, :integer do
      description "Most memory all stores of the tenant hold together on one proxy instance, in bytes (empty = 64 MiB)"
      allow_nil? true
      public? true
      constraints min: 1_048_576, max: 4_294_967_296
    end

    attribute :store_tenant_max_entries, :integer do
      description "Most entries all stores of the tenant hold together (empty = 100,000)"
      allow_nil? true
      public? true
      constraints min: 1, max: 10_000_000
    end

    attribute :cache_max_body_bytes, :integer do
      description "Largest response body a cache will keep in bytes (empty = 50 MiB; 0 = no response caching)"
      allow_nil? true
      public? true
      constraints min: 0, max: 2_147_483_648
    end

    attribute :cache_spill_threshold_bytes, :integer do
      description "Cached response bodies above this size go to a file instead of memory, in bytes (empty = 256 KiB)"
      allow_nil? true
      public? true
      constraints min: 0, max: 16_777_216
    end

    attribute :cache_wait_ms, :integer do
      description "How long a request waits for another request already filling the same cache entry, in milliseconds (empty = 5000; 0 = do not wait)"
      allow_nil? true
      public? true
      constraints min: 0, max: 60_000
    end

    attribute :max_trigger_runs, :integer do
      allow_nil? false
      default 20
      public? true
      constraints min: 0, max: 1_000

      description "Most trigger runs this tenant may have in flight at once: the sum of max_parallel over its enabled triggers. Checked when a trigger is saved or enabled, so lowering it leaves running triggers running. Default 20."
    end

    attribute :max_async_runs, :integer do
      allow_nil? false
      default 50
      public? true
      constraints min: 0, max: 10_000

      description "Most runs the tenant's Async steps may have in flight at once on one node; a step that finds none free fails with async_full, or is skipped when its when_full is skip. 0 starts none. Default 50."
    end

    # Connection quota settings
    attribute :max_concurrent_connections, :integer do
      description "Maximum concurrent proxy connections for this tenant (empty = unlimited, minimum 1)"
      allow_nil? true
      public? true
      constraints min: 1
    end

    # Testing settings
    # Not masking (display) and not redaction (storage): this decides what a
    # mock built from a recorded exchange is allowed to SERVE. Applied once, at
    # creation — the stored mock is what it sends. `Set-Cookie` by default,
    # because serving a recorded one hands a captured session identifier to
    # whoever hits the mock; a tenant deliberately mocking a login endpoint
    # removes it.
    attribute :strip_mock_response_headers, {:array, :string} do
      description "Response header names never copied into a mock created from an exchange"
      allow_nil? false
      default ["set-cookie"]
      public? true
    end

    attribute :default_test_organize_by, {:array, :string} do
      description "Default label keys for organizing the test list tree view"
      # Every test built from an exchange carries host, path and method labels
      # (`Testing.TestFromExchange.default_labels/2`), so a new tenant's test
      # list groups by them out of the box rather than opening as one flat list.
      default ["host", "path", "method"]
      public? true
    end

    attribute :default_pipeline_organize_by, {:array, :string} do
      description "Default label keys for organizing the pipeline list tree view; keys no pipeline carries are skipped, empty means host"
      allow_nil? false
      default []
      public? true
    end

    attribute :default_search_organize_by, {:array, :string} do
      description "Default keys for organizing the Search tree view; each search type keeps the keys it can group by, empty or none left means that type's own default"
      allow_nil? false
      default []
      public? true
    end

    attribute :auto_mock_create_enabled, :boolean do
      description "Whether auto-mock CREATE via ALTERNERA-TEST-CREATE header is enabled"
      allow_nil? false
      default true
      public? true
    end

    attribute :auto_mock_update_enabled, :boolean do
      description "Whether auto-mock UPDATE via ALTERNERA-TEST-UPDATE header is enabled"
      allow_nil? false
      default true
      public? true
    end

    attribute :auto_mock_delete_enabled, :boolean do
      description "Whether auto-mock DELETE via ALTERNERA-TEST-DELETE header is enabled"
      allow_nil? false
      default true
      public? true
    end

    attribute :ignored_diff_patterns, :map do
      description "Tenant-wide ignore rules for staleness diff checking. Same structure as test-level ignored_diff_patterns."
      public? true
      default %{}
    end

    # Deliberately SEPARATE from ignored_diff_patterns above. Staleness
    # ignoring answers "don't tell me this mock is stale"; assertion ignoring
    # answers "don't fail my test". A tenant may well want one without the
    # other, and folding assertions into the staleness list would silently
    # change test outcomes for every tenant that already configured one.
    attribute :assertion_ignored_field_patterns, {:array, :map} do
      description "Tenant-wide JSON paths dropped from BOTH sides of every request/response body equals assertion before comparing. Each entry is a map with a path key (e.g. $.created_date) and an optional reason."
      allow_nil? false
      default []
      public? true
    end

    # Free, as staleness detection is: switching a kind off is no tuning.
    # Off, neither the scheduled scan nor an on-demand check looks at that
    # kind; update candidates already found stay until reviewed.
    attribute :mock_staleness_enabled, :boolean do
      description "Whether mocks are checked for staleness, by the scheduled scan and on demand"
      allow_nil? false
      default true
      public? true
    end

    attribute :pipeline_test_staleness_enabled, :boolean do
      description "Whether pipeline tests' recorded answers (stubs) are checked for staleness, by the scheduled scan and on demand"
      allow_nil? false
      default true
      public? true
    end

    attribute :staleness_sample_size, :integer do
      description "Max update candidates created per test per staleness check (random sample size)"
      allow_nil? false
      default 10
      public? true
      constraints min: 1, max: 100
    end

    attribute :staleness_similarity_threshold, :float do
      description "Minimum similarity score (0.0-1.0) for an exchange to count as a staleness match"
      allow_nil? false
      default 0.7
      public? true
      constraints min: 0.0, max: 1.0
    end

    attribute :staleness_window_hours, :integer do
      description "How far back (hours) the staleness check looks for similar exchanges"
      allow_nil? false
      default 24
      public? true
      constraints min: 1, max: 720
    end

    attribute :staleness_check_interval_hours, :integer do
      description "Minimum hours between automated staleness checks of the same test"
      allow_nil? false
      default 4
      public? true
      constraints min: 1, max: 168
    end

    attribute :staleness_max_pending_candidates, :integer do
      description "Pending update-candidate cap per test; checks are skipped above it"
      allow_nil? false
      default 10
      public? true
      constraints min: 1, max: 100
    end

    # Partition interval setting (immutable after creation)
    attribute :partition_interval, :atom do
      description "Partition interval for time-based partitions (day, week, month). Changing only affects new partitions."
      allow_nil? false
      default :week
      public? true
      constraints one_of: [:day, :week, :month]
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    # Members only: a guest's membership (role `:guest`) is left out, so
    # every policy that asks `exists(tenant.memberships, ...)` refuses a guest
    # (`Preparations.LeaveOutGuests`).
    has_many :memberships, Alternera.Accounts.UserTenantMembership do
      filter expr(role != :guest)
    end

    has_many :clients, Alternera.Accounts.Client
    has_many :http_exchanges, Alternera.Proxy.HttpExchange
    has_many :api_keys, Alternera.Accounts.ApiKey
    has_many :certificates, Alternera.SSL.TenantCertificate

    # SSL/TLS certificate verification
    has_many :certificate_errors, Alternera.Proxy.CertificateError

    # For AshAuthentication API key strategy
    has_many :valid_api_keys, Alternera.Accounts.ApiKey do
      filter expr(valid)
    end
  end

  aggregates do
    count :member_count, :memberships do
      filter expr(disabled == false)
      description "Number of active members in this tenant"
      public? true
    end

    count :api_key_count, :valid_api_keys do
      description "Number of valid API keys for this tenant"
      public? true
    end
  end

  identities do
    identity :unique_name, [:name]
    identity :unique_slug, [:slug]
  end

  @http_rate_limit_fields [
    :rate_limit_http_per_second,
    :rate_limit_http_per_minute,
    :rate_limit_http_per_hour,
    :rate_limit_http_per_day,
    :rate_limit_http_per_week,
    :rate_limit_http_per_month
  ]

  @websocket_rate_limit_fields [
    :rate_limit_websocket_per_second,
    :rate_limit_websocket_per_minute,
    :rate_limit_websocket_per_hour,
    :rate_limit_websocket_per_day,
    :rate_limit_websocket_per_week,
    :rate_limit_websocket_per_month
  ]

  # Custom validation function for rate limits
  def validate_rate_limits(changeset, _context) do
    if Ash.Changeset.get_attribute(changeset, :rate_limit_enabled) do
      validate_has_rate_limit(changeset)
    else
      :ok
    end
  end

  defp validate_has_rate_limit(changeset) do
    has_http = has_any_rate_limit?(changeset, @http_rate_limit_fields)
    has_websocket = has_any_rate_limit?(changeset, @websocket_rate_limit_fields)

    if has_http || has_websocket do
      :ok
    else
      {:error,
       field: :rate_limit_enabled,
       message: "At least one rate limit must be configured when rate limiting is enabled"}
    end
  end

  defp has_any_rate_limit?(changeset, fields) do
    Enum.any?(fields, fn field ->
      Ash.Changeset.get_attribute(changeset, field) != nil
    end)
  end

  # Custom validation function for http_exchanges_retention bounds
  def validate_http_exchanges_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :http_exchanges_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :http_exchanges_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :http_exchanges_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for websocket_sessions_retention bounds
  def validate_websocket_sessions_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :websocket_sessions_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :websocket_sessions_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :websocket_sessions_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for pipeline_executions_retention bounds
  def validate_pipeline_executions_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :pipeline_executions_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :pipeline_executions_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :pipeline_executions_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for test_executions_retention bounds
  def validate_test_executions_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :test_executions_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :test_executions_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :test_executions_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for passthrough_stats_retention bounds
  def validate_passthrough_stats_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :passthrough_stats_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :passthrough_stats_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :passthrough_stats_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for certificate_errors_retention bounds
  def validate_certificate_errors_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :certificate_errors_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :certificate_errors_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :certificate_errors_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  # Custom validation function for performance_metrics_retention bounds
  def validate_performance_metrics_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :performance_metrics_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :performance_metrics_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :performance_metrics_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  def validate_inbound_connections_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :inbound_connections_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :inbound_connections_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :inbound_connections_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  def validate_outbound_connections_retention(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :outbound_connections_retention) do
      nil ->
        :ok

      value ->
        interval = Ash.Changeset.get_attribute(changeset, :partition_interval) || :week
        {min, max} = Defaults.retention_bounds(interval)

        cond do
          value < min ->
            {:error,
             field: :outbound_connections_retention, message: "must be at least #{min} period(s)"}

          value > max ->
            {:error,
             field: :outbound_connections_retention, message: "must be at most #{max} period(s)"}

          true ->
            :ok
        end
    end
  end

  @valid_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @valid_outbound_protocols [:http1, :https1, :h2c, :h2]
  @valid_protocol_bridges [
    :http1_http1,
    :http1_h2c,
    :h2c_http1,
    :h2c_h2c,
    :https1_https1,
    :https1_h2,
    :h2_https1,
    :h2_h2
  ]

  @doc "The protocols `allowed_inbound_protocols` may list."
  def valid_inbound_protocols, do: @valid_inbound_protocols

  @doc "The protocols `allowed_outbound_protocols` may list."
  def valid_outbound_protocols, do: @valid_outbound_protocols

  @doc "The bridges `allowed_protocol_bridges` may list."
  def valid_protocol_bridges, do: @valid_protocol_bridges

  @doc """
  Which licensed feature gates which settings fields — the one table behind
  the `ChangingAnyAttribute` + `FeatureEnabled` policies above and behind
  `strip_unlicensed_settings/1`, so a surface that bypasses the policies
  (the MCP tools run with `authorize?: false`; the importer with no actor)
  gates exactly what the policies gate.
  """
  @spec licensed_settings_gates() :: [{atom(), [atom()]}]
  def licensed_settings_gates do
    [
      {:rate_limiting, @rate_limit_fields},
      {:advanced_retention, @advanced_retention_fields},
      {:advanced_staleness, @advanced_staleness_fields},
      {:masking_access, @masking_access_fields}
    ]
  end

  @doc """
  Drops from `attrs` (atom keys) every licensed settings field that is set to
  a NON-default value while its feature is not enabled, and reports what was
  dropped as `[{feature, fields}]`.

  Same rule as the policies: only a move AWAY from the free-tier default is
  gated, so reverting a field to its default stays possible after a license
  lapse. A caller that wants the free-tier fields of a mixed block to land
  applies the kept map; a policy would have refused the whole changeset.
  """
  @spec strip_unlicensed_settings(map()) :: {map(), [{atom(), [atom()]}]}
  def strip_unlicensed_settings(attrs) when is_map(attrs) do
    Enum.reduce(licensed_settings_gates(), {attrs, []}, fn {feature, fields}, {kept, stripped} ->
      gated =
        Enum.filter(fields, fn field ->
          Map.has_key?(kept, field) and
            Alternera.Licensing.sets_non_default?(__MODULE__, field, Map.get(kept, field))
        end)

      if gated != [] and not Alternera.Licensing.feature_enabled?(feature) do
        {Map.drop(kept, gated), stripped ++ [{feature, gated}]}
      else
        {kept, stripped}
      end
    end)
  end

  @doc "Every field the `:update_retention` action accepts (retention, cleanup cadence, compiled versions kept)."
  @spec retention_fields() :: [atom()]
  def retention_fields, do: @retention_fields

  @doc """
  The single source of truth for every focused settings-field group: each
  `{group, action, fields}` triple names a settings concern, the tenant
  update action that accepts it, and the exact attributes in that group.

  Every other settings surface — export/import, the MCP settings tools,
  and any guard tests that check for drift — derives its field lists from
  this function instead of hand-copying them. Adding a new settings field
  group means adding a triple here (and nowhere else).
  """
  @spec settings_field_groups() :: [{atom(), atom(), [atom()]}]
  def settings_field_groups do
    [
      {:basic, :update_basic, @basic_fields},
      {:masking, :update_masking, @masking_fields},
      {:recording, :update_recording, @recording_fields},
      {:protocol, :update_protocol, @protocol_fields},
      {:retention, :update_retention, @retention_fields},
      {:rate_limits, :update_rate_limits, @rate_limit_fields},
      {:pool, :update_pool_settings, @pool_tuning_fields},
      {:storage, :update_storage_settings, @storage_tuning_fields},
      {:monitor, :update_monitor, @monitor_fields},
      {:connection_quota, :update_connection_quota, @connection_quota_fields},
      {:store, :update_store, @store_fields},
      {:triggers, :update_triggers, @trigger_fields},
      {:async, :update_async, @async_fields},
      {:testing, :update_testing, @testing_fields},
      {:tree_views, :update_tree_views, @tree_view_fields},
      {:reverse_proxy, :update_reverse_proxy, @reverse_proxy_fields}
    ]
  end

  @doc "Every settings field across all groups (the union list accepted by the combined create/update actions)."
  @spec settings_fields() :: [atom()]
  def settings_fields, do: @tenant_settings_fields

  @doc """
  The partition interval actually in force for a tenant.

  `partition_interval` is part of the licensed `:advanced_retention` feature.
  When that feature is disabled the interval is fixed at `:week` regardless of
  any value stored while the tenant was licensed — matching the free-tier
  contract in `docs/LICENSED_FEATURES.md`. Partition creation, maintenance, and
  cleanup all read the interval through this function so they agree on a single
  value; without it a downgraded tenant's stale `:day`/`:month` interval would
  silently reinterpret the free-tier retention number under the wrong unit.
  """
  @spec effective_partition_interval(t()) :: :day | :week | :month
  def effective_partition_interval(%__MODULE__{partition_interval: interval}) do
    if Alternera.Licensing.feature_enabled?(:advanced_retention) do
      interval || :week
    else
      :week
    end
  end

  def validate_allowed_inbound_protocols(changeset, _context) do
    protocols = Ash.Changeset.get_attribute(changeset, :allowed_inbound_protocols)

    cond do
      is_nil(protocols) ->
        :ok

      protocols == [] ->
        {:error, field: :allowed_inbound_protocols, message: "must not be empty"}

      true ->
        invalid = Enum.reject(protocols, &(&1 in @valid_inbound_protocols))

        cond do
          invalid != [] ->
            {:error,
             field: :allowed_inbound_protocols,
             message: "contains invalid protocols: #{Enum.map_join(invalid, ", ", &to_string/1)}"}

          :ws in protocols and :http1 not in protocols ->
            {:error,
             field: :allowed_inbound_protocols,
             message: ":ws requires :http1 to be in the allowed list"}

          :wss in protocols and :https1 not in protocols ->
            {:error,
             field: :allowed_inbound_protocols,
             message: ":wss requires :https1 to be in the allowed list"}

          true ->
            :ok
        end
    end
  end

  def validate_allowed_outbound_protocols(changeset, _context) do
    protocols = Ash.Changeset.get_attribute(changeset, :allowed_outbound_protocols)

    cond do
      is_nil(protocols) ->
        :ok

      protocols == [] ->
        {:error, field: :allowed_outbound_protocols, message: "must not be empty"}

      true ->
        invalid = Enum.reject(protocols, &(&1 in @valid_outbound_protocols))

        if invalid != [] do
          {:error,
           field: :allowed_outbound_protocols,
           message: "contains invalid protocols: #{Enum.map_join(invalid, ", ", &to_string/1)}"}
        else
          :ok
        end
    end
  end

  def validate_allowed_protocol_bridges(changeset, _context) do
    bridging = Ash.Changeset.get_attribute(changeset, :protocol_bridging)
    bridges = Ash.Changeset.get_attribute(changeset, :allowed_protocol_bridges)

    if bridging == :explicit and is_list(bridges) do
      if bridges == [] do
        {:error,
         field: :allowed_protocol_bridges,
         message: "must contain at least one bridge when policy is :explicit"}
      else
        invalid = Enum.reject(bridges, &(&1 in @valid_protocol_bridges))

        if invalid != [] do
          {:error,
           field: :allowed_protocol_bridges,
           message: "contains invalid bridges: #{Enum.map_join(invalid, ", ", &to_string/1)}"}
        else
          :ok
        end
      end
    else
      :ok
    end
  end

  # The correlation header must be a header that can carry one request's id
  # and whose value may be kept in a searchable column.
  def validate_correlation_header(changeset, _context) do
    case Ash.Changeset.fetch_change(changeset, :correlation_header) do
      {:ok, name} when is_binary(name) ->
        if CorrelationHeaderName.refused?(HeaderUtils.lower_value(name)) do
          {:error,
           field: :correlation_header,
           message:
             "cannot be #{name}: it is a credential, a header the proxy or the connection " <>
               "writes, or one of Alternera's own. Name the header that carries the request's id"}
        else
          :ok
        end

      _unchanged_or_cleared ->
        :ok
    end
  end

  @doc "Lower-cases the correlation header's name (see the change's note)."
  def normalise_correlation_header(changeset, _context) do
    case Ash.Changeset.fetch_change(changeset, :correlation_header) do
      {:ok, name} when is_binary(name) ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :correlation_header,
          HeaderUtils.lower_value(name)
        )

      _unchanged_or_cleared ->
        changeset
    end
  end

  # Custom validation for user-entered body regex patterns.
  #
  # Invalid patterns must be rejected at write time: on the hot path a redaction
  # pattern that fails to compile causes the body to be stored UNREDACTED
  # (a security gap). Validating here means the settings UI surfaces the compile
  # error instead of the operator discovering it via leaked data.
  #
  # Mask patterns are also run by Postgres: while `allow_filter_on_masked_data`
  # is off, `Alternera.MaskedSearch` removes their matches from the
  # bodies a search scans with `regexp_replace`, and Postgres's regex dialect
  # is not PCRE. A changed mask pattern must use the syntax on which Postgres
  # matches at least what the screen masks, and Postgres must accept it —
  # otherwise the difference would stay searchable. Checked only when the
  # list changes: the Postgres probe is a round trip.
  def validate_body_patterns(changeset, _context) do
    mask = Ash.Changeset.get_attribute(changeset, :mask_body_patterns)
    redact = Ash.Changeset.get_attribute(changeset, :redact_body_patterns)

    with :ok <- validate_pattern_list(mask, :mask_body_patterns),
         :ok <- validate_pattern_list(redact, :redact_body_patterns) do
      if Ash.Changeset.changing_attribute?(changeset, :mask_body_patterns) do
        validate_postgres_pattern_list(mask, :mask_body_patterns)
      else
        :ok
      end
    end
  end

  # One query for the whole list (`MaskedSearch.pattern_problems/1`); only a
  # list Postgres rejects is asked about pattern by pattern.
  defp validate_postgres_pattern_list(patterns, field) when is_list(patterns) do
    case Hooks.mask_pattern_problems(patterns) do
      [] ->
        :ok

      [{pattern, reason} | _rest] ->
        {:error,
         field: field,
         message:
           "pattern #{inspect(pattern)} cannot be used to keep masked values " <>
             "out of search: #{reason}"}
    end
  end

  defp validate_postgres_pattern_list(_patterns, _field), do: :ok

  defp validate_pattern_list(patterns, field) when is_list(patterns) do
    Enum.reduce_while(patterns, :ok, fn pattern, :ok ->
      case Regex.compile(pattern) do
        {:ok, _regex} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt,
           {:error,
            field: field, message: "invalid regex pattern #{inspect(pattern)}: #{inspect(reason)}"}}
      end
    end)
  end

  defp validate_pattern_list(_patterns, _field), do: :ok

  # The four tenant host lists accept an exact host or a `*.domain`
  # (`HostPattern`, tiers `[:exact, :suffix]`); a glob, a regex or `*` is
  # refused here because the matchers that read these lists
  # (`HostPattern.host_in_list?/2`, the TLS skip list) would ignore it.
  # Checked only for a list the action changes, so an entry stored before
  # the rule existed does not block unrelated updates.
  @host_list_fields [
    :ignored_hosts,
    :recorded_hosts,
    :save_large_payload_to_file_domains,
    :ssl_skip_verification_hostnames
  ]

  @doc false
  def normalise_key_exchange_exceptions(changeset, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :key_exchange_exceptions) do
      exceptions = Ash.Changeset.get_attribute(changeset, :key_exchange_exceptions) || []

      case KeyExchangeExceptions.validate(exceptions) do
        {:ok, normalised} ->
          Ash.Changeset.force_change_attribute(changeset, :key_exchange_exceptions, normalised)

        {:error, message} ->
          Ash.Changeset.add_error(changeset, field: :key_exchange_exceptions, message: message)
      end
    else
      changeset
    end
  end

  @doc false
  def validate_host_lists(changeset, _context) do
    Enum.reduce_while(@host_list_fields, :ok, fn field, :ok ->
      if Ash.Changeset.changing_attribute?(changeset, field) do
        case validate_host_list(Ash.Changeset.get_attribute(changeset, field), field) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp validate_host_list(entries, field) when is_list(entries) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case HostPattern.validate(entry, tiers: [:exact, :suffix]) do
        :ok when is_binary(entry) ->
          {:cont, :ok}

        _error ->
          {:halt,
           {:error,
            field: field,
            message:
              "#{inspect(entry)} is not a host name or *.domain " <>
                "(use example.com for that host, *.example.com for every host below it)"}}
      end
    end)
  end

  defp validate_host_list(_entries, _field), do: :ok
end
