defmodule ReactiveProxy.Testing.PipelineTestRun do
  @moduledoc """
  One stored run of pipeline tests (spec 067, R6): the saved pipelines'
  tests of a pipeline, a label group or the whole tenant, run together.
  Runs of an editor's draft are never stored (FR-037).

    * `trigger` — `:manual` (a person, `actor_user_id`), `:schedule`
      (`schedule_id`) or `:api` (`actor_user_id` or `api_key_name`);
    * `scope` — `%{"kind" => "pipeline" | "label_group" | "all",
      "pipeline_id", "label" => [key, value]}`;
    * `counts` — the results per outcome.

  The table is partitioned as `test_executions` is (list by tenant, range
  by UUIDv7 id) and has no foreign keys; `test_executions_retention` drops
  its old partitions (`Partition.Naming`, `PartitionCleanupWorker`). Rows
  are written by `Testing.PipelineTests` as the system; members of the
  tenant read them.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_test_runs"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, ignore?: true
    end
  end

  actions do
    defaults [:read]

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

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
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
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end
end
