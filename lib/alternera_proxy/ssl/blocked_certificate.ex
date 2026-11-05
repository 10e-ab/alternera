defmodule AlterneraProxy.SSL.BlockedCertificate do
  @moduledoc """
  A certificate no upstream TLS dial of the installation accepts, wherever
  it stands in the chain: root, intermediate or the upstream's own
  certificate. Matched by `fingerprint_sha256`, the lowercase hex SHA-256
  of the DER.

  A block holds in every verifying mode (`:verify_peer` and
  `:verify_peer_custom_ca`): the certificate is left out of the trust
  anchors, and a chain that carries it is refused
  (`AlterneraProxy.SSL.CertificateVerifier`). It does not reach a dial that
  verifies nothing (`:verify_none`, or a host on the tenant's skip list).

  `cert_pem` is kept when the block was made from a certificate, so the
  list can say what it is; a block made from a fingerprint alone has none.
  The per-tenant counterpart is
  `AlterneraProxy.SSL.TenantCertificateDistrust`.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "blocked_certificates"
    repo AlterneraProxy.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:fingerprint_sha256, :label, :subject, :cert_pem, :note, :created_by]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
      constraints match: ~r/\A[0-9a-f]{64}\z/
    end

    attribute :label, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :subject, :string do
      allow_nil? true
      public? true
    end

    attribute :cert_pem, :string do
      allow_nil? true
      public? true
      constraints trim?: false
    end

    attribute :note, :string do
      allow_nil? true
      public? true
      constraints max_length: 500
    end

    attribute :created_by, :string do
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  identities do
    identity :unique_fingerprint, [:fingerprint_sha256]
  end
end
