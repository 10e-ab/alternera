defmodule AlterneraProxy.Accounts.CallerSigningKey do
  @moduledoc """
  A tenant's key for signing caller assertions (`Proxy.CallerAssertion`):
  the `Alternera-Caller` token an Assert caller step adds for an upstream,
  which the upstream checks against the tenant's published key set.

  One key per tenant signs at a time, the one with no `retired_at`; a
  partial unique index keeps it to one. The first assertion a tenant signs
  creates it. Rotating retires it and creates the next, and a retired key
  stays in the published key set for `CallerAssertion.retired_key_ttl_s/0`,
  so an upstream that cached the set, or holds an assertion signed just
  before, still verifies. The private key is stored encrypted with
  `AlterneraProxy.Vault` and never leaves the proxy; `public_jwk` is what
  the key set publishes.

  The key is not licensed: the step that signs with it is, and rotating a
  key a tenant fears is exposed must work on a lapsed install too.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "caller_signing_keys"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id],
        unique: true,
        where: "retired_at IS NULL",
        name: "caller_signing_keys_one_active_index"
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tenant_id, :kid, :algorithm, :public_jwk, :encrypted_private_key]
    end

    update :retire do
      accept []
      change set_attribute(:retired_at, &DateTime.utc_now/0)
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :kid, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 64
      description "The key's id, the `kid` in an assertion's header and in the key set."
    end

    attribute :algorithm, :string do
      allow_nil? false
      public? true
      default "ES256"
      constraints max_length: 16
      description "The signature algorithm the key signs with."
    end

    attribute :public_jwk, :map do
      allow_nil? false
      public? true
      description "The public half, as the key set publishes it."
    end

    attribute :encrypted_private_key, :binary do
      allow_nil? false
      sensitive? true
      description "The private key as a JWK, encrypted with the vault."
    end

    attribute :retired_at, :utc_datetime_usec do
      public? true
      description "When the key stopped signing; empty for the key that signs."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end
end
