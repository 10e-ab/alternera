defmodule ReactiveProxy.Monitoring.InstanceRegistry do
  @moduledoc """
  Cluster-wide heartbeat/liveness table for multi-instance deployments.

  Each running proxy instance upserts a heartbeat row roughly every 15
  seconds via the `:heartbeat` action, keyed on its stable `instance_id`
  (from `ReactiveProxy.InstanceIdentity.id/0`). An instance is considered
  DEAD when its `last_heartbeat_at` is older than a staleness window
  (roughly 60-90 seconds).

  `ReactiveProxy.Workers.OrphanSweepWorker` reads this table with a plain
  query (not through this resource) to find dead instances whose
  connection/session rows need closing, and reaps the rows of instances
  that have been dead for a long time.

  This is a GLOBAL infrastructure table — it is not scoped to a tenant
  and has no `multitenancy` block.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Monitoring,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "instance_registry"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Monitoring
    define :heartbeat
    define :read
  end

  actions do
    defaults [:read]

    create :heartbeat do
      primary? true
      upsert? true
      upsert_identity :unique_instance_id
      upsert_fields [:node_name, :last_heartbeat_at]

      accept [:instance_id, :node_name, :started_at, :last_heartbeat_at]
    end
  end

  policies do
    # Allow system operations (background jobs, heartbeat writer, sweeper)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Not user-facing: forbid everything else
    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :instance_id, :string do
      allow_nil? false
      public? true
      description "Stable instance identity from InstanceIdentity.id/0"
    end

    attribute :node_name, :string do
      allow_nil? false
      public? true
      description "Erlang node() name as a string"
    end

    attribute :started_at, :utc_datetime_usec do
      allow_nil? false
      public? true

      description "When this instance run booted (set once on first insert, preserved across heartbeats)"
    end

    attribute :last_heartbeat_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "Timestamp of the most recent heartbeat"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_instance_id, [:instance_id]
  end
end
