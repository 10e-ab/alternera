defmodule Alternera.SSL.ServerCertificate do
  @moduledoc """
  Tenant-uploaded TLS server certificate material for reverse-proxy sites
  (specs/026-reverse-proxy-support/data-model.md §3). Distinct from the
  per-tenant MITM CA (`Alternera.SSL.TenantCertificate`) and the
  upstream trust store (`Alternera.SSL.UpstreamCaCertificate`): this
  resource holds the *server* certificate + private key that a
  `Alternera.Proxy.ReverseSite` presents to inbound TLS clients.

  The raw private key crosses the API exactly once, as the write-only
  `key_pem` create argument. It is Vault(Cloak AES-GCM)-encrypted into
  `key_pem_encrypted` by
  `Alternera.SSL.Changes.ValidateAndDeriveCertificateMetadata` and is
  never stored in plaintext or echoed back
  (contracts/server_certificates_api.md).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "server_certificates"
    repo Alternera.Repo
  end

  json_api do
    type "server_certificate"

    routes do
      base "/tenants/:tenant_id/server-certificates"
      index :api_read
      get :read
      post :create
      post :generate_from_tenant_ca, route: "/generate"
      patch :update
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :source,
      :subjects,
      :not_before,
      :not_after,
      :fingerprint_sha256,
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

      accept [:name, :cert_pem, :chain_pem]

      argument :key_pem, :string do
        allow_nil? false
        sensitive? true

        description """
        PEM-encoded private key for the leaf certificate. Write-only: it is
        Vault-encrypted into key_pem_encrypted and never stored in
        plaintext or returned by any read.
        """
      end

      change Alternera.SSL.Changes.ValidateAndDeriveCertificateMetadata
    end

    create :generate_from_tenant_ca do
      description """
      Mint a server certificate from the tenant's own CA instead of
      uploading one. Only clients that trust the tenant CA will accept the
      result — public hostnames still need an uploaded certificate.
      """

      accept [:name]

      argument :subjects, {:array, :string} do
        allow_nil? false

        description """
        DNS names the certificate must cover (exact or `*.`-wildcard). All
        become subjectAltName entries; the first is also the Common Name.
        """
      end

      argument :validity_days, :integer do
        allow_nil? true
        constraints min: 1

        description """
        Requested lifetime in days (default 365). Capped at the signing
        CA's remaining lifetime and at 398 days, the maximum Apple's
        Security framework accepts for a server certificate.
        """
      end

      change set_attribute(:source, :tenant_ca)
      change Alternera.SSL.Changes.GenerateFromTenantCa
    end

    update :update do
      primary? true
      # Certificate material is immutable — upload a new certificate to
      # rotate (contracts/server_certificates_api.md).
      accept [:name]
      # The SiteCache refresh hook (after_transaction) can't run atomically.
      require_atomic? false

      change {Alternera.Proxy.SiteCache.RefreshChange, []}
    end

    destroy :destroy do
      primary? true
      # The in-use check queries another resource at runtime (and is
      # defensive about that resource not being compiled yet), so it
      # cannot run atomically alongside the delete.
      require_atomic? false
      validate Alternera.SSL.Validations.CertificateNotInUse

      change {Alternera.Proxy.SiteCache.RefreshChange, []}
    end
  end

  policies do
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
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

    # Tenant admins can manage server certificates for their tenant
    # (mirrors Alternera.SSL.TenantCertificate).
    policy action_type([:create, :read, :update, :destroy]) do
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
      constraints max_length: 255
      description "Display name for this certificate"
    end

    attribute :source, :atom do
      allow_nil? false
      default :uploaded
      public? true
      constraints one_of: [:uploaded, :tenant_ca]

      description """
      How this certificate's material was obtained: `:uploaded` for
      externally-issued material, `:tenant_ca` for a leaf minted from the
      tenant's own CA by `:generate_from_tenant_ca`. ACME becomes a third
      value later (FR-015). Consumers must not branch on this — every
      source produces the same validated material and metadata.
      """
    end

    attribute :cert_pem, :string do
      allow_nil? false
      public? true
      description "PEM-encoded leaf certificate (public, plaintext)"
    end

    attribute :chain_pem, :string do
      allow_nil? true
      public? true
      description "PEM-encoded intermediate chain (public, plaintext, optional)"
    end

    attribute :key_pem_encrypted, :binary do
      allow_nil? false
      public? false
      description "Vault(Cloak AES-GCM)-encrypted private key. NEVER exposed via the API."
    end

    attribute :subjects, {:array, :string} do
      public? true
      default []
      description "CN + SAN hostnames, derived at create for UI matching hints"
    end

    attribute :not_before, :utc_datetime do
      public? true
      description "Certificate validity start, derived at create"
    end

    attribute :not_after, :utc_datetime do
      public? true

      description """
      Certificate validity end, derived at create. Post-upload expiry does
      NOT disable serving (surfaced as a UI warning instead).
      """
    end

    attribute :fingerprint_sha256, :string do
      public? true
      description "SHA-256 fingerprint of the leaf certificate DER, derived at create"
    end

    attribute :tenant_id, :uuid do
      allow_nil? false

      # Public for the same reason as TenantCertificate.tenant_id: the
      # nested JSON:API route `/tenants/:tenant_id/server-certificates`
      # scopes the get-by-id on this field, which must be public to be
      # filterable. Not listed in `default_fields`, so it is not exposed
      # in responses by default.
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
    end
  end
end
