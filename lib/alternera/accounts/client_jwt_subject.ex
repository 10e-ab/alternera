defmodule Alternera.Accounts.ClientJwtSubject do
  @moduledoc """
  A token subject a client signs in as at a reverse site
  (`Proxy.JwtSignIn`): a JWT from `trusted_issuer` whose subject claim
  (`TrustedIssuer.subject_claim`) is `subject` signs in as `client`, with
  its groups, where that client may sign in (`Client.all_reverse_sites`,
  `reverse_site_ids`).

  One subject of one issuer maps to one client.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "client_jwt_subjects"
    repo Alternera.Repo

    references do
      reference :client, on_delete: :delete
      reference :trusted_issuer, on_delete: :delete
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:client_id, :trusted_issuer_id, :tenant_id, :subject]

      validate Alternera.Accounts.Validations.ClientInTenant
      validate Alternera.Accounts.Validations.TrustedIssuerInTenant
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    policy action_type([:read, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  changes do
    change {Alternera.Accounts.Changes.InvalidateClientAuthCache, field: :client_id},
      on: [:create, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :subject, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 500
      description "The value of the issuer's subject claim that names this client."
    end

    timestamps()
  end

  relationships do
    belongs_to :client, Alternera.Accounts.Client do
      allow_nil? false
      public? true
    end

    belongs_to :trusted_issuer, Alternera.Accounts.TrustedIssuer do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_subject, [:trusted_issuer_id, :subject], all_tenants?: true
  end
end
