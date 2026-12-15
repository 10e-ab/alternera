defmodule Alternera.SSL.UpstreamClientCertificate do
  @moduledoc """
  Ash resource for tenant-uploaded upstream mTLS client certificates
  (specs/028-upstream-mtls-client/data-model.md). Stores a client
  identity — leaf certificate, optional intermediate chain, and a
  Vault-encrypted private key — that the proxy presents to upstream
  servers whose host matches one of `host_patterns` when dialing.

  Distinct from `Alternera.SSL.UpstreamCaCertificate` (trust store
  for verifying upstream servers) and `Alternera.SSL.ServerCertificate`
  (identity presented to INBOUND reverse-proxy clients) — this is the
  identity presented to OUTBOUND upstream servers that request client
  authentication.

  The raw private key crosses the API exactly once, as the write-only
  `key_pem` (+ optional `key_password`) create arguments. It is decrypted
  at upload time (`Alternera.SSL.ClientKeyDecryptor`), validated
  against the leaf (`Alternera.SSL.Changes.ValidateClientCertificate`),
  and Vault(Cloak AES-GCM)-encrypted into `key_pem_encrypted`, which is
  never stored in plaintext, echoed back, or exposed via any read
  (`public? false`, and absent from `default_fields`).

  Certificate/key material is immutable after create — rotation is
  create-new + delete-old, which preserves the fingerprint↔material
  invariant that dial-path pool keys rely on
  (`Alternera.Proxy.Streaming.H1ConnectionPool` et al.).
  """

  use Ash.Resource,
    domain: Alternera.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.SSL.Changes.ValidateClientCertificate
  alias Alternera.SSL.Validations.ValidHostPatterns

  postgres do
    table "upstream_client_certificates"
    repo Alternera.Repo

    custom_indexes do
      # EVERY read of this table filters on tenant_id: the multitenancy
      # attribute strategy injects it into all Ash reads, the JSON:API
      # routes scope on it, and ClientIdentityStore's refresh reads one
      # tenant at a time. `references` gives a foreign key, not an index
      # — `upstream_ca_certificates` shipped without one and needed the
      # follow-up 20251215194830_add_missing_foreign_key_indexes.exs.
      index [:tenant_id]
    end
  end

  json_api do
    type "upstream_client_certificate"

    routes do
      base "/tenants/:tenant_id/upstream-client-certificates"
      index :api_read
      get :read
      post :create
      patch :update
      patch :activate, route: "/:id/activate"
      patch :deactivate, route: "/:id/deactivate"
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :description,
      :subject,
      :fingerprint_sha256,
      :serial_number,
      :key_type,
      :host_patterns,
      :active,
      :valid_from,
      :valid_until,
      :inserted_at,
      :updated_at
    ]
  end

  actions do
    defaults [:read]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      # tenant_id is NOT accepted: the attribute-strategy multitenancy fills
      # it from the tenant context (Ash option / JSON:API path). Accepting it
      # would make it a required body attribute in the JSON:API schema,
      # contradicting the contract (see ServerCertificate for the precedent).
      accept [
        :name,
        :description,
        :cert_pem,
        :chain_pem,
        :host_patterns
      ]

      argument :key_pem, :string do
        allow_nil? false
        sensitive? true

        description """
        PEM-encoded private key for the leaf certificate — plaintext,
        traditional encrypted PEM, or PKCS#8 PBES2 (PBKDF2). Write-only:
        decrypted, validated, and Vault-encrypted into
        key_pem_encrypted; never stored in plaintext or returned by any
        read.
        """
      end

      argument :key_password, :string do
        allow_nil? true
        sensitive? true

        description """
        Password for an encrypted key_pem. Ignored (not an error) when
        key_pem is plaintext. Write-only, never persisted.
        """
      end

      change ValidateClientCertificate
      change Alternera.SSL.Changes.RefreshClientIdentityStore
    end

    update :update do
      primary? true
      # Certificate/key material is immutable — upload a new certificate
      # (create + delete) to rotate.
      accept [:name, :description, :host_patterns]
      # ValidHostPatterns can't run atomically (it's plain Elixir, not an
      # expression the data layer can push down).
      require_atomic? false

      validate ValidHostPatterns
      change Alternera.SSL.Changes.RefreshClientIdentityStore
    end

    update :activate do
      accept []
      require_atomic? false
      change set_attribute(:active, true)
      change Alternera.SSL.Changes.RefreshClientIdentityStore
    end

    update :deactivate do
      accept []
      require_atomic? false
      change set_attribute(:active, false)
      change Alternera.SSL.Changes.RefreshClientIdentityStore
    end

    destroy :destroy do
      primary? true
      # The refresh hook is plain Elixir (after_transaction).
      require_atomic? false
      change Alternera.SSL.Changes.RefreshClientIdentityStore
    end
  end

  policies do
    # Allow system operations (proxy server, certificate verification,
    # ClientIdentityStore cache loader).
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything.
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read upstream client certificates.
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # A create is decided before its changes do any work: the expression
    # below names the tenant's memberships, which Ash can only evaluate
    # after the insert, by which time the create's before_action hooks
    # have run (key decryption, key generation, minting from the tenant
    # CA). This strict check refuses a caller who is not an admin of the
    # tenant up front, so those hooks never run for one.
    policy action_type(:create) do
      forbid_unless {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
      authorize_if always()
    end

    # Tenant admins can manage upstream client certificates.
    policy action_type([:create, :update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     tenant.id == ^actor(:current_tenant_id) and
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
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      allow_nil? true
      public? true
    end

    attribute :cert_pem, :string do
      allow_nil? false
      public? true
      # PEM material — preserve it byte-for-byte, don't trim trailing newlines.
      constraints trim?: false
      description "PEM-encoded leaf certificate (public, plaintext)"
    end

    attribute :chain_pem, :string do
      allow_nil? true
      public? true
      # PEM material — preserve it byte-for-byte, don't trim trailing newlines.
      constraints trim?: false

      description """
      PEM-encoded intermediate chain, leaf-side first. Normalized to
      that order at upload regardless of how it was uploaded.
      """
    end

    attribute :key_pem_encrypted, :binary do
      allow_nil? false
      public? false
      sensitive? true
      description "Vault(Cloak AES-GCM)-encrypted private key. NEVER exposed via the API."
    end

    attribute :host_patterns, {:array, :string} do
      allow_nil? false
      public? true

      description """
      Upstream hosts this identity applies to: exact hostnames or
      "*.example.com" patterns, which match every host below
      example.com at any depth but not example.com itself. Case does
      not matter. At least one entry required.
      """
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Only active certificates participate in dial-path selection."
    end

    attribute :subject, :string do
      allow_nil? false
      public? true
      description "Leaf certificate subject, derived at create"
    end

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
      description "SHA-256 fingerprint of the leaf certificate DER, derived at create"
    end

    attribute :serial_number, :string do
      allow_nil? false
      public? true
      description "Leaf certificate serial number, derived at create"
    end

    attribute :key_type, :string do
      allow_nil? false
      public? true
      description "e.g. \"RSA 2048\", derived at create"
    end

    attribute :valid_from, :utc_datetime do
      allow_nil? false
      public? true
      description "Leaf certificate validity start, derived at create"
    end

    attribute :valid_until, :utc_datetime do
      allow_nil? false
      public? true

      description """
      Leaf certificate validity end, derived at create. Passing this
      does NOT auto-deactivate the certificate (upstream is the
      authority) — it drives expiry notifications and a UI badge only.
      """
    end

    attribute :tenant_id, :uuid do
      allow_nil? false

      # Public for the same reason as ServerCertificate.tenant_id: the
      # nested JSON:API route `/tenants/:tenant_id/upstream-client-certificates`
      # scopes single-record fetches (get/patch/delete) on this field, which
      # must be public to be filterable. Not in `default_fields`, so it is
      # not exposed in responses by default.
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      domain Alternera.Accounts
      allow_nil? false
      attribute_writable? true
    end
  end
end
