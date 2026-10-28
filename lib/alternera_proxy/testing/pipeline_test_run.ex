defmodule AlterneraProxy.Testing.PipelineTestRun do
  @moduledoc """
  One stored run of pipeline tests (spec 067, R6): the saved pipelines'
  tests of a pipeline, a label group or the whole tenant, run together.
  Runs of an editor's draft are never stored (FR-037).

    * `trigger` — `:manual` (a person, `actor_user_id`), `:schedule`
      (`schedule_id`) or `:api` (`actor_user_id` or `api_key_name`);
    * `scope` — `%{"kind" => "test" | "pipeline" | "label_group" | "all", "pipeline_test_id",
      "pipeline_id", "label" => [key, value]}`;
    * `counts` — the results per outcome.

  The table is partitioned as `test_executions` is (list by tenant, range
  by UUIDv7 id) and has no foreign keys; `test_executions_retention` drops
  its old partitions (`Partition.Naming`, `PartitionCleanupWorker`). Rows
  are written by `Testing.PipelineTests` as the system; members of the
  tenant read them.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias AlterneraProxy.Testing.PipelineTestApi

  postgres do
    table "pipeline_test_runs"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, ignore?: true
    end
  end

  # The JSON:API (spec 067 S11, FR-067): generic actions, so a run's results
  # reach the caller masked and its reads keep to a time range.
  json_api do
    type "pipeline_test_run"

    routes do
      base "/tenants/:tenant_id/pipeline-test-runs"
      route :get, "/", :api_list, query_params: [:hours, :trigger, :schedule_id, :limit]
      route :get, "/:id", :api_get
    end
  end

  actions do
    defaults [:read]

    action :api_list, :map do
      description "The tenant's stored pipeline test runs of the last hours, newest first."
      argument :hours, :integer, default: 24, constraints: [min: 1, max: 24 * 90]
      argument :trigger, :string, description: "manual, schedule or api"
      argument :schedule_id, :uuid
      argument :limit, :integer, default: 100, constraints: [min: 1, max: 1000]
      run fn input, context -> PipelineTestApi.list_runs(input.arguments, context) end
    end

    action :api_get, :map do
      description "One stored pipeline test run with its results, masked."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> PipelineTestApi.get_run(input.arguments, context) end
    end

    create :create do
      primary? true

      accept [
        :trigger,
        :actor_user_id,
        :api_key_name,
        :schedule_id,
        :scope,
        :counts,
        :started_at,
        :finished_at
      ]
    end

    update :finish do
      accept [:counts, :finished_at]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The API's generic actions: a member of the tenant; they read through
    # the actor.
    policy action_type(:action) do
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :trigger, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:manual, :schedule, :api]
    end

    attribute :actor_user_id, :uuid, public?: true
    attribute :api_key_name, :string, public?: true
    attribute :schedule_id, :uuid, public?: true

    attribute :scope, :map do
      allow_nil? false
      public? true
    end

    attribute :counts, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :started_at, :utc_datetime_usec, public?: true
    attribute :finished_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end
end
