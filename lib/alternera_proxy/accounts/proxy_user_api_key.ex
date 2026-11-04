defmodule AlterneraProxy.Accounts.ProxyUserApiKey do
  @moduledoc """
  An API key a proxy user signs in with at a reverse site
  (`Proxy.ApiKeySignIn`), sent as `Authorization: Bearer <key>` or in the
  header the site names.

  A key is `alternera_ck_` and 32 random URL-safe characters (24 bytes). The
  prefix lets a secret scanner recognise a leaked one. Only its SHA-256 is
  stored (`key_hash`): a key carries 192 random bits, so a fast hash is as
  safe as a slow one and costs nothing per request. The key itself is in the
  create action's metadata (`:plaintext_key`), shown once; `key_hint` keeps
  its first characters so a list can tell keys apart.

  A key opens only the reverse door. It signs in while it is active, before
  its `expires_at` (none: no expiry), while its proxy user is active and may
  sign in at the site (`ProxyUser.all_reverse_sites`,
  `ProxyUser.reverse_site_ids`), and while the tenant is enabled. Deleting a
  key, or changing it, applies on the next request on this node
  (`InvalidateProxyUserAuthCache`, which drops the sign-in cache); other
  nodes keep a cached key for up to `client_api_key_cache_ttl_ms`.

  Creating one needs the `client_auth` licence. Updating (turning one off)
  and deleting never do, so a lapsed install can still revoke keys.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @key_prefix "alternera_ck_"
  @hint_length byte_size(@key_prefix) + 4

  postgres do
    table "proxy_user_api_keys"
    repo AlterneraProxy.Repo

    references do
      reference :proxy_user, on_delete: :delete
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Accounts
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:proxy_user_id, :tenant_id, :name, :expires_at]

      validate AlterneraProxy.Accounts.Validations.ProxyUserInTenant

      change fn changeset, _context ->
        key = mint()

        changeset
        |> Ash.Changeset.force_change_attribute(:key_hash, hash(key))
        |> Ash.Changeset.force_change_attribute(:key_hint, binary_part(key, 0, @hint_length))
        |> Ash.Changeset.after_action(fn _changeset, record ->
          metadata = Map.put(record.__metadata__ || %{}, :plaintext_key, key)
          {:ok, %{record | __metadata__: metadata}}
        end)
      end
    end

    update :update do
      primary? true
      accept [:name, :active, :expires_at]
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

    # A new key is a new credential, part of the licensed client auth.
    # Turning one off or deleting it stays free.
    policy action_type(:create) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :client_auth}

      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type([:read, :update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  changes do
    change {AlterneraProxy.Accounts.Changes.InvalidateProxyUserAuthCache, field: :proxy_user_id},
      on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "What the key is for, shown in lists and logs."
    end

    attribute :key_hash, :string do
      allow_nil? false
      sensitive? true
      description "Lower-case hex SHA-256 of the key."
    end

    attribute :key_hint, :string do
      allow_nil? false
      public? true
      description "The key's first characters, to tell keys apart in a list."
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :expires_at, :utc_datetime do
      allow_nil? true
      public? true
      description "When the key stops signing in; none means never."
    end

    timestamps()
  end

  relationships do
    belongs_to :proxy_user, AlterneraProxy.Accounts.ProxyUser do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    # Global: a request is signed in by its key alone, before its tenant is
    # checked, so the lookup and the index are on the hash alone.
    identity :unique_key_hash, [:key_hash], all_tenants?: true
  end

  @doc "The prefix every key starts with."
  @spec key_prefix() :: String.t()
  def key_prefix, do: @key_prefix

  @doc "The stored form of `key`: its lower-case hex SHA-256."
  @spec hash(String.t()) :: String.t()
  def hash(key) when is_binary(key),
    do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)

  defp mint, do: @key_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
end
