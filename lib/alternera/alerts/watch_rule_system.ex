defmodule Alternera.Alerts.WatchRuleSystem do
  @moduledoc """
  Where a watched rule differs: a system (`system_id`) or a host nobody
  has named (`host`), not watched by the rule at all (`watched: false`),
  or with numbers of its own (`settings`, the keys that differ from the
  tenant's), with a note saying why. One row per tenant, rule and place.
  Every member reads; a tenant admin changes.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @members [:tenant_admin, :test_admin, :log_viewer]

  postgres do
    table "alert_watch_rule_systems"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :system, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :set do
      primary? true
      accept [:rule, :system_id, :host, :watched, :settings, :note]
      upsert? true
      upsert_identity :rule_system_in_tenant
      upsert_fields [:watched, :settings, :note]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :rule, :string do
      allow_nil? false
      public? true
      constraints max_length: 60
    end

    attribute :host, :string do
      public? true
      constraints max_length: 300
      description "A host nobody has named, when it is not a system that differs."
    end

    attribute :watched, :boolean do
      allow_nil? false
      public? true
      default true
      description "False: the rule does not watch this system."
    end

    attribute :settings, :map do
      allow_nil? false
      public? true
      default %{}
      description "The system's own numbers, by field key (`Alerts.Rules`)."
    end

    attribute :note, :string do
      public? true
      constraints max_length: 300
      description "Why the system differs."
    end

    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :system, Alternera.Landscape.ExternalSystem do
      public? true
    end
  end

  identities do
    identity :rule_system_in_tenant, [:tenant_id, :rule, :system_id, :host], nils_distinct?: false
  end
end
