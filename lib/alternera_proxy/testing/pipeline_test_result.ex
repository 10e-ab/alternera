defmodule AlterneraProxy.Testing.PipelineTestResult do
  @moduledoc """
  One test's result in a stored run of pipeline tests (spec 067, R6, R11).

    * `pipeline_version_id` — the owner's latest `Pipeline.Version` when the
      run started: a test's history reads "passing up to version N,
      failing since version M" from it (FR-041);
    * `outcome`, `detail`, `assertion_results`, `observed` — the run's
      result (contracts/run-result.md), with the per-step outcomes left
      out of `observed`;
    * `duration_us`, `timings` — how long the run took, and where the time
      went (`Pipelines.TestRun.timings/0`, microseconds by phase).

  Partitioned and retained as `Testing.PipelineTestRun` is. A pipeline's
  badge reads its latest result per test through the
  `(tenant_id, pipeline_test_id, id)` and `(tenant_id, pipeline_id, id)`
  indexes.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_test_results"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, ignore?: true
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :run_id,
        :pipeline_test_id,
        :pipeline_id,
        :pipeline_version_id,
        :outcome,
        :detail,
        :assertion_results,
        :observed,
        :duration_us,
        :timings
      ]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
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

    attribute :run_id, :uuid, allow_nil?: false, public?: true
    attribute :pipeline_test_id, :uuid, allow_nil?: false, public?: true
    attribute :pipeline_id, :uuid, allow_nil?: false, public?: true
    attribute :pipeline_version_id, :uuid, public?: true

    attribute :outcome, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :passed,
                    :failed,
                    :stopped_matching,
                    :answered_by_another,
                    :disabled,
                    :error
                  ]
    end

    attribute :detail, :map, public?: true
    attribute :assertion_results, :map, public?: true
    attribute :observed, :map, public?: true
    attribute :duration_us, :integer, public?: true
    attribute :timings, :map, public?: true

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end
end
