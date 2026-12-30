defmodule Alternera.Specs.ScenarioTest do
  @moduledoc """
  A pipeline test (`Testing.PipelineTest`) that proves a scenario
  (`Specs.Scenario`). A scenario has any number of tests and a test may
  prove several scenarios; a pair is there once.

  Only a test of a pipeline the scenario's spec links to (`Specs.Link`)
  can be linked. The link goes with either end: deleting the test (or its
  pipeline, which deletes its tests) or the scenario deletes it, so a
  scenario never names a test that is gone.

  Every member of the tenant reads; a tenant admin or a developer links and unlinks.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Specs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "spec_scenario_tests"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :scenario, on_delete: :delete
      reference :pipeline_test, on_delete: :delete
    end

    custom_indexes do
      index [:pipeline_test_id]
    end
  end

  json_api do
    type "spec_scenario_test"
    derive_filter? false
    derive_sort? false

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/spec-scenario-tests"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "Which pipeline test proves which scenario."
      prepare build(sort: [scenario_id: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :link do
      primary? true
      description "Say that a test of a pipeline the spec links to proves the scenario."
      accept [:scenario_id, :pipeline_test_id]
      validate Alternera.Specs.Validations.TestOfLinkedPipeline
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
    change {Alternera.Changes.TouchParent,
            via: {Alternera.Specs.Scenario, :scenario_id},
            parents: [{Alternera.Specs.Spec, :spec_id}]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id
    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :scenario, Alternera.Specs.Scenario do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :pipeline_test, Alternera.Testing.PipelineTest do
      allow_nil? false
      # Not public: the JSON:API's `fields[spec_scenario_test]` would embed
      # the test's recorded input through its unmasked primary read.
      public? false
      attribute_public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_pair, [:scenario_id, :pipeline_test_id] do
      message "the test already proves this scenario"
    end
  end
end
