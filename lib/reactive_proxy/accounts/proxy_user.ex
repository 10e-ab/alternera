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

  # Explicit rather than relying on `use Ash.Resource` happening to require it.
  require Logger

  postgres do
    table "proxy_users"
    repo ReactiveProxy.Repo

    migration_defaults auth_methods: "nil"
  end

  json_api do
    type "proxy_user"

    routes do
      base "/tenants/:tenant_id/proxy-users"
      index :api_read
      get :read

      # Adding :password to a user that never had one mints a password (see
      # the :update action). It exists only in the action's metadata, so the
      # route must render it or the caller is left with password auth
      # enabled and no password — the :generate precedent on
      # SSL.ProxyClientCertificate.
      patch :update do
        metadata fn _subject, result, _request ->
          case result.__metadata__[:plaintext_password] do
            nil -> %{}
            password -> %{plaintext_password: password}
          end
        end
      end

      patch :regenerate do
        route "/:id/regenerate"

        metadata fn _subject, result, _request ->
          %{plaintext_password: result.__metadata__[:plaintext_password]}
        end
      end
    end

    default_fields [
      :id,
      :username,
      :display_name,
      :active,
      :auth_methods,
      :auth_match,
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
          # Safe to delete - also clean up any IP addresses.
          #
          # `strategy` and the logged status are both load-bearing: with the
          # atomic-only default, adding any non-atomic change to
          # ProxyIpAddress's destroy makes this match no strategy and delete
          # NOTHING, and without the status check the failure is invisible —
          # the user is destroyed, their IP rows survive with a dangling
          # proxy_user_id, and the auth cache reloads them.
          result =
            ReactiveProxy.Accounts.ProxyIpAddress
            |> Ash.Query.new()
            |> Ash.Query.do_filter(proxy_user_id: proxy_user_id)
            |> Ash.bulk_destroy(:destroy, %{},
              actor: ReactiveProxy.SystemActor.new(),
              tenant: tenant_id,
              strategy: [:atomic, :atomic_batches, :stream],
              return_errors?: true
            )

          case result.status do
            :success ->
              changeset

            status ->
              Logger.error(
                "Failed to delete IP addresses of proxy user #{proxy_user_id} " <>
                  "(status #{inspect(status)}, #{result.error_count} errors): " <>
                  inspect(result.errors)
              )

              Ash.Changeset.add_error(
                changeset,
                "Could not delete this proxy user's IP addresses. Please try again."
              )
          end
        end
      end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :display_name,
        :active,
        :auth_methods,
        :auth_match,
        :mock_version,
        :spy_version,
        :rule_version
      ]

      change fn changeset, _context ->
        auth_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []

        if :password in auth_methods do
          # Password is one of the selected auth methods: generate username and password
          username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"
          password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

          changeset
          |> Ash.Changeset.change_attribute(:username, username)
          |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
          |> Ash.Changeset.set_context(%{plaintext_password: password})
        else
          # Password is not a selected auth method: generate username that matches
          # the pattern but no real password.
          username = "proxy_user_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}"

          changeset
          |> Ash.Changeset.change_attribute(:username, username)
          |> Ash.Changeset.change_attribute(:password_hash, "not_used")
        end
      end

      # Make plaintext password available in metadata (only when :password is a
      # selected auth method)
      change fn changeset, _context ->
        auth_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []

        if :password in auth_methods do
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
        else
          changeset
        end
      end
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :display_name,
        :active,
        :auth_methods,
        :auth_match,
        :mock_version,
        :spy_version,
        :rule_version
      ]

      # Password lifecycle, kept symmetric so a password is only ever usable
      # while :password is a selected method:
      #
      #   * removing :password retires the hash to the "not_used" sentinel.
      #     Leaving the old hash in place would silently REACTIVATE that
      #     forgotten (or compromised) password if :password were re-added
      #     later — verify_from_database/2 gates only on membership + hash
      #     match, so the admin gets no signal it is not a fresh credential.
      #   * adding :password to a user holding the sentinel mints a real
      #     password, exactly like :regenerate, revealed once via metadata.
      #
      # Never mint when :password was already effective with a real hash —
      # that would rotate a live password on an unrelated edit.
      change fn changeset, _context ->
        new_methods = Ash.Changeset.get_attribute(changeset, :auth_methods) || []
        previous_hash = changeset.data.password_hash

        cond do
          :password not in new_methods and previous_hash != "not_used" ->
            Ash.Changeset.change_attribute(changeset, :password_hash, "not_used")

          :password in new_methods and previous_hash == "not_used" ->
            password = :crypto.strong_rand_bytes(16) |> Base.encode64(padding: false)

            changeset
            |> Ash.Changeset.change_attribute(:password_hash, Bcrypt.hash_pwd_salt(password))
            # Optimistic lock on the hash we based the mint decision on:
            # `previous_hash` is a pre-update snapshot, so two concurrent
            # updates that both add :password would both mint, both hand
            # their caller a "shown once" password, and only the last write
            # would persist — leaving the other caller holding a credential
            # that silently never verifies. This makes the loser fail loudly
            # (stale record) instead.
            |> Ash.Changeset.filter(Ash.Expr.expr(password_hash == ^previous_hash))
            |> Ash.Changeset.set_context(%{plaintext_password: password})
            |> Ash.Changeset.after_action(fn _changeset, result ->
              metadata = Map.put(result.__metadata__ || %{}, :plaintext_password, password)
              {:ok, %{result | __metadata__: metadata}}
            end)

          true ->
            changeset
        end
      end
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
    # alongside free-tier fields (display_name, active, auth_methods,
    # auth_match), so this only engages when a pinned-version field is
    # actually changing to a non-default (non-nil) value — clearing a pin
    # back to nil stays free, so a downgraded install can unpin. This is an
    # EXTRA gate on top of the tenant-admin role policy below.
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

    # ProxyClientCertStore entries denormalize `active`, `auth_methods`, and
    # `auth_match` (feature 029, data-model.md §4), so a deactivated/deleted
    # proxy user (or a change to auth_methods/auth_match) must stop being
    # served stale to cert-handshake matching just like the auth cache above.
    # This fires unconditionally on :update (any attribute change), so it
    # covers auth_methods/auth_match edits too. :regenerate is covered by
    # :update.
    change ReactiveProxy.SSL.Changes.RefreshProxyClientCertStore,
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

    attribute :auth_methods, {:array, :atom} do
      allow_nil? false
      default [:password]
      public? true
      constraints items: [one_of: [:password, :ip, :client_cert]], min_length: 1

      description """
      Authentication methods enabled for this proxy user: :password (basic
      auth credentials), :ip (allowlisted source IP), and/or :client_cert
      (mTLS client certificate bound to this user). Combined with
      `auth_match` to determine how multiple selected methods combine.
      """
    end

    attribute :auth_match, :atom do
      allow_nil? false
      default :any
      public? true
      constraints one_of: [:any, :all]

      description """
      How the selected `auth_methods` combine: :any means any single
      selected method authenticates the request (logical OR); :all means
      every selected method must pass AND resolve to the same proxy user
      (logical AND).
      """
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
    has_many :client_certificates, ReactiveProxy.SSL.ProxyClientCertificate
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
