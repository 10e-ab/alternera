defmodule Alternera.Specs.Scenario do
  @moduledoc """
  One scenario of a spec (`Specs.Spec`): something that happens, as a plain
  sentence (`text`) under one of the spec's features (`feature`, at
  `position` within it, from 0).

  Behind the sentence sit its parts, all optional because a scenario is
  written before it is structured: `given` (what is true beforehand, one
  line each), `when` (what happens) and `then` (what must be true
  afterwards, one line each). `question` is what the assistant needs
  answered before it can build the scenario: a scenario with a question is
  not buildable. `added_in_version` is the version of the spec the
  scenario came with, nil until a release says.

  What proves a scenario is the pipeline tests linked to it
  (`Specs.ScenarioTest`); its proof state is computed from their latest
  results (`Specs.Proof`), never stored.

  Every member of the tenant reads; a tenant admin or a developer writes, as for tests. Every change is
  kept as a version (`Scenario.Version`) with who made it, so the old
  wording stays readable; a change of wording is the action `:edit`, a
  change of place `:move`.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Specs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  @parts [:text, :given, :when, :then, :question]

  @doc "What a scenario says: its sentence, its Given, When and Then, and its question."
  def parts, do: @parts

  postgres do
    table "spec_scenarios"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :spec, on_delete: :delete
    end

    custom_indexes do
      index [:spec_id]
    end
  end

  json_api do
    type "spec_scenario"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/spec-scenarios"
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
    # A change a built request brought (`Specs.ScenarioChange`) names it.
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
      description "The scenarios of the tenant's specs, spec by spec in their order."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [spec_id: :asc, position: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :add do
      primary? true
      description "Add a scenario to a spec, under one of its features."
      accept [:spec_id, :feature, :position, :added_in_version] ++ @parts
      validate Alternera.Specs.Validations.FeatureOfSpec
    end

    update :edit do
      primary? true
      description "Change what the scenario says: its sentence, Given, When, Then or question."
      accept @parts
      require_atomic? false
    end

    update :move do
      description "Put the scenario under another feature of its spec, or at another place."
      accept [:feature, :position]
      require_atomic? false
      validate Alternera.Specs.Validations.FeatureOfSpec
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

    attribute :feature, :string do
      allow_nil? false
      public? true
      constraints max_length: 120
      description "The feature of its spec it sits under."
    end

    attribute :position, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
      description "Its place under the feature, from 0."
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints max_length: 2000
      description "The scenario as a plain sentence."
    end

    attribute :given, {:array, :string} do
      allow_nil? false
      default []
      public? true
      description "What is true beforehand, one line each."
    end

    attribute :when, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
      description "What happens."
    end

    attribute :then, {:array, :string} do
      allow_nil? false
      default []
      public? true
      description "What must be true afterwards, one line each."
    end

    attribute :question, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000

      description "What must be answered before the scenario can be built; with one, it is not buildable."
    end

    attribute :added_in_version, :integer do
      allow_nil? true
      public? true
      constraints min: 0
      description "The version of the spec the scenario came with; nil until a release says."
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

    has_many :scenario_tests, Alternera.Specs.ScenarioTest do
      public? true
    end
  end
end
