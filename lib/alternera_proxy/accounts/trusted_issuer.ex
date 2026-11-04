defmodule AlterneraProxy.Accounts.TrustedIssuer do
  @moduledoc """
  An identity provider whose tokens a reverse site may sign callers in with
  (`Proxy.JwtSignIn`): a JWT whose `iss` is `issuer`, signed by a key in the
  JSON Web Key Set at `jwks_url`, for one of `audiences`.

  A site names the issuers it trusts (`ReverseSite.trusted_issuer_ids`). The
  token's subject, the claim `subject_claim` names (`sub` by default; a
  client-credentials token usually carries `client_id`), is looked up among
  the tenant's mapped subjects (`ProxyUserJwtSubject`): a mapped caller signs
  in as that proxy user, with its groups. An unmapped one is refused unless
  `accept_unmapped_subjects` is set, and then exists only for the request,
  with the groups the `groups_claim` names in its token.

  Scopes are read from `scope_claim` (`scope` by default, a space-separated
  string or a list; `scp` is another common name) for a pipeline's access
  block.

  `unmapped_usage_plan_id` is the usage plan its unmapped callers are
  counted against, each by its subject (`Proxy.CallerLimits`).

  Creating an issuer, or changing what it trusts or its plan, needs the
  `client_auth` licence. Renaming one, turning it off and deleting it never do.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @trust_fields [
    :issuer,
    :jwks_url,
    :audiences,
    :subject_claim,
    :scope_claim,
    :groups_claim,
    :accept_unmapped_subjects,
    :unmapped_usage_plan_id
  ]

  postgres do
    table "trusted_issuers"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :unmapped_usage_plan, on_delete: :nothing
    end
  end

  code_interface do
    domain AlterneraProxy.Accounts
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:tenant_id, :name, :active | @trust_fields]
      validate AlterneraProxy.Accounts.Validations.JwksUrl
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :active | @trust_fields]
      validate AlterneraProxy.Accounts.Validations.JwksUrl
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Trusting a provider is part of the licensed client auth. Renaming one,
    # turning it off and deleting it stay free, so a lapsed install can
    # still stop trusting one.
    policy [
      action_type([:create, :update]),
      {AlterneraProxy.Policies.ChangingAnyAttribute, attributes: @trust_fields}
    ] do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :client_auth}
      authorize_if always()
    end
  end

  changes do
    change AlterneraProxy.Accounts.Changes.ForgetTrustedIssuer, on: [:create, :update, :destroy]

    change {AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged,
            attributes: [:unmapped_usage_plan_id]},
           on: [:create, :update, :destroy]
  end

  validations do
    validate {AlterneraProxy.Accounts.Validations.UsagePlanInTenant,
              attributes: [:unmapped_usage_plan_id]},
             on: [:create, :update]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 100
      description "What the provider is, shown in lists and logs."
    end

    attribute :issuer, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 500

      description "The token's `iss`, exactly as the provider writes it (often its URL, with or without a trailing slash)."
    end

    attribute :jwks_url, :string do
      allow_nil? false
      public? true
      constraints max_length: 2000

      description "Where the provider publishes the public keys its tokens are signed with (a JSON Web Key Set), over https."
    end

    attribute :audiences, {:array, :string} do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 20, items: [min_length: 1, max_length: 500]

      description "The `aud` values a token must name one of: what the provider calls the API."
    end

    attribute :subject_claim, :string do
      allow_nil? false
      default "sub"
      public? true
      constraints min_length: 1, max_length: 100

      description "The claim that names the caller: `sub` for a user's token, often `client_id` or `azp` for a client-credentials one."
    end

    attribute :scope_claim, :string do
      allow_nil? false
      default "scope"
      public? true
      constraints min_length: 1, max_length: 100
      description "The claim that carries the token's scopes: a space-separated string or a list."
    end

    attribute :groups_claim, :string do
      allow_nil? true
      public? true
      constraints max_length: 100

      description "The claim an unmapped caller's groups are read from, a list of names; empty means such a caller has none. A mapped caller has its proxy user's groups."
    end

    attribute :accept_unmapped_subjects, :boolean do
      allow_nil? false
      default false
      public? true

      description "Sign in a caller whose subject is mapped to no proxy user, for that request only. Off: such a token is refused with 401."
    end

    attribute :active, :boolean do
      allow_nil? false
      default true
      public? true
      description "Off: the provider's tokens sign no one in."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :subjects, AlterneraProxy.Accounts.ProxyUserJwtSubject

    belongs_to :unmapped_usage_plan, AlterneraProxy.Accounts.UsagePlan do
      allow_nil? true
      public? true
      attribute_writable? true

      description "The usage plan of the callers this provider signs in with no proxy user, each counted by its subject. Empty: the site's default plan applies."
    end
  end

  identities do
    identity :unique_issuer, [:tenant_id, :issuer]
  end
end
