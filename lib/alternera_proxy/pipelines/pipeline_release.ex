defmodule AlterneraProxy.Pipelines.PipelineRelease do
  @moduledoc """
  One release of a tenant's pipelines: which revision of each pipeline
  everyone gets from then on (`items`, pipeline id => revision).

  `items` holds the whole released set, not what changed, so going back to
  a release is one more release with its `items` (`Changes.ApplyRelease`).
  The rows are the log; what the proxy reads is
  `pipelines.released_revision`, which the same transaction writes. See
  `Pipelines.Releases`.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_releases"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
      reference :released_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :release do
      primary? true
      accept [:tenant_id, :name, :note]

      argument :pipeline_ids, {:array, :uuid} do
        description "The pipelines to release at their current revision; every pipeline when omitted."
      end

      argument :from_release_id, :uuid do
        description "An earlier release of the tenant to go back to, in place of pipeline_ids."
      end

      argument :revisions, :map do
        description "The exact set to release, pipeline id => revision, in place of the others."
      end

      change AlterneraProxy.Pipelines.Changes.ApplyRelease
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/alternera_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :number, :integer do
      allow_nil? false
      public? true
      description "The tenant's release number, 1 for its first."
    end

    attribute :name, :string do
      public? true
      constraints max_length: 200
    end

    attribute :note, :string do
      public? true
      constraints max_length: 5000
    end

    attribute :items, :map do
      allow_nil? false
      default %{}
      public? true
      description "Every released pipeline's id and the revision released."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :released_by, AlterneraProxy.Accounts.User do
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_number, [:tenant_id, :number]
  end
end
