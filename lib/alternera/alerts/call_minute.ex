defmodule Alternera.Alerts.CallMinute do
  @moduledoc """
  One node's count of the calls to one system, or to one host nobody has
  named (`host`, with `system_id` nil), in one minute, written by
  `Alerts.Live` from the live counters (`Alternera.CallCounts`) when the
  minute is over. `rule_id` is nil for the system's own figures and an own
  rule's id for that rule's matched calls (`calls`) and the ones that met
  its condition (`hits`). `latency` counts the answers by time, two
  buckets to a doubling of milliseconds (`CallCounts.bucket/1`).

  The watcher reads the last hour from memory; these rows are the history
  behind the usual answer time, whether a system goes quiet, and the 30
  days a rule would have raised in. Kept 31 days.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "alert_call_minutes"
    repo Alternera.Repo

    custom_indexes do
      index [:tenant_id, :system_id, :minute]
      index [:tenant_id, :host, :minute], where: "host IS NOT NULL"
      index [:minute]
    end
  end

  actions do
    defaults [:read]
  end

  # Written and read with SQL by `Alerts.Live`, `Alerts.Watcher` and
  # `Alerts.Preview`; through Ash only by the system.
  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id
    attribute :tenant_id, :uuid, allow_nil?: false, public?: true
    attribute :system_id, :uuid, public?: true
    attribute :host, :string, public?: true
    attribute :rule_id, :uuid, public?: true
    attribute :minute, :utc_datetime, allow_nil?: false, public?: true
    attribute :node, :string, allow_nil?: false, public?: true
    attribute :calls, :integer, allow_nil?: false, default: 0, public?: true
    attribute :no_answer, :integer, allow_nil?: false, default: 0, public?: true
    attribute :s4xx, :integer, allow_nil?: false, default: 0, public?: true
    attribute :s5xx, :integer, allow_nil?: false, default: 0, public?: true
    attribute :hits, :integer, allow_nil?: false, default: 0, public?: true
    attribute :latency, {:array, :integer}, allow_nil?: false, default: [], public?: true
  end
end
