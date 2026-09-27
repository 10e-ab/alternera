defmodule ReactiveProxy.Testing.ScenarioExecution do
  @moduledoc """
  Records the execution of a scenario, including step-by-step results.

  Each execution captures:
  - When and how it was triggered
  - Overall result and duration
  - Individual step results with timing and error details
  - Statistics on steps passed/failed/skipped
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "scenario_executions"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "scenario_execution"

    routes do
      base "/tenants/:tenant_id/scenario-executions"
      index :api_read
      get :read
    end
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :update
    define :read
    define :destroy
    define :list_by_scenario, args: [:scenario_id]
    define :list_recent, args: [:limit]
  end

  actions do
    defaults [:read, :destroy]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :scenario_id,
        :execution_result,
        :triggered_by,
        :started_at,
        :completed_at,
        :duration_us,
        :step_results,
        :steps_total,
        :steps_passed,
        :steps_failed,
        :steps_skipped,
        :failure_reason
      ]
    end

    read :list_by_scenario do
      argument :scenario_id, :uuid, allow_nil?: false
      filter expr(scenario_id == ^arg(:scenario_id))
      prepare build(sort: [inserted_at: :desc])
    end

    read :list_recent do
      argument :limit, :integer, default: 100
      prepare build(sort: [inserted_at: :desc], limit: arg(:limit))
    end

    update :update do
      primary? true

      accept [
        :execution_result,
        :completed_at,
        :duration_us,
        :step_results,
        :steps_total,
        :steps_passed,
        :steps_failed,
        :steps_skipped,
        :failure_reason
      ]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Scenarios are an unfinished feature behind `Features.scenarios_enabled?/0`.
    # Ahead of the super-admin bypass so no user-facing actor reaches scenario
    # executions over JSON:API, MCP or the UI while the flag is off: reads
    # come back empty, writes are forbidden. The system actor above stays
    # exempt (executor, scheduler), and tenant deletion purges rows in SQL.
    policy always() do
      forbid_unless {ReactiveProxy.Policies.FeatureFlagEnabled, flag: :scenarios_enabled}
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type([:create, :destroy]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :execution_result, :atom do
      allow_nil? false
      constraints one_of: [:running, :success, :failure, :error, :partial_success, :cancelled]
      public? true
      description "Overall result of the scenario execution"
    end

    attribute :triggered_by, :atom do
      allow_nil? false
      default :manual
      constraints one_of: [:manual, :scheduled, :webhook, :api]
      public? true
      description "How this execution was triggered"
    end

    attribute :started_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When execution started"
    end

    attribute :completed_at, :utc_datetime_usec do
      public? true
      description "When execution completed"
    end

    attribute :duration_us, :integer do
      public? true
      description "Total execution time in microseconds"
    end

    attribute :step_results, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description """
      Array of step execution results:
      - step_order: integer
      - step_type: string
      - step_name: string (optional)
      - test_id: UUID (optional)
      - result: success | failure | error | skipped
      - started_at: datetime
      - completed_at: datetime
      - duration_us: integer
      - details: map with result-specific details
      - error_message: string (optional)
      """
    end

    attribute :steps_total, :integer do
      allow_nil? false
      default 0
      public? true
      description "Total number of steps in the scenario"
    end

    attribute :steps_passed, :integer do
      allow_nil? false
      default 0
      public? true
      description "Number of steps that passed"
    end

    attribute :steps_failed, :integer do
      allow_nil? false
      default 0
      public? true
      description "Number of steps that failed"
    end

    attribute :steps_skipped, :integer do
      allow_nil? false
      default 0
      public? true
      description "Number of steps that were skipped"
    end

    attribute :failure_reason, :string do
      public? true
      description "Human-readable description of why the scenario failed"
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :scenario, ReactiveProxy.Testing.Scenario do
      allow_nil? false
      public? true
    end

    has_many :test_executions, ReactiveProxy.Testing.TestExecution do
      public? true
      description "Test executions that were triggered during this scenario execution"
    end
  end
end
