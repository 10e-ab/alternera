defmodule ReactiveProxy.Testing.TestExecution do
  @moduledoc """
  Records the execution of a test (mock or assert) against a request.
  Tracks match information, execution results, and performance metrics.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "test_executions"
    repo ReactiveProxy.Repo

    references do
      reference :test, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "test_execution"

    routes do
      base "/tenants/:tenant_id/test-executions"
      get :read
      index :api_read
    end
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :update
    define :read
    define :list_by_test
    define :list_by_tenant
    define :list_recent
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :test_id,
        :http_exchange_id,
        :scenario_execution_id,
        :environment_id,
        :match_type,
        :matched_conditions,
        :execution_type,
        :execution_result,
        :assertion_results,
        :failure_reason,
        :matching_duration_us,
        :execution_duration_us,
        :response_time_us,
        :request_snapshot,
        :response_snapshot,
        :variables_used,
        # Request test fields
        :triggered_by,
        :request_sent_at,
        :response_received_at
      ]
    end

    update :update do
      primary? true

      accept [
        :http_exchange_id,
        :execution_result,
        :assertion_results,
        :failure_reason,
        :execution_duration_us,
        :response_time_us
      ]
    end

    read :list_by_test do
      argument :test_id, :uuid, allow_nil?: false

      filter expr(test_id == ^arg(:test_id))

      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :list_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare build(sort: [id: :desc])

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :list_recent do
      argument :limit, :integer, default: 100

      prepare build(sort: [id: :desc], limit: arg(:limit))

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [id: :desc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [id: :desc], limit: 100)

      prepare ReactiveProxy.Proxy.Preparations.DefaultTrafficWindow
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (test execution recording)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # While probes are off, probe executions are invisible to every
    # user-facing reader, like the probes themselves (see Test's policies).
    policy action_type(:read) do
      authorize_if {ReactiveProxy.Policies.FeatureFlagEnabled, flag: :probes_enabled, log?: false}
      authorize_if expr(execution_type != :probe)
    end

    # Tenant actors (MCP API key authentication) can access their own resources
    bypass actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant) do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    # Super admins can view all executions — licensed check, not the bare
    # `is_super_admin` flag (see ReactiveProxy.Proxy.HttpExchange for why).
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users can view executions in their tenant
    policy action_type(:read) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id)
                     )
                   )
    end

    # For create, handled by multitenancy
    policy action_type(:create) do
      authorize_if always()
    end

    # For destroy, handled by multitenancy
    policy action_type(:destroy) do
      authorize_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See ReactiveProxy.Proxy.Errors.TimeRangeRequired.
    prepare ReactiveProxy.Proxy.Preparations.RequireTimeRange
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    # Match information
    attribute :match_type, :atom do
      allow_nil? false
      constraints one_of: [:header, :conditions]
      description "How the test was matched - via header or conditions"
    end

    attribute :matched_conditions, :map do
      default %{}
      description "Details of which conditions matched"
    end

    # Execution details
    attribute :execution_type, :atom do
      allow_nil? false
      constraints one_of: [:mock, :spy, :probe]
      description "Type of test execution"
    end

    attribute :execution_result, :atom do
      allow_nil? false
      constraints one_of: [:success, :failure, :error, :timeout]
      description "Result of the execution"
    end

    # Assertion details
    attribute :assertion_results, :map do
      default %{}
      description "Individual assertion results for assert-type tests"
    end

    attribute :failure_reason, :string do
      description "Human-readable failure explanation"
    end

    # Performance metrics
    attribute :matching_duration_us, :integer do
      description "Time taken to match the test in microseconds"
    end

    attribute :execution_duration_us, :integer do
      description "Time taken to execute the test in microseconds"
    end

    attribute :response_time_us, :integer do
      description "Actual response time for assert-type tests"
    end

    # Request snapshot
    attribute :request_snapshot, :map do
      default %{}
      description "Snapshot of key request details for debugging"
    end

    # Response snapshot (for mock executions)
    attribute :response_snapshot, :map do
      default %{}
      description "Snapshot of the mock response returned at execution time"
    end

    # Request test execution fields
    attribute :triggered_by, :atom do
      default :manual
      constraints one_of: [:manual, :scheduled]
      description "How the request test was triggered"
    end

    attribute :request_sent_at, :utc_datetime_usec do
      description "Timestamp when the request was sent"
    end

    attribute :response_received_at, :utc_datetime_usec do
      description "Timestamp when the response was received"
    end

    # Variable substitution tracking
    attribute :variables_used, :map do
      default %{}
      description "Map of variable names to their (masked) values used in this execution"
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/test-executions/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    belongs_to :test, ReactiveProxy.Testing.Test do
      allow_nil? false
    end

    belongs_to :http_exchange, ReactiveProxy.Proxy.HttpExchange do
      description "The HTTP exchange this execution relates to"
    end

    belongs_to :scenario_execution, ReactiveProxy.Testing.ScenarioExecution do
      description "The scenario execution this test execution was part of (if any)"
    end

    belongs_to :environment, ReactiveProxy.Testing.Environment do
      description "The environment active during this execution (if any)"
    end
  end

  calculations do
    calculate :test_name, :string, expr(test.name)
    calculate :test_type, :atom, expr(test.type)
  end
end
