defmodule ReactiveProxy.RateLimiting.RateLimitEvent do
  @moduledoc """
  Ash resource for tracking rate limit events.

  Records historical events such as:
  - Limit exceeded (switched to passthrough mode)
  - Auto-resumed (switched back to recording mode)
  - Manual override (admin action)
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "rate_limit_events"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :by_tenant, action: :by_tenant
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :traffic_type,
        :event_type,
        :window_type,
        :counter_value,
        :threshold_value,
        :occurred_at,
        :admin_id
      ]
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
    end
  end

  policies do
    # Allow all operations for now (can be restricted later)
    policy always() do
      authorize_if always()
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/reactive_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :traffic_type, :string do
      allow_nil? false
      public? true
      description "Traffic type: 'http' or 'websocket'"
    end

    attribute :event_type, :string do
      allow_nil? false
      public? true

      description "Event type: 'limit_exceeded', 'auto_resumed', 'manual_override', 'manual_passthrough'"
    end

    attribute :window_type, :string do
      allow_nil? true
      public? true
      description "Time window: 'second', 'minute', 'hour', 'day', 'week', 'month'"
    end

    attribute :counter_value, :integer do
      allow_nil? true
      public? true
      description "Counter value when event occurred"
    end

    attribute :threshold_value, :integer do
      allow_nil? true
      public? true
      description "Threshold that was exceeded"
    end

    attribute :occurred_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When the event occurred"
      default &DateTime.utc_now/0
    end

    attribute :instance_id, :string do
      allow_nil? true
      public? true

      description "Stable identity of the proxy instance that logged this event (InstanceIdentity.id/0). Rate limits are counted per instance, so in a multi-instance deployment this says which one tripped; the row has no connection link to derive it from. Deliberately absent from the create action's `accept` list — the default stamps it so a caller can never claim another instance's identity. Nil for rows written before this was stamped."
      default &ReactiveProxy.InstanceIdentity.id/0
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :admin, ReactiveProxy.Accounts.User do
      allow_nil? true
      public? true
      description "Admin who performed manual action (if applicable)"
    end
  end
end
