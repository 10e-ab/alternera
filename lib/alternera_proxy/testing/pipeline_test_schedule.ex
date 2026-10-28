defmodule AlterneraProxy.Testing.PipelineTestSchedule do
  @moduledoc """
  When a pipeline's tests, or those of a node of the Pipelines tree, run
  unattended (spec 067 S8, FR-034): a cron expression, checked every
  minute by `Workers.PipelineTestScheduler`, which runs the scope with
  `PipelineTests.run_scope/3` and `trigger: :schedule`.

  The target is one pipeline (`pipeline_id`, the schedule goes with it) or
  a tree node (`labels`, its grouping pairs `[[key, value], …]`, as
  `run_scope/3` reads them; a nil value is the "(no key)" group). Exactly
  one of the two is set.

  Setting a schedule is free; the scheduler acts on it only where
  `scheduled_pipeline_tests` is licensed. Writing one takes `tenant_admin`
  or `test_admin`, as a test does.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "pipeline_test_schedules"
    repo AlterneraProxy.Repo

    references do
      reference :pipeline, on_delete: :delete
      reference :tenant, on_delete: :delete
    end

    check_constraints do
      check_constraint :pipeline_id, "one_target",
        check: "(pipeline_id IS NULL) <> (labels IS NULL)",
        message: "a schedule names a pipeline or a group of pipelines, not both"
    end
  end

  # The JSON:API (spec 067 S11, FR-069). A schedule holds no recorded
  # value, so its resource routes serve it as stored.
  json_api do
    type "pipeline_test_schedule"

    default_fields [
      :pipeline_id,
      :labels,
      :cron_schedule,
      :enabled,
      :last_run_at,
      :inserted_at,
      :updated_at,
      :licensed
    ]

    routes do
      base "/tenants/:tenant_id/pipeline-test-schedules"
      index :api_read
      get :read
      post :create
      patch :update
      delete :destroy
    end
  end

  code_interface do
    domain AlterneraProxy.Testing
    define :create
    define :update
    define :destroy
    define :mark_run
  end

  actions do
    defaults [:read, :destroy]

    # The JSON:API index reads through this rather than the primary `:read`,
    # which the scheduler and the UI use and which must keep returning a
    # plain list (the pagination test's invariant).
    read :api_read do
      description "Paginated API read for pipeline test schedules"

      pagination offset?: true, keyset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:pipeline_id, :labels, :cron_schedule, :enabled]
      validate {AlterneraProxy.Testing.Validations.CronSchedule, []}
      validate {AlterneraProxy.Testing.Validations.PipelineInTenant, []}, before_action?: true
    end

    update :update do
      primary? true
      accept [:cron_schedule, :enabled]
      require_atomic? false
      validate {AlterneraProxy.Testing.Validations.CronSchedule, []}
    end

    update :mark_run do
      accept []
      change set_attribute(:last_run_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # The scheduler reads every tenant's schedules in one query.
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :pipeline_id, :uuid, public?: true

    attribute :labels, {:array, {:array, :string}} do
      public? true
      # A "(no key)" group's pair holds nil. Each pair is exactly [key,
      # value]: `scope/1` reads it so on every run.
      constraints items: [nil_items?: true, min_length: 2, max_length: 2]
      description "A tree node's grouping pairs, [[key, value], …]; nil for a pipeline's schedule"
    end

    attribute :cron_schedule, :string do
      allow_nil? false
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :last_run_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, AlterneraProxy.Pipelines.Pipeline do
      public? true
      domain AlterneraProxy.Pipelines
      define_attribute? false
    end
  end

  calculations do
    calculate :licensed, :boolean, AlterneraProxy.Testing.Calculations.ScheduleLicensed do
      public? true
      description "Whether the schedule runs: scheduled_pipeline_tests is licensed"
    end
  end

  @doc "The scope `PipelineTests.run_scope/3` runs for `schedule`."
  @spec scope(t()) :: term()
  def scope(%__MODULE__{pipeline_id: id}) when is_binary(id), do: {:pipeline, id}

  def scope(%__MODULE__{labels: pairs}) when is_list(pairs),
    do: {:labels, Enum.map(pairs, fn [key, value] -> {key, value} end)}
end
