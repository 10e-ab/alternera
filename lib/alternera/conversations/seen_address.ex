defmodule Alternera.Conversations.SeenAddress do
  @moduledoc """
  An address seen in mail that nobody in People has (plan 072 phase 8):
  the sender or a copied address of a mail forwarded to a system or a
  request. It counts the mails, keeps the subjects of the last few and the
  name the mail gave, says whether it looks like an automatic sender, and
  can be ignored. The People page lists those not ignored under "Seen in
  mail, not added yet"; adding the person removes it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Conversations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @members [:tenant_admin, :test_admin, :log_viewer]

  postgres do
    table "conversation_seen_addresses"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :see do
      description "Count a mail from or to an address."
      upsert? true
      upsert_identity :address_in_tenant
      upsert_fields [:name, :count, :subjects, :last_seen_at, :automatic]
      accept [:address, :name, :count, :subjects, :last_seen_at, :automatic]
    end

    create :import do
      accept [:address, :name, :count, :subjects, :last_seen_at, :automatic, :ignored]
    end

    update :ignore do
      description "Say the address does not matter."
      change set_attribute(:ignored, true)
    end

    destroy :delete do
      primary? true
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
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action([:ignore, :delete]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action([:see, :import]) do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :address, :ci_string do
      allow_nil? false
      public? true
      constraints max_length: 320
    end

    attribute :name, :string, public?: true, constraints: [max_length: 200]
    attribute :count, :integer, allow_nil?: false, public?: true, default: 1
    attribute :subjects, {:array, :string}, allow_nil?: false, public?: true, default: []
    attribute :last_seen_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :automatic, :boolean, allow_nil?: false, public?: true, default: false
    attribute :ignored, :boolean, allow_nil?: false, public?: true, default: false

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :address_in_tenant, [:tenant_id, :address]
  end
end
