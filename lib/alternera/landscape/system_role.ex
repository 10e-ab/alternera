defmodule Alternera.Landscape.SystemRole do
  @moduledoc """
  What a person is to a system (plan 072 phase 2), one of four parts:

    * `:decides`: says yes or no to changes, gets its alerts. One per
      system.
    * `:looks_after`: does the daily work in the system, gets its alerts
      and tasks.
    * `:is_told`: kept informed, never asked, never given tasks.
    * `:outside_contact`: a supplier or partner, reached by mail only.

  A person has at most one part in a system. The part decides who is asked
  for a yes, who is told about alerts, and what a login would show; there
  is no other permission. Since when is `inserted_at`.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  @parts [:decides, :looks_after, :is_told, :outside_contact]

  @doc "The four parts, in the order the page explains them."
  def parts, do: @parts

  postgres do
    table "system_roles"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :person, on_delete: :delete
      reference :external_system, on_delete: :delete
    end

    identity_wheres_to_sql one_decider: "part = 'decides'"

    custom_indexes do
      index [:external_system_id]
    end
  end

  json_api do
    type "system_role"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/system-roles"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id, :person_id, :external_system_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:actor, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The parts people have in the systems."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [external_system_id: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:person_id, :external_system_id, :part]
    end

    update :update do
      primary? true
      accept [:part]
      require_atomic? false
    end

    destroy :destroy do
      primary? true
      require_atomic? false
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
            parents: [
              {Alternera.Landscape.ExternalSystem, :external_system_id},
              {Alternera.Landscape.Person, :person_id}
            ]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :part, :atom do
      allow_nil? false
      public? true
      constraints one_of: @parts
      description "decides, looks_after, is_told or outside_contact."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :person, Alternera.Landscape.Person do
      allow_nil? false
      public? true
    end

    belongs_to :external_system, Alternera.Landscape.ExternalSystem do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :one_part, [:tenant_id, :person_id, :external_system_id] do
      message "this person already has a part in the system"
    end

    identity :one_decider, [:tenant_id, :external_system_id] do
      where expr(part == :decides)
      message "another person already decides about this system"
    end
  end
end
