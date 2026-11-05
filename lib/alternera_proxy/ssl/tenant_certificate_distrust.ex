defmodule AlterneraProxy.SSL.TenantCertificateDistrust do
  @moduledoc """
  A certificate one tenant's upstream TLS dials do not accept, on top of
  what the installation distrusts. Two kinds, with the same effect on a
  dial and kept apart for the screen:

    * `:root` — a root of the installation's trust list turned off for this
      tenant alone (the switch on the tenant's SSL Verification tab);
    * `:certificate` — an entry of the tenant's blocklist: any certificate,
      matched wherever it stands in the chain.

  Either way the certificate is left out of the tenant's trust anchors and
  a chain carrying it is refused, in every verifying mode
  (`AlterneraProxy.SSL.CertificateVerifier`). The proxy reads the snapshot
  `AlterneraProxy.SSL.TrustStore` keeps, never this table, on a dial.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias AlterneraProxy.SSL.TrustStoreApi

  postgres do
    table "tenant_certificate_distrusts"
    repo AlterneraProxy.Repo

    identity_index_names unique_fingerprint_per_tenant: "tenant_cert_distrusts_unique_fp_index"

    references do
      reference :tenant, on_delete: :delete
    end
  end

  # The tenant's SSL Verification tab for a program: generic actions
  # answering `TrustStoreApi`'s map, as the MCP tools do.
  json_api do
    type "tenant_certificate_distrust"

    routes do
      base "/tenants/:tenant_id/trusted-roots"
      route :get, "/", :api_view
      route :post, "/trust", :api_set_trusted
      route :patch, "/options", :api_set_options
      route :post, "/blocked", :api_block
      route :delete, "/blocked/:id", :api_unblock
    end
  end

  actions do
    defaults [:read, :destroy]

    action :api_view, :map do
      description "The installation's roots, whether this tenant trusts each and why not, " <>
                    "and the tenant's and the installation's blocklists."

      run fn input, context -> TrustStoreApi.tenant_view(input.arguments, context) end
    end

    action :api_set_trusted, :map do
      description "Turn a root of the installation's list off, or back on, for this tenant alone."
      argument :fingerprint, :string, allow_nil?: false
      argument :trusted, :boolean, allow_nil?: false
      run fn input, context -> TrustStoreApi.set_tenant_root_trusted(input.arguments, context) end
    end

    action :api_set_options, :map do
      description "What happens, for this tenant, to a root Mozilla removed."

      argument :dropped_policy, :string,
        allow_nil?: false,
        description: "inherit (as the installation) or disable (turned off for this tenant)"

      run fn input, context -> TrustStoreApi.set_tenant_options(input.arguments, context) end
    end

    action :api_block, :map do
      description "Block a certificate for this tenant alone, wherever it stands in a chain."

      argument :certificate, :string,
        allow_nil?: false,
        description: "A PEM certificate or its SHA-256 fingerprint"

      argument :label, :string, constraints: [max_length: 255]
      argument :note, :string, constraints: [max_length: 500]
      run fn input, context -> TrustStoreApi.tenant_block(input.arguments, context) end
    end

    action :api_unblock, :map do
      description "Take an entry off this tenant's blocklist."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> TrustStoreApi.tenant_unblock(input.arguments, context) end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :kind,
        :fingerprint_sha256,
        :label,
        :subject,
        :cert_pem,
        :note,
        :created_by
      ]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action(:api_view) do
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    policy action([:api_set_trusted, :api_set_options, :api_block, :api_unblock]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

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
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:root, :certificate]
    end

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

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      domain AlterneraProxy.Accounts
      allow_nil? false
      attribute_writable? true
      define_attribute? false
    end
  end

  identities do
    identity :unique_fingerprint_per_tenant, [:tenant_id, :fingerprint_sha256]
  end
end
