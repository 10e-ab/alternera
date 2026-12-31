defmodule Alternera.Specs.Spec do
  @moduledoc """
  A spec: the living specification of what something does today ("Sales
  quotations"), named for what flows and never for the systems, so the
  name still holds when a system joins or leaves.

  `name` is unique in the tenant, whatever its case. `summary` says in a
  sentence or two what it does. `features` is the ordered list of the
  features its scenarios (`Specs.Scenario`) sit under, kept here so that
  an empty feature and the order survive; a feature is unique in its spec,
  whatever its case. `version` is the number of the last release of the
  spec: 0 until one is released, and no action here raises it yet.

  `flows` and `data_rows` are its landscape, in the shape a request holds
  them (`Alternera.Landscape.FlowRows`): what happens, flow by flow,
  between the systems the spec links to, and the data that moves. Each
  row has a stable `"id"`, which the history and the tools name it by.
  A flow with a `pipeline_id` is built.

  What a spec points at (the systems that take part, the pipelines that
  carry it out, the API definitions it uses) is `Specs.Link`: it owns none
  of them.

  Every member of the tenant reads; a tenant admin or a developer writes, as for
  tests. Every change is kept as a version
  (`Spec.Version`), with the user who made it, the name of the API key
  when one was used (the assistant's, an MCP client's) and, for a change a
  built request brought (`Specs.Change`), that request's id and name.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Specs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  @unique_name "specs_unique_name_index"
  @name_taken "another spec of the tenant has this name"

  postgres do
    table "specs"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index ["lower(name)"], unique: true, name: @unique_name
    end

    unique_index_names [{[:name], @unique_name, @name_taken}]
  end

  json_api do
    type "spec"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/specs"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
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

    ignore_attributes([:inserted_at, :updated_at, :changed_at])
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's specs."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept [:name, :summary, :features]
      change Alternera.Specs.Changes.TidyFeatures
    end

    update :update do
      primary? true
      description "Change the name, the summary or the features (their names and order)."
      accept [:name, :summary, :features]
      require_atomic? false
      change Alternera.Specs.Changes.TidyFeatures
    end

    update :set_landscape do
      description "Set the flows between the spec's systems and the data that moves."
      accept [:flows, :data_rows]
      require_atomic? false
      change Alternera.Specs.Changes.NormalizeLandscape
    end

    destroy :destroy do
      primary? true
      description "Delete the spec with its scenarios and links; what it pointed at stays."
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
    change Alternera.PaperTrail.ApiKeyMetadata, on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 120

      description "What flows, in a few words (Sales quotations); unique in the tenant, whatever its case."
    end

    attribute :summary, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
      description "What it does, in a sentence or two."
    end

    attribute :features, {:array, :string} do
      allow_nil? false
      default []
      public? true
      # As given: `Changes.TidyFeatures` trims them and names what is wrong.
      constraints items: [trim?: false, allow_empty?: true]
      description "The features its scenarios sit under, in order; an empty feature is kept."
    end

    attribute :flows, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[What happens, flow by flow: %{"id", "starts_when", "name", "does", "from", "no_caller", "comes_through", "goes_through", "to", "pipeline_id"}. "from" and "to" are lists of the ids of systems the spec links to (left out: every sender, every other system; empty: Alternera itself), "comes_through" and "goes_through" the id of a linked system with role between, and "pipeline_id" the pipeline that runs it once built (left out: planned).]
    end

    attribute :data_rows, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description ~s[The data that moves: %{"id", "what", "from", "to", "sensitivity", "note"}; "from" and "to" are words, as on a request.]
    end

    attribute :version, :integer do
      allow_nil? false
      default 0
      public? true
      writable? false
      constraints min: 0
      description "The number of the spec's last release; 0 while nothing is released."
    end

    # When the record or a part of it last changed (`Changes.TouchParent`);
    # `updated_at` is the record's own row alone, and a save checks it.
    attribute :changed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      writable? false
      default &DateTime.utc_now/0
      update_default &DateTime.utc_now/0
      match_other_defaults? true

      description "When the record or a part of it last changed: a scenario, a link or a test that proves a scenario."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :scenarios, Alternera.Specs.Scenario do
      public? true
      sort position: :asc, inserted_at: :asc
    end

    has_many :links, Alternera.Specs.Link do
      public? true
      sort inserted_at: :asc
    end
  end

  @doc "What a write that gives a spec another spec's name is refused with."
  @spec name_taken() :: String.t()
  def name_taken, do: @name_taken
end
