defmodule Alternera.Specs.Link do
  @moduledoc """
  What a spec (`Specs.Spec`) points at: a system that takes part, a
  pipeline that carries it out or an API definition it uses. The spec owns
  none of them, and a pipeline or a system can serve several specs.

  `target_id` is the object's id with no foreign key and `target_name`
  its name when it was linked, as for what a request links to
  (`Intakes.IntakeLink`): deleting the object neither deletes nor blocks
  the spec, and a read gives the kept name and that the object is gone
  (`Specs.Library.get/3`). The object is looked up within the tenant
  when it is linked, so a spec cannot point at another tenant's. A system
  may carry a `role`, what it does here: one of the six a request's
  systems have (`Alternera.Landscape.FlowRows.roles/0`), which is what
  places it in the spec's picture.

  Unlinking a pipeline is refused while one of its tests proves a scenario
  of the spec (`Specs.ScenarioTest`): unlink those tests first.

  Every member of the tenant reads; a tenant admin or a developer links and unlinks.
  Every change is kept as a version (`Link.Version`) with who made it:
  a system that joins or leaves is part of the spec's history.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Specs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  @kinds [:system, :pipeline, :api_definition]

  @doc "The kinds of object a spec points at."
  def kinds, do: @kinds

  postgres do
    table "spec_links"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :spec, on_delete: :delete
    end

    custom_indexes do
      index [:kind, :target_id]
    end
  end

  json_api do
    type "spec_link"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/spec-links"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id, :spec_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)
    metadata :api_key_name, :string, allow_nil?: true
    # The request a change came from (`Specs.Change`): opaque here, no
    # foreign key, so the version outlives the request.
    metadata :request_id, :uuid, allow_nil?: true
    metadata :request_name, :string, allow_nil?: true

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
      description "What the tenant's specs point at: systems, pipelines and API definitions."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [spec_id: :asc, inserted_at: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      description "Point the spec at a system, a pipeline or an API definition of the tenant."
      accept [:spec_id, :kind, :target_id, :role]
      validate Alternera.Specs.Validations.RoleOfSystem
      change Alternera.Specs.Changes.ResolveTarget
    end

    update :set_role do
      primary? true
      description "Say what a system does in the spec (one of the six roles), or clear it."
      accept [:role]
      require_atomic? false
      validate Alternera.Specs.Validations.RoleOfSystem
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      change Alternera.Specs.Changes.DropProvingTests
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
    change {Alternera.Changes.TouchParent, parents: [{Alternera.Specs.Spec, :spec_id}]},
      on: [:create, :update, :destroy]

    change Alternera.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]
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
      description "system, pipeline or api_definition."
    end

    attribute :target_id, :uuid do
      allow_nil? false
      public? true
      description "The linked object's id; no foreign key, so the object may be gone."
    end

    attribute :target_name, :string do
      allow_nil? false
      public? true
      writable? false
      constraints max_length: 255
      description "The object's name when it was linked."
    end

    attribute :role, :string do
      allow_nil? true
      public? true
      constraints max_length: 60

      description "What a system does in the spec: sends, receives, sends_receives, looked_up, between or other."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :spec, Alternera.Specs.Spec do
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_target, [:spec_id, :kind, :target_id] do
      message "the spec already links this"
    end
  end
end
