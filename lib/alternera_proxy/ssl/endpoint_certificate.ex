defmodule AlterneraProxy.SSL.EndpointCertificate do
  @moduledoc """
  The TLS identity the secure forward-proxy listener (feature 029, port
  8888) presents to inbound clients. Installation-wide — unlike
  `AlterneraProxy.SSL.TenantCertificate` / `AlterneraProxy.SSL.ServerCertificate`,
  there is no tenant scoping here: at most one row is ever `active` across
  the whole installation, mirroring how `AlterneraProxy.Proxy.SecureIngress`
  reads a single `SECURE_INGRESS_CERTFILE`/`SECURE_INGRESS_KEYFILE` pair
  today.

  Shape deliberately mirrors `AlterneraProxy.SSL.TenantCertificate` /
  `AlterneraProxy.SSL.ProxyClientCertificate`: `cert_pem` is public PEM
  material, `key_pem_encrypted` is Vault(Cloak AES-GCM)-encrypted and NEVER
  public (see `AlterneraProxy.SSL.ServerCertificate` for the same encryption
  approach — direct `AlterneraProxy.Vault`, not `TenantCertificate`'s
  tenant-keyed `CertificateHelper` envelope, since there is no tenant id to
  derive a key from here).

  Generation, encryption, persistence, activation, and disk materialization
  are all handled by `AlterneraProxy.SSL.EndpointCertificateProvisioner` —
  this module is intentionally thin (no generation logic, no file I/O).

  No JSON:API routes and no MCP tools: reads and writes through this
  resource are internal/system-actor and super-admin only, provisioned
  automatically at boot (`AlterneraProxy.Application`).

  ONE deliberate exception, so the policies here are not mistaken for the
  whole access story: `GET /api/certificates/endpoint/download`
  (`AlterneraProxyWeb.CertificateController.download_endpoint_cert/2`) serves
  `cert_pem` to any authenticated user, using the system actor. That is not
  a gap being tolerated — the same bytes are handed to every client that
  opens a TLS connection to the proxy port, so withholding them from a
  logged-in tenant admin who is trying to pin the certificate would buy no
  confidentiality while breaking the documented `curl --proxy-cacert`
  workflow. `key_pem_encrypted` is never served by that route or any other.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "endpoint_certificates"
    repo AlterneraProxy.Repo
  end

  code_interface do
    domain AlterneraProxy.SSL
    define :create
    define :get_active
    define :activate
  end

  actions do
    defaults [:read, :destroy]

    # Internal use only — called by EndpointCertificateProvisioner with
    # already-derived fields (cert_pem, encrypted key, subject, fingerprint,
    # hostnames, validity window). Not reachable from any API surface.
    create :create do
      primary? true

      accept [
        :cert_pem,
        :key_pem_encrypted,
        :subject,
        :fingerprint_sha256,
        :hostnames,
        :valid_from,
        :valid_until
      ]

      # A freshly-generated certificate is never active on arrival — the
      # provisioner activates it as a deliberate, separate step (mirrors
      # TenantCertificate's create, which force-changes :active to false).
      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(changeset, :active, false)
      end
    end

    read :get_active do
      get? true
      filter expr(active == true)
    end

    update :activate do
      accept []
      require_atomic? false

      change set_attribute(:active, true)
      # Only one endpoint certificate is ever active installation-wide —
      # unlike TenantCertificate (one active per tenant), there is no
      # scoping column to key exclusivity off, so it's enforced here rather
      # than left to the caller (contrast TenantCertificate's LiveView,
      # which deactivates siblings itself before calling :activate).
      change AlterneraProxy.SSL.Changes.DeactivateOtherEndpointCertificates
    end

    update :deactivate do
      accept []
      change set_attribute(:active, false)
    end
  end

  policies do
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors (the boot provisioner, background jobs) can manage the
    # endpoint certificate.
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Installation-level resource: no tenant-member access at all, even
    # read-only. Defense-in-depth, mirroring AlterneraProxy.Observatory.Target.
    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :cert_pem, :string do
      allow_nil? false
      public? true
      constraints trim?: false
      description "PEM-encoded self-signed endpoint certificate (public, plaintext)"
    end

    attribute :key_pem_encrypted, :binary do
      allow_nil? false
      public? false
      sensitive? true
      description "Vault(Cloak AES-GCM)-encrypted private key. NEVER exposed via any API."
    end

    attribute :subject, :string do
      allow_nil? false
      public? true
      description "Leaf certificate subject, derived at generation"
    end

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
      description "SHA-256 fingerprint of the leaf certificate DER, derived at generation"
    end

    attribute :hostnames, {:array, :string} do
      allow_nil? false
      default []
      public? true
      description "Hostnames covered by this certificate's CN + subjectAltName entries"
    end

    attribute :valid_from, :utc_datetime do
      allow_nil? false
      public? true
      description "Certificate validity start"
    end

    attribute :valid_until, :utc_datetime do
      allow_nil? false
      public? true
      description "Certificate validity end"
    end

    attribute :active, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this is the certificate the secure ingress listener presents"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end
end
