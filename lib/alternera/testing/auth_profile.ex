defmodule Alternera.Testing.AuthProfile do
  @moduledoc """
  Host-bound authorization profile for automatically attaching credentials to
  outbound test/probe/replay requests based on the target URL's host, scheme
  and port.

  A profile binds a `host_pattern` (exact hostname or `*.suffix`, any depth) to
  a grant type (`:oauth2_client_credentials`, `:oauth2_password`,
  `:oauth2_refresh_token`, or `:static_token`). At send time, the host matcher
  (`Alternera.Testing.AuthHostMatcher`) looks up the best-matching enabled
  profile for a given URL (https only unless `allow_http`; one port, the
  scheme default when `port` is nil), and the token cache
  (`Alternera.Testing.AuthTokenCache`) ensures a valid access token (or
  the managed static token) is available, then the header writer injects it
  into the `Authorization` header.

  ## Secret Handling

  Client secrets, passwords, refresh tokens, and static tokens are never
  stored in plaintext. They are accepted via virtual create/update arguments
  (`client_secret`, `password`, `refresh_token`, `static_token`), encrypted
  with `Alternera.Vault.encrypt!/1`, and stored in the corresponding
  `encrypted_*` binary columns. Use `get_decrypted_*/1` helpers to retrieve
  plaintext secrets — for executor use only, never for API responses.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Proxy.SignInCopy
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthTokenCache

  @masked_value "••••••••"

  postgres do
    table "auth_profiles"
    repo Alternera.Repo

    identity_wheres_to_sql unique_enabled_host_pattern: "enabled = true"
  end

  code_interface do
    domain Alternera.Testing
    define :by_tenant, args: [:tenant_id]
    define :enabled_for_tenant, args: [:tenant_id]
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :host_pattern,
        :grant_type,
        :token_url,
        :client_id,
        :username,
        :static_token_expires_at,
        :scope,
        :client_auth_method,
        :header_prefix,
        :port,
        :allow_http,
        :enabled
      ]

      argument :client_secret, :string do
        allow_nil? true
        sensitive? true
      end

      argument :password, :string do
        allow_nil? true
        sensitive? true
      end

      argument :refresh_token, :string do
        allow_nil? true
        sensitive? true
      end

      argument :static_token, :string do
        allow_nil? true
        sensitive? true
      end

      # Extract tenant_id from route params for API requests
      change Alternera.Pipelines.Changes.SetTenantFromRoute

      # Set tenant_id from context if not provided
      change fn changeset, context ->
        if Ash.Changeset.get_attribute(changeset, :tenant_id) do
          changeset
        else
          tenant_id =
            context.tenant || (context.actor && Map.get(context.actor, :current_tenant_id))

          if tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
          else
            changeset
          end
        end
      end

      # Store host_pattern lowercased
      change &downcase_host_pattern/2

      # Encrypt any supplied secrets
      change &encrypt_secrets/2

      # Invalidate token + matcher caches so credential/host changes take effect
      # (after_transaction to avoid a race where a concurrent reader repopulates
      # the cache from uncommitted data, and to keep cache calls out of the
      # DB transaction)
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 invalidate_caches(record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :host_pattern,
        :grant_type,
        :token_url,
        :client_id,
        :username,
        :static_token_expires_at,
        :scope,
        :client_auth_method,
        :header_prefix,
        :port,
        :allow_http,
        :enabled
      ]

      argument :client_secret, :string do
        allow_nil? true
        sensitive? true
      end

      argument :password, :string do
        allow_nil? true
        sensitive? true
      end

      argument :refresh_token, :string do
        allow_nil? true
        sensitive? true
      end

      argument :static_token, :string do
        allow_nil? true
        sensitive? true
      end

      # Store host_pattern lowercased
      change &downcase_host_pattern/2

      # Encrypt any supplied secrets (existing encrypted values left untouched
      # when the corresponding argument is not supplied)
      change &encrypt_secrets/2

      # Invalidate token + matcher caches so credential/host changes take effect
      # (after_transaction to avoid a race where a concurrent reader repopulates
      # the cache from uncommitted data, and to keep cache calls out of the
      # DB transaction)
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 invalidate_caches(record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Invalidate token + matcher caches so credential/host changes take effect
      # (after_transaction to avoid a race where a concurrent reader repopulates
      # the cache from uncommitted data, and to keep cache calls out of the
      # DB transaction)
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 invalidate_caches(record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [host_pattern: :asc])
    end

    read :enabled_for_tenant do
      description "List enabled profiles for a tenant, feeding the host matcher"
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and enabled == true)
      prepare build(sort: [host_pattern: :asc])
    end

    update :set_static_token do
      description "Paste a new static token, replacing the managed current token"
      primary? false
      require_atomic? false

      accept [:static_token_expires_at]

      argument :static_token, :string do
        allow_nil? false
        sensitive? true
      end

      change fn changeset, _context ->
        encrypt_argument(changeset, :static_token, :encrypted_static_token)
      end

      # Invalidate token + matcher caches so credential/host changes take effect
      # (after_transaction to avoid a race where a concurrent reader repopulates
      # the cache from uncommitted data, and to keep cache calls out of the
      # DB transaction)
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 invalidate_caches(record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    update :forget_secrets do
      description """
      Forget every stored secret and switch the profile off: a variable its
      token_url names was moved by someone who may not enter its secrets
      (`Testing.Changes.ForgetMovedTokenUrlSecrets`). Called with
      authorization off; a tenant admin enters the secrets again.
      """

      primary? false
      require_atomic? false
      accept []
      skip_global_validations? true

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.force_change_attribute(:encrypted_client_secret, nil)
        |> Ash.Changeset.force_change_attribute(:encrypted_password, nil)
        |> Ash.Changeset.force_change_attribute(:encrypted_refresh_token, nil)
        |> Ash.Changeset.force_change_attribute(:encrypted_static_token, nil)
        |> Ash.Changeset.force_change_attribute(:static_token_expires_at, nil)
        |> Ash.Changeset.force_change_attribute(:enabled, false)
      end

      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 invalidate_caches(record)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    update :rotate_refresh_token do
      description """
      Persist a refresh token rotated by the IdP in a token response. Deliberately
      minimal (accepts only the new refresh token) so a background refresh never
      re-runs the primary update's validation set; called by AuthTokenFetcher with
      the SystemActor.
      """

      primary? false
      require_atomic? false

      argument :refresh_token, :string do
        allow_nil? false
        sensitive? true
      end

      change fn changeset, _context ->
        encrypt_argument(changeset, :refresh_token, :encrypted_refresh_token)
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Any tenant member may read auth profiles.
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Only tenant admins may create/update/destroy auth profiles. This is
    # intentionally stricter than Variable (no :developer) because auth
    # profiles hold live credentials for upstream systems.
    policy action_type([:create, :update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  validations do
    # host_pattern must be a `HostPattern` exact host or `*.suffix` — no
    # scheme, no path, no glob or regex, and no `:port` (the profile has its
    # own `port`). `HostPattern.parse/1` downcases, so this holds whether or
    # not the storage-side downcase change has already run.
    validate fn changeset, _context ->
      case Ash.Changeset.get_attribute(changeset, :host_pattern) do
        nil ->
          :ok

        host_pattern ->
          if valid_host_pattern?(host_pattern) do
            :ok
          else
            {:error,
             field: :host_pattern, message: "must be an exact hostname or a *.suffix wildcard"}
          end
      end
    end

    # oauth2 grants require token_url + client_id
    validate fn changeset, _context ->
      case Ash.Changeset.get_attribute(changeset, :grant_type) do
        grant_type
        when grant_type in [
               :oauth2_client_credentials,
               :oauth2_password,
               :oauth2_refresh_token
             ] ->
          require_attribute_present(changeset, :token_url) ||
            require_attribute_present(changeset, :client_id) || :ok

        _ ->
          :ok
      end
    end

    # oauth2_password additionally requires username, and requires the
    # password argument the first time the profile is set up (i.e. when no
    # password has ever been stored).
    validate fn changeset, _context ->
      case Ash.Changeset.get_attribute(changeset, :grant_type) do
        :oauth2_password ->
          require_attribute_present(changeset, :username) ||
            require_secret_present(changeset, :password, :encrypted_password) || :ok

        _ ->
          :ok
      end
    end

    # oauth2_refresh_token requires the refresh_token argument the first
    # time the profile is set up.
    validate fn changeset, _context ->
      case Ash.Changeset.get_attribute(changeset, :grant_type) do
        :oauth2_refresh_token ->
          require_secret_present(changeset, :refresh_token, :encrypted_refresh_token) || :ok

        _ ->
          :ok
      end
    end

    # static_token requires the static_token argument the first time the
    # profile is set up.
    validate fn changeset, _context ->
      case Ash.Changeset.get_attribute(changeset, :grant_type) do
        :static_token ->
          require_secret_present(changeset, :static_token, :encrypted_static_token) || :ok

        _ ->
          :ok
      end
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      description "Display name (e.g. \"Acme QA Keycloak\")"
    end

    attribute :host_pattern, :string do
      allow_nil? false
      public? true

      description "Exact hostname, or *.suffix for every host below the suffix at any depth (never the suffix itself), this profile applies to (stored lowercased)"
    end

    attribute :port, :integer do
      public? true
      constraints min: 1, max: 65_535

      description "Port the profile applies to; empty means the scheme's default (443)"
    end

    attribute :allow_http, :boolean do
      allow_nil? false
      default false
      public? true

      description "Also send the token over plain http (for a local or test upstream); off by default, so the token only travels over https"
    end

    attribute :grant_type, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :oauth2_client_credentials,
                    :oauth2_password,
                    :oauth2_refresh_token,
                    :static_token
                  ]
    end

    attribute :token_url, :string do
      public? true
      description "OAuth2 token endpoint URL; may contain {{VARS}}"
    end

    attribute :client_id, :string do
      public? true
      description "OAuth2 client id; may contain {{VARS}}"
    end

    attribute :encrypted_client_secret, :binary do
      public? false
      description "Vault-encrypted OAuth2 client secret"
    end

    attribute :username, :string do
      public? true
      description ":oauth2_password only; may contain {{VARS}}"
    end

    attribute :encrypted_password, :binary do
      public? false
      description "Vault-encrypted password (:oauth2_password only)"
    end

    attribute :encrypted_refresh_token, :binary do
      public? false
      description "Vault-encrypted refresh token (:oauth2_refresh_token only)"
    end

    attribute :encrypted_static_token, :binary do
      public? false
      description "Vault-encrypted managed \"current token\" (:static_token only)"
    end

    attribute :static_token_expires_at, :utc_datetime_usec do
      public? true
      description "Manual expiry for the static token (:static_token only)"
    end

    attribute :scope, :string do
      public? true
      description "OAuth2 scope; may contain {{VARS}}"
    end

    attribute :client_auth_method, :atom do
      public? true
      default :body
      constraints one_of: [:body, :basic_header]

      description """
      How the client credentials are sent: in the request body
      (Postman's "Send client credentials in body") or as a Basic auth
      header.
      """
    end

    attribute :header_prefix, :string do
      public? true
      default "Bearer"
      constraints allow_empty?: true

      description "Prefix written before the token in the Authorization header; empty sends the bare token"
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    calculate :display_client_secret, :string do
      public? true
      description "Masked client secret indicator"

      calculation fn records, _context ->
        Enum.map(records, &mask_if_present(&1.encrypted_client_secret))
      end
    end

    calculate :display_password, :string do
      public? true
      description "Masked password indicator"

      calculation fn records, _context ->
        Enum.map(records, &mask_if_present(&1.encrypted_password))
      end
    end

    calculate :display_refresh_token, :string do
      public? true
      description "Masked refresh token indicator"

      calculation fn records, _context ->
        Enum.map(records, &mask_if_present(&1.encrypted_refresh_token))
      end
    end

    calculate :display_static_token, :string do
      public? true
      description "Masked static token indicator"

      calculation fn records, _context ->
        Enum.map(records, &mask_if_present(&1.encrypted_static_token))
      end
    end
  end

  identities do
    identity :unique_enabled_host_pattern, [:tenant_id, :host_pattern],
      where: expr(enabled == true),
      message: "An enabled profile with this host pattern already exists"
  end

  defp mask_if_present(nil), do: nil
  defp mask_if_present(_encrypted), do: @masked_value

  @doc """
  Drops the caches that hold `record` (its tokens, the tenant's host
  matcher), on this node and the others. For a write that changed a profile
  inside a larger transaction, called again once that has committed.
  """
  def forget_cached(record), do: invalidate_caches(record)

  # Drop cached tokens and the matcher's enabled-profile list for this tenant
  # whenever a profile is created, updated, retokened, or destroyed (FR-015).
  # Both caches are per node, so `AuthTokenCache` tells the others too.
  defp invalidate_caches(record) do
    AuthTokenCache.invalidate_profile(record.id)
    AuthHostMatcher.invalidate(record.tenant_id)
    AuthTokenCache.broadcast_changed(record.tenant_id, record.id)
    # A trusted issuer may be asked about tokens with it.
    SignInCopy.changed({:auth_profile, record.id})
  end

  # Exact host or `*.suffix`, without a port.
  defp valid_host_pattern?(host_pattern) when is_binary(host_pattern) do
    Alternera.HostPattern.validate(host_pattern, tiers: [:exact, :suffix]) == :ok and
      match?({:ok, {_tier, _host, nil}}, Alternera.HostPattern.parse(host_pattern))
  end

  # Store host_pattern lowercased so matching (and the partial unique
  # identity) always operates on a normalized value.
  defp downcase_host_pattern(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :host_pattern) do
      nil ->
        changeset

      host_pattern ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :host_pattern,
          String.downcase(host_pattern)
        )
    end
  end

  defp encrypt_secrets(changeset, _context) do
    changeset
    |> encrypt_argument(:client_secret, :encrypted_client_secret)
    |> encrypt_argument(:password, :encrypted_password)
    |> encrypt_argument(:refresh_token, :encrypted_refresh_token)
    |> encrypt_argument(:static_token, :encrypted_static_token)
  end

  # Encrypts a plaintext virtual argument (when supplied) into its
  # corresponding encrypted_* attribute. Leaves the existing encrypted value
  # untouched when the argument is absent/nil (never clobbers on update).
  defp encrypt_argument(changeset, argument_name, attribute_name) do
    case Ash.Changeset.get_argument(changeset, argument_name) do
      nil ->
        changeset

      plaintext ->
        encrypted = Alternera.Vault.encrypt!(plaintext)
        Ash.Changeset.force_change_attribute(changeset, attribute_name, encrypted)
    end
  end

  # Returns an {:error, ...} tuple if the given attribute is blank, else nil.
  defp require_attribute_present(changeset, attribute_name) do
    case Ash.Changeset.get_attribute(changeset, attribute_name) do
      value when value in [nil, ""] ->
        {:error, field: attribute_name, message: "is required for this grant type"}

      _value ->
        nil
    end
  end

  # Returns an {:error, ...} tuple if neither the plaintext argument was
  # supplied on this request nor a previously-stored encrypted value exists,
  # else nil. This allows updates that don't touch the secret to succeed
  # without re-supplying it, while still requiring it the first time the
  # profile is set up.
  defp require_secret_present(changeset, argument_name, encrypted_attribute_name) do
    argument_value = Ash.Changeset.get_argument(changeset, argument_name)
    stored_value = Ash.Changeset.get_data(changeset, encrypted_attribute_name)

    if blank?(argument_value) && is_nil(stored_value) do
      {:error, field: argument_name, message: "is required for this grant type"}
    else
      nil
    end
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false

  @doc """
  Get the decrypted client secret for an auth profile.

  Returns `{:ok, plaintext}`, `{:ok, nil}` when not set, or
  `{:error, :decrypt_failed}` when the stored ciphertext can't be decrypted
  (e.g. the CLOAK_KEY changed). For executor use only, never for API responses.
  """
  def get_decrypted_client_secret(profile),
    do: decrypt_if_present(profile.encrypted_client_secret, "client secret")

  @doc """
  Get the decrypted password for an auth profile.

  Same contract as `get_decrypted_client_secret/1`. For executor use only,
  never for API responses.
  """
  def get_decrypted_password(profile),
    do: decrypt_if_present(profile.encrypted_password, "password")

  @doc """
  Get the decrypted refresh token for an auth profile.

  Same contract as `get_decrypted_client_secret/1`. For executor use only,
  never for API responses.
  """
  def get_decrypted_refresh_token(profile),
    do: decrypt_if_present(profile.encrypted_refresh_token, "refresh token")

  @doc """
  Get the decrypted static token for an auth profile.

  Same contract as `get_decrypted_client_secret/1`. For executor use only,
  never for API responses.
  """
  def get_decrypted_static_token(profile),
    do: decrypt_if_present(profile.encrypted_static_token, "static token")

  defp decrypt_if_present(nil, _field), do: {:ok, nil}

  defp decrypt_if_present(encrypted, field) do
    case Alternera.Vault.safe_decrypt(encrypted) do
      {:ok, plaintext} ->
        {:ok, plaintext}

      {:error, reason} ->
        Logger.error(
          "[AuthProfile] Cannot decrypt stored #{field} (#{inspect(reason)}) — " <>
            "the CLOAK_KEY encryption key likely changed since the secret was saved; " <>
            "re-enter the secret on the profile"
        )

        {:error, :decrypt_failed}
    end
  end
end
