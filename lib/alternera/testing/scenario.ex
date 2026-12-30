defmodule Alternera.Testing.Scenario do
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
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "scenarios"
    repo Alternera.Repo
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
    # Ahead of the super-admin bypass so no user-facing actor reaches scenarios
    # over JSON:API, MCP or the UI while the flag is off: reads come back
    # empty, writes are forbidden. The system actor above stays exempt
    # (executor, scheduler), and tenant deletion counts rows in SQL.
    policy always() do
      forbid_unless {Alternera.Policies.FeatureFlagEnabled, flag: :scenarios_enabled}
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # The webhook token is enough to run the scenario, unauthenticated, with
    # the tenant's auth-profile credentials (`WebhookController`). Running
    # one by hand needs a test-writing role, so seeing the token does too;
    # every other field stays as the read policy above decides.
    field_policies do
      field_policy_bypass :*, actor_attribute_equals(:system, true) do
        authorize_if always()
      end

      field_policy_bypass :*, {Alternera.Policies.SuperAdminCheck, []} do
        authorize_if always()
      end

      field_policy :webhook_token do
        forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

        authorize_if expr(
                       exists(
                         tenant.memberships,
                         user_id == ^actor(:id) and disabled == false and
                           role in [:tenant_admin, :developer]
                       )
                     )
      end

      field_policy :* do
        authorize_if always()
      end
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
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :executions, Alternera.Testing.ScenarioExecution do
      # Not public: `fields[scenario]` would read it through the primary
      # `:read`, unmasked.
      public? false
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
