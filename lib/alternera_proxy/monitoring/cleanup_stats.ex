defmodule AlterneraProxy.Monitoring.CleanupStats do
  @moduledoc """
  Tracks statistics for data cleanup operations.

  Records information about cleanup runs including what was deleted,
  storage freed, duration, and any errors encountered.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Monitoring,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "cleanup_stats"
    repo AlterneraProxy.Repo
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :cleanup_date,
        :http_exchanges_deleted,
        :websocket_sessions_deleted,
        :websocket_messages_deleted,
        :pipeline_executions_deleted,
        :passthrough_stats_deleted,
        :certificate_errors_deleted,
        :test_executions_deleted,
        :notifications_deleted,
        :files_deleted,
        :compiled_versions_deleted,
        :source_versions_deleted,
        :storage_freed_mb,
        :duration_seconds,
        :status,
        :error_details
      ]
    end
  end

  policies do
    # Allow system operations (background jobs, cleanup workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read cleanup stats for their tenant
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Only system can create cleanup stats (via background jobs)
    policy action_type(:create) do
      forbid_if always()
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/alternera_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
      description "Tenant this cleanup ran for"
    end

    attribute :cleanup_date, :date do
      allow_nil? false
      public? true
      description "Date cleanup was performed (one record per day per tenant)"
    end

    attribute :http_exchanges_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of HTTP exchange records deleted"
    end

    attribute :websocket_sessions_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of WebSocket session records deleted"
    end

    attribute :websocket_messages_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of WebSocket message records deleted"
    end

    attribute :pipeline_executions_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of pipeline execution records deleted"
    end

    attribute :passthrough_stats_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of passthrough statistics records deleted"
    end

    attribute :certificate_errors_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of certificate error records deleted"
    end

    attribute :test_executions_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of test execution records deleted"
    end

    attribute :notifications_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of acknowledged notification records deleted"
    end

    attribute :compiled_versions_deleted, :integer do
      description "Compiled pipeline/mock/spy module versions pruned (CompiledVersionPruner)"
      default 0
      public? true
    end

    attribute :source_versions_deleted, :integer do
      description "Versions of deleted pipelines, mocks and spies removed (DeletedVersionPruner)"
      default 0
      public? true
    end

    attribute :files_deleted, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Number of body files deleted from disk"
    end

    attribute :storage_freed_mb, :float do
      allow_nil? false
      default 0.0
      public? true
      constraints min: 0.0
      description "Storage space freed in megabytes"
    end

    attribute :duration_seconds, :integer do
      allow_nil? true
      public? true
      description "How long cleanup took in seconds"
    end

    attribute :status, :atom do
      allow_nil? false
      default :success
      public? true
      constraints one_of: [:success, :partial_failure, :failed]
      description "Outcome of cleanup operation"
    end

    attribute :error_details, :map do
      allow_nil? true
      public? true
      description "Error information if status is not success"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      attribute_writable? true
    end
  end
end
