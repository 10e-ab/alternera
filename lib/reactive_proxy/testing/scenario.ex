defmodule ReactiveProxy.Testing.Scenario do
  @moduledoc """
  Represents a test scenario that orchestrates multiple test types into an executable workflow.

  A scenario can:
  - Enable/disable mocks during execution
  - Run request tests in sequence
  - Verify assert tests were triggered
  - Wait for specified durations
  - Auto-cleanup mocks on completion

  Scenarios can be triggered manually, via cron schedule, or via webhook.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "scenarios"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "scenario"

    routes do
      base "/tenants/:tenant_id/scenarios"
      index :api_read
      get :read
      post :create
      patch :update
      delete :destroy
    end
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :update
    define :destroy
    define :list_enabled
    define :list_scheduled
    define :find_by_webhook_token, args: [:token]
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
        :name,
        :description,
        :failure_mode,
        :steps,
        :enabled,
        :cron_schedule,
        :schedule_enabled,
        :webhook_enabled,
        :environment_ids
      ]

      change fn changeset, _context ->
        if Ash.Changeset.get_attribute(changeset, :webhook_enabled) do
          case Ash.Changeset.get_attribute(changeset, :webhook_token) do
            nil ->
              Ash.Changeset.force_change_attribute(changeset, :webhook_token, generate_token())

            _ ->
              changeset
          end
        else
          changeset
        end
      end
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :description,
        :failure_mode,
        :steps,
        :enabled,
        :cron_schedule,
        :schedule_enabled,
        :webhook_enabled,
        :environment_ids,
        :last_executed_at,
        :last_execution_status
      ]

      change fn changeset, _context ->
        webhook_enabled = Ash.Changeset.get_attribute(changeset, :webhook_enabled)
        current_token = Ash.Changeset.get_attribute(changeset, :webhook_token)

        cond do
          webhook_enabled && is_nil(current_token) ->
            Ash.Changeset.force_change_attribute(changeset, :webhook_token, generate_token())

          not webhook_enabled ->
            Ash.Changeset.force_change_attribute(changeset, :webhook_token, nil)

          true ->
            changeset
        end
      end
    end

    read :list_enabled do
      prepare build(filter: expr(enabled == true), sort: [inserted_at: :desc])
    end

    read :list_scheduled do
      prepare build(
                filter:
                  expr(enabled == true and schedule_enabled == true and not is_nil(cron_schedule)),
                sort: [inserted_at: :desc]
              )
    end

    read :find_by_webhook_token do
      argument :token, :string, allow_nil?: false
      filter expr(webhook_token == ^arg(:token) and webhook_enabled == true and enabled == true)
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
    # Ahead of the tenant (MCP) and super-admin bypasses so no user-facing actor
    # reaches scenarios over JSON:API, MCP or the UI while the flag is off: reads
    # come back empty, writes are forbidden. The system actor above stays exempt
    # (executor, scheduler), and tenant deletion counts rows in SQL.
    policy always() do
      forbid_unless {ReactiveProxy.Policies.FeatureFlagEnabled, flag: :scenarios_enabled}
      authorize_if always()
    end

    # Tenant actors (MCP API key authentication) can access their own resources
    bypass actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant) do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type([:create, :update, :destroy]) do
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

    attribute :name, :string do
      allow_nil? false
      public? true
      description "Display name for the scenario"
    end

    attribute :description, :string do
      public? true
      description "Optional description of what this scenario tests"
    end

    attribute :failure_mode, :atom do
      allow_nil? false
      default :stop_on_first_failure
      constraints one_of: [:stop_on_first_failure, :continue_all_steps]
      public? true
      description "How to handle step failures"
    end

    attribute :steps, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description """
      Ordered list of scenario steps. Each step has:
      - order: integer for sequencing
      - step_type: enable_mock | disable_mock | run_request | verify_assert | wait_ms
      - test_id: UUID reference to a Test (for mock/request/assert steps)
      - name: optional display name
      - continue_on_failure: boolean, overrides scenario-level failure_mode
      - config: map with step-specific config (e.g., duration_ms for wait steps)
      """
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether this scenario can be executed"
    end

    # Scheduling
    attribute :cron_schedule, :string do
      public? true
      description "Cron expression for scheduled execution (e.g., '*/5 * * * *')"
    end

    attribute :schedule_enabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether scheduled execution is enabled"
    end

    attribute :last_executed_at, :utc_datetime_usec do
      public? true
      description "When this scenario was last executed"
    end

    attribute :last_execution_status, :atom do
      constraints one_of: [:success, :failure, :error, :partial_success, :cancelled]
      public? true
      description "Result of the last execution"
    end

    # Webhook
    attribute :webhook_token, :string do
      public? true
      description "Token for webhook trigger endpoint"
    end

    attribute :webhook_enabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether webhook triggering is enabled"
    end

    attribute :environment_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true

      description "Environment IDs to run this scenario against. If empty, uses only global variables. If multiple, runs once per environment."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :executions, ReactiveProxy.Testing.ScenarioExecution do
      public? true
      description "All executions of this scenario"
    end
  end

  aggregates do
    count :execution_count, :executions do
      public? true
      description "Number of times this scenario has been executed"
    end

    first :last_execution_result, :executions, :execution_result do
      public? true
      sort inserted_at: :desc
      description "Result of the most recent execution"
    end
  end

  defp generate_token do
    :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  end
end
