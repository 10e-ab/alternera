defmodule AlterneraProxy.SSL.TenantCertificate do
  @moduledoc """
  Represents a tenant-specific SSL certificate for MITM proxy functionality.
  Allows tenants to manage their own CA certificates for SSL interception.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    # Deactivating or deleting a CA has to clean up this node (settings cache,
    # cached leaf paths, CA files on disk) and reconcile the "no active CA"
    # notification. A notifier is the only hook every caller — the
    # certificates tab, the MCP tools, the JSON:API routes — goes through
    # without changing the atomicity of `:deactivate`/`:destroy`; see the
    # module doc.
    notifiers: [AlterneraProxy.SSL.Notifiers.ReleaseTenantCertificate]

  postgres do
    table "tenant_certificates"
    repo AlterneraProxy.Repo

    identity_wheres_to_sql unique_active_per_tenant: "active = TRUE"
  end

  json_api do
    type "tenant_certificate"

    routes do
      base "/tenants/:tenant_id/certificates"
      index :api_read
      get :read
      patch :activate, route: "/:id/activate"
      patch :deactivate, route: "/:id/deactivate"
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :description,
      :active,
      :cert_type,
      :valid_from,
      :valid_until,
      :fingerprint,
      :subject_info,
      :issuer_info,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain AlterneraProxy.SSL
    define :create
    define :destroy
    define :get_by_id
    define :get_active_for_tenant
    define :activate
    define :deactivate
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      # The refusal below hooks before_action, which the atomic path cannot
      # run. Nothing bulk-destroys this resource, and the cleanup the destroy
      # owes its caller arrives through the resource's notifier, which is
      # delivered whatever strategy the action used.
      require_atomic? false

      # Refuses the tenant's ACTIVE CA, re-reading the row inside this
      # transaction with FOR UPDATE rather than trusting the flag on the
      # record the caller loaded — see the change module moduledoc.
      change AlterneraProxy.SSL.Changes.RefuseDestroyingActiveCertificate
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :name,
        :description,
        :cert_type,
        :validity_days,
        :key_size,
        :country,
        :state,
        :city,
        :organization,
        :common_name,
        :ca_cert_pem,
        :ca_key_pem_encrypted,
        :subject_info,
        :issuer_info,
        :valid_from,
        :valid_until,
        :fingerprint,
        :serial_number
      ]

      argument :tenant_id, :uuid, allow_nil?: false

      change fn changeset, _ ->
        tenant_id = Ash.Changeset.get_argument(changeset, :tenant_id)

        changeset
        |> Ash.Changeset.change_attribute(:tenant_id, tenant_id)
        |> Ash.Changeset.force_change_attribute(:active, false)
      end
    end

    update :update do
      primary? true

      accept [
        :name,
        :description,
        :ca_cert_pem,
        :ca_key_pem_encrypted,
        :subject_info,
        :issuer_info,
        :valid_from,
        :valid_until,
        :fingerprint,
        :serial_number
      ]
    end

    read :get_by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :get_active_for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      get? true
      filter expr(tenant_id == ^arg(:tenant_id) and active == true)
    end

    update :activate do
      accept []
      require_atomic? false

      # An uploaded CA without its private key can be listed but cannot sign
      # leaf certificates: activating it used to clear the "no active CA"
      # banner while every CONNECT still fell back to passthrough.
      validate fn changeset, _context ->
        case changeset.data do
          %{cert_type: :uploaded, ca_key_pem_encrypted: nil} ->
            {:error,
             message:
               "this CA was uploaded without its private key and cannot sign; upload it again with the key before activating it"}

          _ ->
            :ok
        end
      end

      change set_attribute(:active, true)
      # Deactivates the tenant's other active certificate (so the partial
      # unique index never fires), materializes the CA to disk, refreshes the
      # settings cache, and reconciles the "no active CA" notification — see
      # the change module moduledoc. Every caller (UI, MCP, JSON:API,
      # provisioner) gets this from calling `:activate` alone.
      change AlterneraProxy.SSL.Changes.ActivateTenantCertificateExclusively
    end

    update :deactivate do
      change set_attribute(:active, false)
    end
  end

  policies do
    # Super admins can do anything
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Tenant admins can manage certificates for their tenant
    policy action_type([:create, :read, :update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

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
      description "Name for this certificate"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 1000
      description "Optional description of the certificate"
    end

    attribute :cert_type, :atom do
      allow_nil? false
      default :generated
      public? true
      constraints one_of: [:generated, :uploaded]
      description "Whether the certificate was generated or uploaded"
    end

    attribute :ca_cert_pem, :string do
      allow_nil? true
      public? true
      description "PEM-encoded CA certificate"
    end

    attribute :ca_key_pem_encrypted, :binary do
      allow_nil? true
      public? false
      sensitive? true
      description "Vault(Cloak AES-GCM)-encrypted CA private key. NEVER exposed via any API."
    end

    attribute :active, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this certificate is currently active for the tenant"
    end

    attribute :validity_days, :integer do
      default 365
      public? true
      constraints min: 1, max: 7300
      description "Certificate validity period in days"
    end

    attribute :key_size, :integer do
      default 2048
      public? true
      constraints min: 2048, max: 4096
      description "RSA key size in bits"
    end

    # Certificate generation parameters
    attribute :country, :string do
      default "US"
      public? true
      constraints max_length: 2
      description "Country code (2 letters)"
    end

    attribute :state, :string do
      default "CA"
      public? true
      constraints max_length: 128
      description "State or province"
    end

    attribute :city, :string do
      default "San Francisco"
      public? true
      constraints max_length: 128
      description "City or locality"
    end

    attribute :organization, :string do
      public? true
      constraints max_length: 255
      description "Organization name"
    end

    attribute :common_name, :string do
      public? true
      constraints max_length: 255
      description "Common name (CN) for the certificate"
    end

    # Certificate metadata (extracted from cert)
    attribute :subject_info, :map do
      public? true
      description "Subject information extracted from certificate"
    end

    attribute :issuer_info, :map do
      public? true
      description "Issuer information extracted from certificate"
    end

    attribute :valid_from, :utc_datetime do
      public? true
      description "Certificate validity start date"
    end

    attribute :valid_until, :utc_datetime do
      public? true
      description "Certificate expiry date"
    end

    attribute :fingerprint, :string do
      public? true
      description "SHA256 fingerprint of the certificate"
    end

    attribute :serial_number, :string do
      public? true
      description "Certificate serial number"
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
      # Public so the nested JSON:API route `/tenants/:tenant_id/certificates/:id`
      # can scope the get-by-id on the `:tenant_id` path param (AshJsonApi filters
      # the nested get on this field, which must be public). Not listed in
      # `default_fields`, so it is not exposed in responses by default. Mirrors the
      # working `UpstreamCaCertificate` resource, whose multitenancy attribute is
      # filterable. Was `public? false`, which broke get-by-id after the Ash upgrade.
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
    end
  end

  identities do
    identity :unique_active_per_tenant, [:tenant_id], where: expr(active == true)
  end
end
