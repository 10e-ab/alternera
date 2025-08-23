defmodule AliveProxy.Accounts.ApiKey do
  use Ash.Resource,
    otp_app: :alive_proxy,
    domain: AliveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "api_keys"
    repo AliveProxy.Repo
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:user_id, :tenant_id, :expires_at, :name]

      change {AshAuthentication.Strategy.ApiKey.GenerateApiKey,
              prefix: :aliveproxy, hash: :api_key_hash}
    end

    update :update do
      primary? true
      accept [:name]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all API keys
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # Users can manage their own API keys within their current tenant
    policy always() do
      authorize_if expr(user_id == ^actor(:id) and tenant_id == ^actor(:current_tenant_id))
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :api_key_hash, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
    end

    attribute :name, :string do
      allow_nil? true
      constraints max_length: 100
    end

    timestamps()
  end

  relationships do
    belongs_to :user, AliveProxy.Accounts.User
    
    belongs_to :tenant, AliveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    calculate :valid, :boolean, expr(expires_at > now())
  end

  identities do
    identity :unique_api_key, [:api_key_hash]
  end
end
