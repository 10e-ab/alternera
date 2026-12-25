defmodule Alternera.Landscape.SystemEndpoint do
  @moduledoc """
  Where a system is reached (spec 070): a host pattern in
  `Alternera.HostPattern`'s grammar, with an optional port in the same
  text (`api.erp.example:8443`), and an optional environment. Called an
  "endpoint" on screen; `SystemEndpoint` in the code because
  `AlterneraWeb.Endpoint` is taken.

  Only the exact and suffix tiers are taken (`api.erp.example`,
  `*.erp.example`): a pattern that matches every host, a glob or a regular
  expression is refused (`Changes.EndpointPattern`), so whether two
  endpoints tie is a comparison of their texts. The pattern is stored as
  `HostPattern.to_string/1` writes it (lower case, no trailing dot).

  An endpoint with no environment applies to every environment; one with an
  environment to that one. Saving one that ties with another system's
  endpoint (the same pattern and port) in an overlapping environment scope is
  refused, naming the other system; so is a second copy in the same system.
  Which system a host belongs to is `Landscape.Matcher`'s.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource],
    notifiers: [Alternera.Landscape.ChangedNotifier]

  postgres do
    table "external_system_endpoints"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :external_system, on_delete: :delete
      # An endpoint scoped to an environment that is gone means nothing;
      # nilifying it would widen it to every environment and could make a tie.
      reference :environment, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id, :host_pattern]
      index [:external_system_id]
    end
  end

  json_api do
    type "system_endpoint"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/system-endpoints"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id, :external_system_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The endpoints of the systems."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [external_system_id: :asc, host_pattern: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:external_system_id, :host_pattern, :environment_id]

      change {Alternera.Landscape.Changes.EndpointPattern, []}
    end

    update :update do
      primary? true
      accept [:host_pattern, :environment_id]
      require_atomic? false

      change {Alternera.Landscape.Changes.EndpointPattern, []}
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [{Alternera.Landscape.ExternalSystem, :external_system_id}]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :host_pattern, :string do
      allow_nil? false
      public? true
      constraints max_length: 300

      description "The host, exact (api.erp.example) or *.suffix (*.erp.example), with an " <>
                    "optional :port."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :external_system, Alternera.Landscape.ExternalSystem do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :environment, Alternera.Testing.Environment do
      allow_nil? true
      public? true
      attribute_writable? true
      description "The environment the endpoint applies to; none: every environment."
    end
  end
end
