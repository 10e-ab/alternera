defmodule AlterneraProxy.Accounts.UsagePlan do
  @moduledoc """
  How much one caller may send: a rate (`rate_requests` per
  `rate_per_seconds`, with a `rate_burst` that may pass at once) and a quota
  (`quota_requests` per calendar `quota_period`, a day or a month in UTC),
  either or both.

  A plan is assigned to a proxy user (`ProxyUser.usage_plan_id`), to a
  trusted issuer for the callers it signs in with no proxy user
  (`TrustedIssuer.unmapped_usage_plan_id`), and to a reverse site as the
  plan of a signed-in caller with none of its own and of an anonymous one
  (`ReverseSite.default_usage_plan_id`, `anonymous_usage_plan_id`).
  `Proxy.CallerLimits` counts each caller against the plan that applies, per
  site or at the forward door.

  Creating a plan needs the `client_auth` licence, and so does an update
  that lets callers send more (`Policies.LoosensUsagePlan`): a higher rate or
  burst, a bigger quota, a limit removed. Renaming one, tightening it and
  deleting it never do, so a lapsed installation keeps its stored plans
  applying and can still make them stricter or remove them. A plan that is
  assigned anywhere cannot be deleted; the error says how many name it.

  Every write tells each node's plan cache to drop the tenant
  (`Changes.BroadcastCallerLimitsChanged`).
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Accounts.Changes.BroadcastCallerLimitsChanged
  alias AlterneraProxy.Accounts.UsagePlan.Changes.{DefaultBurst, RefuseWhileAssigned}
  alias AlterneraProxy.Accounts.UsagePlan.Validations.Limits

  @limit_fields [
    :rate_requests,
    :rate_per_seconds,
    :rate_burst,
    :quota_requests,
    :quota_period
  ]

  @doc "The fields that set a plan's numbers."
  @spec limit_fields() :: [atom()]
  def limit_fields, do: @limit_fields

  postgres do
    table "usage_plans"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Accounts
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tenant_id, :name, :description | @limit_fields]
      change DefaultBurst
      validate Limits
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :description | @limit_fields]
      change DefaultBurst
      validate Limits
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change RefuseWhileAssigned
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

    policy action_type(:read) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false
                     )
                   )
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

    # A plan is part of the licensed client auth. Without the licence a
    # stored plan keeps applying (`Proxy.CallerLimits` never asks), and may
    # be tightened or deleted, never loosened.
    policy action_type(:create) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :client_auth}
      authorize_if always()
    end

    policy [action_type(:update), AlterneraProxy.Policies.LoosensUsagePlan] do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :client_auth}
      authorize_if always()
    end
  end

  changes do
    change BroadcastCallerLimitsChanged, on: [:create, :update, :destroy]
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
      description "What the plan is called, shown where it is assigned. Never sent to a caller."
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 500
      description "A note for the tenant's admins: who the plan is for."
    end

    attribute :rate_requests, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 1_000_000

      description "How many requests a caller may send per rate_per_seconds, on average. Empty: the plan has no rate."
    end

    attribute :rate_per_seconds, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 3_600
      description "The rate's window in seconds, 1 to 3600. Set together with rate_requests."
    end

    attribute :rate_burst, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 1_000_000

      description "How many requests may pass at once after a quiet spell. Defaults to rate_requests; only with a rate."
    end

    attribute :quota_requests, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 10_000_000_000

      description "How many requests a caller may send per quota_period. Empty: the plan has no quota."
    end

    attribute :quota_period, :atom do
      allow_nil? true
      public? true
      constraints one_of: [:day, :month]

      description "The quota's window: a calendar day or month in UTC. Set together with quota_requests."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
  end
end
