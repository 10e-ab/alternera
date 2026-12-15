defmodule Alternera.SSL.UpstreamCaCertificate do
  @moduledoc """
  Ash resource for upstream CA (Certificate Authority) certificates.

  Stores custom CA certificates that can be used to verify upstream server certificates
  when making outbound HTTPS requests. This is separate from the per-tenant MITM CAs
  (`Alternera.SSL.TenantCertificate`) used to sign leaf certificates.
  """
  use Ash.Resource,
    domain: Alternera.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    # Deleting a CA removes trust that pooled upstream connections were
    # verified under; the notifier retires the tenant's pools.
    notifiers: [Alternera.SSL.Notifiers.RetireUpstreamPools]

  alias Alternera.SSL.CertificateVerifier

  postgres do
    table "upstream_ca_certificates"
    repo Alternera.Repo
  end

  json_api do
    type "upstream_ca_certificate"

    routes do
      base "/tenants/:tenant_id/upstream-ca-certificates"
      index :api_read
      get :read
      post :create
      patch :update
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :description,
      :pinned_host,
      :subject,
      :issuer,
      :valid_from,
      :valid_until,
      :fingerprint_sha256,
      :key_type,
      :key_size,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    define :create
    define :destroy
  end

  actions do
    defaults [:read]

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :pinned_host,
        :cert_pem,
        :subject,
        :issuer,
        :valid_from,
        :valid_until,
        :fingerprint_sha256,
        :serial_number,
        :key_type,
        :key_size
      ]

      change Alternera.SSL.UpstreamCaCertificate.Changes.NormalizePinnedHost
      change &invalidate_verifier_cache/2
    end

    # The name and the description are not what the verifier caches (the
    # certificate and its pinned host), so an update leaves the cache alone.
    update :update do
      primary? true
      accept [:name, :description]
    end

    destroy :destroy do
      primary? true
      # The cache hook is a function change, which has no atomic form.
      require_atomic? false
      change &invalidate_verifier_cache/2
    end
  end

  policies do
    # Allow system operations (proxy server, certificate verification)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read upstream CA certificates
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Tenant admins can manage upstream CA certificates. Membership roles are
    # tenant_admin / test_admin / log_viewer; this used to test for owner and
    # admin, which no membership can hold, so only the super-admin bypass
    # ever wrote here. No current-tenant clause on purpose: the tenant page
    # can be opened for any tenant the actor administers, not only the
    # account's default one.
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

    attribute :pinned_host, :string do
      allow_nil? true
      public? true
      constraints max_length: 255

      description "The host this certificate is accepted for when it is the upstream's own " <>
                    "certificate rather than a CA; empty means it is accepted as a peer " <>
                    "certificate only for a host its own names cover. A CA stored with a " <>
                    "host signs for that host only."
    end

    attribute :cert_pem, :string do
      allow_nil? false
      public? true
    end

    attribute :subject, :string do
      allow_nil? false
      public? true
    end

    attribute :issuer, :string do
      allow_nil? false
      public? true
    end

    attribute :valid_from, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :valid_until, :utc_datetime do
      allow_nil? false
      public? true
    end

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      public? true
    end

    attribute :serial_number, :string do
      allow_nil? false
      public? true
    end

    attribute :key_type, :string do
      allow_nil? false
      public? true
    end

    attribute :key_size, :integer do
      allow_nil? false
      public? true
    end

    attribute :tenant_id, :uuid do
      allow_nil? false

      # Public for the same reason as ServerCertificate.tenant_id: the
      # nested JSON:API route `/tenants/:tenant_id/upstream-ca-certificates`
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

  # The verifier caches a tenant's certificates per dial
  # (`CertificateVerifier.load_custom_ca_certs/1`): a write drops the
  # tenant's row once the transaction is through, so a concurrent dial
  # cannot refill it from uncommitted data.
  defp invalidate_verifier_cache(changeset, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        CertificateVerifier.invalidate_ca_cache(record.tenant_id)
        result

      _changeset, result ->
        result
    end)
  end
end
