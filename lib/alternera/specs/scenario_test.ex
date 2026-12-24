defmodule Alternera.Specs.ScenarioTest do
  @moduledoc """
  A pipeline test (`Testing.PipelineTest`) that proves a scenario
  (`Specs.Scenario`). A scenario has any number of tests and a test may
  prove several scenarios; a pair is there once.

  Only a test of a pipeline the scenario's spec links to (`Specs.Link`)
  can be linked. The link goes with either end: deleting the test (or its
  pipeline, which deletes its tests) or the scenario deletes it, so a
  scenario never names a test that is gone.

  Every member of the tenant reads; a tenant admin or a test admin links and unlinks.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Specs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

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

  actions do
    defaults [:read]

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
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :test_admin]}
    end

    policy action_type(:destroy) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id
    create_timestamp :inserted_at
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
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_pair, [:scenario_id, :pipeline_test_id] do
      message "the test already proves this scenario"
    end
  end
end
