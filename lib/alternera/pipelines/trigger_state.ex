defmodule Alternera.Pipelines.TriggerState do
  @moduledoc """
  What changes as a `Pipelines.Trigger` runs, one row per trigger and
  environment it runs in (`Triggers.Unit`; Live's is the nil UUID), kept
  apart from the trigger's settings so that a run never writes the row an
  export, a release or a compare reads, and a write here never restarts
  the trigger.

  - The lease (`lease_node`, `lease_expires_at`): the node that may start
    the trigger's runs, and until when (`Pipelines.Triggers.Lease`).
    Every time in it is the database's.
  - The counters: runs started, done, empty, failed and skipped.
  - `failures_in_row`, which the backoff and the notification read; for a
    source trigger, its failed opens and receives in a row.
  - `message_failures_in_row`: a source trigger's retried messages in a
    row, which pause its polls at `notify_after_failures` and end with an
    ack. A runner that starts goes on from both.
  - `in_row_by_node`: the same two counts per node that runs the trigger,
    which the Triggers tab reads to say a consumer is failing on any of
    them.
  - A source trigger's counters: messages received, acked, retried,
    rejected and those whose settle failed, its polls and how many came
    back empty, when it last received one, and its last error that was
    not a run's (an open, a receive, a settle). Nothing in flight is
    stored: an upsert that adds cannot hold a gauge, and under `spread`
    one node would overwrite another's. What is in flight is `received`
    less the four settled counters, give or take a flush.
  - `last_runs`: the most recent runs, newest first, at most
    `Pipelines.Triggers.History.size/0`: time, outcome, duration, error
    text and the exchange id when the run was recorded. It is what the
    trigger shows when recording is off or limited.

  Never exported, never part of a release. Only the system actor writes
  it; members of the tenant read it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_trigger_states"
    repo Alternera.Repo

    references do
      reference :trigger, on_delete: :delete
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    read :for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    attribute :trigger_id, :uuid do
      primary_key? true
      allow_nil? false
      public? true
    end

    # The environment the trigger ran in (`Triggers.Unit`), the nil UUID
    # for Live: a key column cannot be null, so it has no foreign key, and
    # an environment's destroy deletes its rows.
    attribute :environment_id, :uuid do
      primary_key? true
      allow_nil? false
      default "00000000-0000-0000-0000-000000000000"
      public? true
    end

    attribute :lease_node, :string, public?: true
    attribute :lease_expires_at, :utc_datetime_usec, public?: true

    attribute :started, :integer, allow_nil?: false, default: 0, public?: true
    attribute :done, :integer, allow_nil?: false, default: 0, public?: true
    attribute :empty, :integer, allow_nil?: false, default: 0, public?: true
    attribute :failed, :integer, allow_nil?: false, default: 0, public?: true
    attribute :skipped, :integer, allow_nil?: false, default: 0, public?: true
    attribute :failures_in_row, :integer, allow_nil?: false, default: 0, public?: true

    attribute :message_failures_in_row, :integer do
      allow_nil? false
      default 0
      public? true
      description "A source trigger's retried messages in a row."
    end

    attribute :in_row_by_node, :map do
      allow_nil? false
      default %{}
      public? true

      description "Each node that runs the trigger, by name: its [failures_in_row, message_failures_in_row]."
    end

    attribute :received, :integer, allow_nil?: false, default: 0, public?: true
    attribute :acked, :integer, allow_nil?: false, default: 0, public?: true
    attribute :retried, :integer, allow_nil?: false, default: 0, public?: true
    attribute :rejected, :integer, allow_nil?: false, default: 0, public?: true
    attribute :settle_failed, :integer, allow_nil?: false, default: 0, public?: true
    attribute :polls, :integer, allow_nil?: false, default: 0, public?: true
    attribute :empty_polls, :integer, allow_nil?: false, default: 0, public?: true
    attribute :last_received_at, :utc_datetime_usec, public?: true

    attribute :last_polled_at, :utc_datetime_usec do
      public? true

      description "When a source trigger's source last answered a poll, with messages or without: an idle consumer that polls moves it, a stopped one does not."
    end

    attribute :last_consumer_error, :string do
      public? true
      constraints max_length: 500

      description "A source trigger's last error that was not a run's: an open, a receive or a settle."
    end

    attribute :last_consumer_error_at, :utc_datetime_usec, public?: true

    attribute :last_runs, {:array, :map} do
      allow_nil? false
      default []
      public? true
      description "The most recent runs, newest first."
    end

    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :trigger, Alternera.Pipelines.Trigger do
      define_attribute? false
      public? true
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end
end
