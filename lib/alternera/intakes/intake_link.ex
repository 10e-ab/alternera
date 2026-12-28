defmodule Alternera.Intakes.IntakeLink do
  @moduledoc """
  An object that came of an intake (spec 071, FR-012): a pipeline, an API
  definition, a reverse site, a client or another intake. The link records
  provenance, so it is explicit, never derived.

  `target_id` is the object's id with no foreign key, and `target_name` its
  name when linked: deleting the object neither deletes nor blocks the
  intake (FR-014), and the intake's Result shows the kept name and that the
  object is gone (`Intakes.Links`). `via` says whether a person linked it
  or the assistant did, from a conversation opened on the intake.

  Tenant admins link and unlink; every member reads. Each link and unlink
  is in the intake's history.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Intakes.ChangedNotifier]

  @kinds [:pipeline, :api_definition, :reverse_site, :client, :intake]

  @doc "The kinds of object an intake links to."
  def kinds, do: @kinds

  postgres do
    table "intake_links"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :created_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :kind, :target_id]
    end
  end

  json_api do
    type "request_link"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/request-links"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "What came of the requests: pipelines, API definitions, reverse sites, clients, other requests."
      prepare build(sort: [inserted_at: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:intake_id, :kind, :target_id, :target_name, :via, :built_version]
      change {Alternera.Intakes.Changes.SetActorUser, attribute: :created_by_id}
      change {Alternera.Intakes.Changes.RecordLinkEvent, kind: :linked}
    end

    update :built_against do
      description "Say which version of the request the linked object is built against (the builder brought it up to a newer one)."
      accept [:built_version]
      require_atomic? false
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change {Alternera.Intakes.Changes.RecordLinkEvent, kind: :unlinked}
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

    policy action(:built_against) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
      forbid_if Alternera.Checks.ViaApiKey

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )

      authorize_if expr(
                     intake.assignee_id == ^actor(:id) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end

    policy action_type(:destroy) do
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
    change {Alternera.Changes.TouchParent, parents: [{Alternera.Intakes.Intake, :intake_id}]},
      on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
      description "pipeline, api_definition, reverse_site, client or intake."
    end

    attribute :target_id, :uuid do
      allow_nil? false
      public? true
      description "The linked object's id; no foreign key, so the object may be gone."
    end

    attribute :target_name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "The object's name when it was linked."
    end

    attribute :via, :atom do
      allow_nil? false
      default :manual
      public? true
      constraints one_of: [:manual, :assistant]
    end

    attribute :built_version, :integer do
      allow_nil? true
      public? true

      description "The version of the request the object is built against: the request's version when it was linked, moved on when the builder brings it up to a newer one. Nil when it was linked before the first submit."
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :created_by, Alternera.Accounts.User do
      allow_nil? true
      public? true
    end
  end

  identities do
    identity :unique_target, [:intake_id, :kind, :target_id] do
      message "the intake already links this"
    end
  end
end
