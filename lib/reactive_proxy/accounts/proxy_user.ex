defmodule ReactiveProxy.Accounts.ProxyUser do
  @moduledoc """
  Proxy authentication credentials scoped to a tenant.
  Each tenant can have multiple proxy users with display names shown in logs.
  Replaces the old ProxyCredential resource with tenant support.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "proxy_users"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "proxy_user"

    routes do
      base "/tenants/:tenant_id/proxy-users"
      index :api_read
      get :read
      patch :update
    end

    default_fields [
      :id,
      :username,
      :display_name,
      :active,
      :auth_mode,
      :mock_version,
      :spy_version,
      :rule_version,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain ReactiveProxy.Accounts
    define :create
    define :by_username
    define :regenerate
    define :update
    define :read
    define :destroy
  end

  actions do
    defaults [:read]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Check if proxy user has been used
      change fn changeset, _context ->
        proxy_user = changeset.data
        proxy_user_id = proxy_user.id
        tenant_id = proxy_user.tenant_id

        # Check if there are any http_exchanges for this proxy user
        exchange_count =
          ReactiveProxy.Proxy.HttpExchange
          |> Ash.Query.new()
          |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
          |> Ash.count!(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id)

        if exchange_count > 0 do
          # Don't allow deletion if proxy user has been used
          Ash.Changeset.add_error(
            changeset,
            "Cannot delete proxy user that has been used. Please disable it instead to preserve audit trail."
          )
        else
          # Safe to delete - also clean up any IP addresses
          ReactiveProxy.Accounts.ProxyIpAddress
          |> Ash.Query.new()
          |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
          |> Ash.bulk_destroy(:destroy, %{},
            actor: ReactiveProxy.SystemActor.new(),
            tenant: tenant_id,
            return_errors?: false
          )

          changeset
        end
      end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :display_name,
        :active,
        :auth_mode,
        :mock_version,
        :spy_version,
        :rule_version
      ]

      change fn changeset, _context ->
        auth_mode = Ash.Changeset.get_attribute(changeset, :auth_mode)

        case auth_mode do
          :ip ->
            # For IP-only auth, generate username that matches the pattern but no real password
            username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"

            changeset
            |> Ash.Changeset.change_attribute(:username, username)
            |> Ash.Changeset.change_attribute(:password_hash, "not_used")

          _ ->
            # For basic or both, generate username and password
            username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"
            password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

            changeset
            |> Ash.Changeset.change_attribute(:username, username)
            |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
            |> Ash.Changeset.set_context(%{plaintext_password: password})
        end
      end

      # Make plaintext password available in metadata (only for basic/both auth modes)
      change fn changeset, _context ->
        auth_mode = Ash.Changeset.get_attribute(changeset, :auth_mode)

        if auth_mode == :ip do
          # No password for IP-only auth
          changeset
        else
          context = changeset.context || %{}

          case Map.get(context, :plaintext_password) do
            nil ->
              changeset

            password ->
              Ash.Changeset.after_action(changeset, fn _changeset, result ->
                metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
                {:ok, %{result | __metadata__: metadata}}
              end)
          end
        end
      end
    end

    update :update do
      primary? true
      accept [:display_name, :active, :auth_mode, :mock_version, :spy_version, :rule_version]
    end

    update :regenerate do
      accept []
      require_atomic? false

      change fn changeset, _context ->
        # Generate new password
        password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

        changeset
        |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
        |> Ash.Changeset.set_context(%{plaintext_password: password})
      end

      # Make plaintext password available in metadata
      change fn changeset, _context ->
        context = changeset.context || %{}

        case Map.get(context, :plaintext_password) do
          nil ->
            changeset

          password ->
            Ash.Changeset.after_action(changeset, fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)
        end
      end
    end

    read :by_username do
      argument :username, :string, allow_nil?: false
      filter expr(username == ^arg(:username))
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (admin LiveViews)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can manage all proxy users
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Compiled proxy-user version pinning (mock_version/spy_version/rule_version)
    # is a licensed feature. `:create` and `:update` both accept these fields
    # alongside free-tier fields (display_name, active, auth_mode), so this
    # only engages when a pinned-version field is actually changing to a
    # non-default (non-nil) value — clearing a pin back to nil stays free, so
    # a downgraded install can unpin. This is an EXTRA gate on top of the
    # tenant-admin role policy below.
    policy [
      action_type([:create, :update]),
      {ReactiveProxy.Policies.ChangingAnyAttribute,
       attributes: [:mock_version, :spy_version, :rule_version]}
    ] do
      forbid_unless {ReactiveProxy.Policies.FeatureEnabled, feature: :compiled_proxy_users}
      authorize_if always()
    end

    # Tenant admins can manage proxy users in their tenant
    policy always() do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  changes do
    # Disabling, deleting, regenerating a password or editing a proxy user must
    # take effect on the next request, not up to auth_cache_ttl_ms later.
    # :regenerate is an update action, so it is covered by :update.
    change {ReactiveProxy.Accounts.Changes.InvalidateProxyUserAuthCache, field: :id},
      on: [:update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :username, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^proxy_user_[a-f0-9]{16}$/
      description "Unique username for proxy authentication"
    end

    attribute :display_name, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Display name shown in logs instead of user email"
    end

    attribute :password_hash, :string do
      allow_nil? false
      sensitive? true
      description "Bcrypt hashed password"
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether these credentials are active"
    end

    attribute :auth_mode, :atom do
      allow_nil? false
      default :ip
      public? true
      constraints one_of: [:basic, :ip, :both]
      description "Authentication mode: basic (password), ip (IP address), or both"
    end

    attribute :mock_version, :integer do
      allow_nil? true
      public? true

      description "Override compiled mock version: nil=tenant default, 0=interpreted, N=specific version"
    end

    attribute :spy_version, :integer do
      allow_nil? true
      public? true

      description "Override compiled spy version: nil=tenant default, 0=interpreted, N=specific version"
    end

    attribute :rule_version, :integer do
      allow_nil? true
      public? true

      description "Override compiled rule version: nil=tenant default, 0=interpreted, N=specific version"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :http_exchanges, ReactiveProxy.Proxy.HttpExchange
    has_many :ip_addresses, ReactiveProxy.Accounts.ProxyIpAddress
  end

  aggregates do
    count :total_requests, :http_exchanges do
      description "Total number of HTTP requests made by this proxy user"
      public? true
    end

    max :last_used_at, :http_exchanges, :requested_at do
      description "Timestamp of the most recent request by this proxy user"
      public? true
    end
  end

  identities do
    identity :unique_username, [:username]
  end
end
