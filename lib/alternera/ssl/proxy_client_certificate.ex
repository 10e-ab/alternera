defmodule Alternera.SSL.ProxyClientCertificate do
  @moduledoc """
  Ash resource for tenant-registered proxy-ingress client certificates
  (specs/029-secure-forward-proxy/data-model.md §1). Inbound mirror of
  `Alternera.SSL.UpstreamClientCertificate` — a public certificate
  only, no private key, no Vault, no key columns — used to pin which
  `Alternera.Accounts.Client` a client presenting this certificate
  authenticates as when dialing the secure forward-proxy listener.

  Distinct from `UpstreamClientCertificate` (identity the PROXY presents
  to upstream servers) — this is the identity an INBOUND client presents
  to the proxy itself. Also distinct in scope: fingerprint uniqueness here
  is GLOBAL (one cert ⇒ exactly one client, unambiguous handshake
  resolution), not per-tenant.

  Certificate material is immutable after create — rotation is
  create-new + delete-old, preserving the fingerprint↔client binding
  that `Alternera.SSL.ProxyClientCertStore` relies on at handshake
  time.
  """

  use Ash.Resource,
    domain: Alternera.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.SSL.Changes.GenerateProxyClientCertificate
  alias Alternera.SSL.Changes.RefreshProxyClientCertStore
  alias Alternera.SSL.Changes.TombstoneProxyClientCertificate
  alias Alternera.SSL.Changes.ValidateProxyClientCertificate
  alias Alternera.SSL.Changes.ValidateProxyClientCertificateBinding

  postgres do
    table "proxy_client_certificates"
    repo Alternera.Repo

    custom_indexes do
      # EVERY read of this table filters on tenant_id: the multitenancy
      # attribute strategy injects it into all tenant-scoped Ash reads, and
      # the JSON:API routes scope on it. `references` gives a foreign key,
      # not an index — see UpstreamClientCertificate for the precedent
      # (`upstream_ca_certificates` shipped without one and needed a
      # follow-up migration).
      index [:tenant_id]
    end

    references do
      # Unbind rather than destroy. Certificates are independent objects now
      # — registered before the user exists, and rebindable — so deleting a
      # client must not silently destroy certificate material the
      # operator may still want to hand to a replacement user. The orphaned
      # registration stops authenticating immediately either way: the store
      # refuses an unbound certificate as `:unassigned`.
      reference :client, on_delete: :nilify
    end
  end

  json_api do
    type "proxy_client_certificate"

    routes do
      base "/tenants/:tenant_id/proxy-client-certificates"
      index :api_read
      get :read
      post :create

      post :generate do
        route "/generate"

        metadata fn _subject, result, _request ->
          %{private_key_pem: result.__metadata__[:private_key_pem]}
        end
      end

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
      :serial_number,
      :fingerprint_sha256,
      :valid_from,
      :valid_until,
      :active,
      :client_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    define :update
  end

  actions do
    defaults [:read]

    # The JSON:API index reads through this rather than the primary `:read`,
    # which every internal caller (ProxyClientCertStore's boot load and
    # refresh) uses and which must keep returning a plain list. Same split as
    # every other resource here; see the pagination test for the invariant.
    read :api_read do
      description "Paginated API read for proxy-ingress client certificates"

      pagination offset?: true, keyset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      # tenant_id is NOT accepted: the attribute-strategy multitenancy fills
      # it from the tenant context (Ash option / JSON:API path). Accepting
      # it would make it a required body attribute in the JSON:API schema
      # (028 gotcha — see UpstreamClientCertificate).
      accept [:name, :description, :cert_pem, :client_id]

      change ValidateProxyClientCertificate
      change RefreshProxyClientCertStore
    end

    create :generate do
      description """
      Generate a self-signed RSA-2048 certificate + private key for
      proxy-ingress client authentication, instead of uploading an
      externally-issued one. The private key is returned exactly once, in
      the created record's metadata — it is never persisted or logged.
      """

      # No :cert_pem here (deliberately — GenerateProxyClientCertificate
      # derives it) and no :tenant_id, for the same reason as :create.
      accept [:name, :description, :client_id]

      # `allow_nil? true`, no attribute-level `default`: an Ash argument
      # default does not stop AshJsonApi from marking it required in the
      # generated JSON:API schema (028/`GenerateFromTenantCa` precedent —
      # see `Alternera.SSL.LeafCertificateMinter`'s own
      # `resolve_validity_days/2`). The 365-day default is applied in
      # `GenerateProxyClientCertificate` instead, so it's honored
      # identically whether called via JSON:API, MCP, or the code interface.
      argument :validity_days, :integer do
        allow_nil? true
        constraints min: 1, max: 1095

        description """
        Certificate validity period in days (1-1095, default 365), starting
        now.
        """
      end

      change GenerateProxyClientCertificate
      change RefreshProxyClientCertStore
    end

    update :update do
      primary? true
      # Certificate material is immutable — register a new certificate
      # (create + delete) to rotate. `client_id` IS writable: binding is
      # what the create-a-user flow does after the fact, and setting it to
      # nil unbinds (parking the certificate without deleting it).
      accept [:name, :description, :client_id]
      require_atomic? false

      change ValidateProxyClientCertificateBinding
      change RefreshProxyClientCertStore
    end

    update :activate do
      accept []
      require_atomic? false
      change set_attribute(:active, true)
      change RefreshProxyClientCertStore
    end

    update :deactivate do
      accept []
      require_atomic? false
      change set_attribute(:active, false)
      change RefreshProxyClientCertStore
    end

    destroy :destroy do
      primary? true
      # The refresh hook is plain Elixir (after_transaction).
      require_atomic? false
      # Leaves a tombstone so no other tenant can register this certificate.
      change TombstoneProxyClientCertificate
      change RefreshProxyClientCertStore
    end
  end

  policies do
    # Licensing gate. Deliberately declared FIRST, before the bypasses
    # below: `bypass` policies only skip policies declared AFTER them, so
    # a gate declared after a super-admin/system bypass would exempt those
    # actors from licensing entirely (see ServerCertificate for the same
    # tradeoff/precedent). Reads are NOT gated — only mutations require
    # the `:secure_ingress` license feature.
    policy action_type([:create, :update, :destroy]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :secure_ingress}
      authorize_if always()

      error_message fn _subject, _context ->
        FeatureNotLicensed.exception(feature: :secure_ingress)
      end
    end

    # Allow system operations (proxy server, handshake matching,
    # ProxyClientCertStore cache loader).
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything.
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read proxy client certificates.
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

    # Tenant admins can manage proxy client certificates.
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
    # Handshake-time and ProxyClientCertStore reads have no tenant context
    # (Client precedent — lib/alternera/accounts/client.ex).
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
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
      description "PEM-encoded leaf certificate (public, plaintext). Immutable after create."
    end

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
      description "SHA-256 fingerprint of the leaf certificate DER, derived at create"
    end

    attribute :subject, :string do
      allow_nil? false
      public? true
      description "Leaf certificate subject, derived at create"
    end

    attribute :serial_number, :string do
      allow_nil? false
      public? true
      description "Leaf certificate serial number, derived at create"
    end

    attribute :valid_from, :utc_datetime do
      allow_nil? false
      public? true
      description "Leaf certificate validity start, derived at create"
    end

    attribute :valid_until, :utc_datetime do
      allow_nil? false
      public? true
      description "Leaf certificate validity end, derived at create"
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Only active certificates participate in handshake matching."
    end

    attribute :tenant_id, :uuid do
      allow_nil? false

      # Public for the same reason as UpstreamClientCertificate.tenant_id:
      # the nested JSON:API route
      # `/tenants/:tenant_id/proxy-client-certificates` scopes
      # single-record fetches (get/patch/delete) on this field, which must
      # be public to be filterable. Not in `default_fields`, so it is not
      # exposed in responses by default. NOT in the `:create` accept list —
      # multitenancy fills it (028 gotcha: accepting it would make it a
      # required body attribute and let callers spoof it).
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

    # Nullable on purpose: a certificate is registered or generated FIRST and
    # bound to a client afterwards (usually while creating that user).
    # Requiring the binding up front made the two objects mutually blocking —
    # a user authenticating by certificate was useless until a certificate
    # existed, and a certificate could not be created without a user.
    # An UNBOUND certificate never authenticates: the store refuses it with
    # `:unassigned` (see ProxyClientCertStore.evaluate/1).
    belongs_to :client, Alternera.Accounts.Client do
      domain Alternera.Accounts
      allow_nil? true
      attribute_writable? true
      public? true
    end
  end

  identities do
    # Global, not per-tenant: one certificate must resolve to exactly one
    # client, unambiguously, regardless of which tenant registered it
    # first — see the moduledoc and data-model.md §1.
    identity :unique_fingerprint, [:fingerprint_sha256], all_tenants?: true
  end
end
