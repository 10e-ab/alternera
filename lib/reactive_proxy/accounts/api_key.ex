defmodule ReactiveProxy.Accounts.ApiKey do
  @moduledoc """
  API key resource for programmatic authentication.
  """
  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "api_keys"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :create
    define :read
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      # user_id is now optional - API keys belong to tenants
      accept [:tenant_id, :expires_at, :name, :user_id]

      change {AshAuthentication.Strategy.ApiKey.GenerateApiKey,
              prefix: :apikey, hash: :api_key_hash}
    end

    update :update do
      primary? true
      accept [:name, :disabled]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admin users can manage all API keys
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Allow tenant actors to access their own API keys (for API authentication)
    policy actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant) do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    # Users can manage API keys in their current tenant
    policy actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.User) do
      authorize_if expr(tenant_id == ^actor(:current_tenant_id))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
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

    attribute :disabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this API key is disabled"
    end

    timestamps()
  end

  relationships do
    # Changed: API keys now belong directly to tenants, not users
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    # Keep user relationship as optional for tracking who created the key
    belongs_to :user, ReactiveProxy.Accounts.User do
      allow_nil? true
      public? true
    end
  end

  calculations do
    calculate :valid, :boolean, expr(expires_at > now() and not disabled)
  end

  identities do
    identity :unique_api_key, [:api_key_hash]
  end
end
