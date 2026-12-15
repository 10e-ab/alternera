defmodule Alternera.Alerts.WatchRule do
  @moduledoc """
  A tenant's setting of one watched rule: whether it is on, the numbers it
  changed (`settings`, only the keys that differ from `Alerts.Rules`'
  defaults), who is told (`tell`), how urgent its alerts are, and the
  quiet hours in which nobody is mailed. One row per tenant and rule; a
  rule without one uses Alternera's numbers. Every member reads; a
  tenant admin changes.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @members [:tenant_admin, :test_admin, :log_viewer]

  postgres do
    table "alert_watch_rules"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :set do
      primary? true
      accept [:rule, :enabled, :settings, :tell, :urgency, :quiet_from, :quiet_to]
      upsert? true
      upsert_identity :rule_in_tenant
      upsert_fields [:enabled, :settings, :tell, :urgency, :quiet_from, :quiet_to]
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

    policy action(:set) do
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

    attribute :enabled, :boolean do
      allow_nil? false
      public? true
      default true
    end

    attribute :settings, :map do
      allow_nil? false
      public? true
      default %{}
      description "The numbers that differ from Alternera's, by field key (`Alerts.Rules`)."
    end

    attribute :tell, :map do
      allow_nil? false
      public? true
      default %{}

      description ~s[Who is told: "decides", "looks_after", "is_told", "mail" (true or false) and "also" (person ids).]
    end

    attribute :urgency, :atom do
      public? true
      constraints one_of: [:low, :normal, :high]
      description "How urgent its alerts are; nil is the rule's own default."
    end

    attribute :quiet_from, :string do
      public? true
      constraints match: ~r/^([01][0-9]|2[0-3]):[0-5][0-9]$/
      description "Start of the quiet hours (HH:MM, UTC), when nobody is mailed."
    end

    attribute :quiet_to, :string do
      public? true
      constraints match: ~r/^([01][0-9]|2[0-3]):[0-5][0-9]$/
      description "End of the quiet hours (HH:MM, UTC)."
    end

    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :rule_in_tenant, [:tenant_id, :rule]
  end
end
