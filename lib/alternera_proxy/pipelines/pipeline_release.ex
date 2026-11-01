defmodule AlterneraProxy.Pipelines.PipelineRelease do
  @moduledoc """
  One release of a tenant's pipelines. `selection` is what it holds, pipeline
  id => revision, pinned when it is made. It waits, *ready*, until it is
  activated, and can be exported in the meantime; an imported release lands
  here too.

  Activating puts the selection over what is live and keeps the result in
  `items`, the whole released set, so releases made side by side do not undo
  each other and going back to a release is one more release with its
  `items` (`Changes.ApplyRelease`). `items` is nil on a ready release.

  The rows are the log; what the proxy reads is
  `pipelines.released_revision`, which the activation's transaction writes.
  See `Pipelines.Releases`.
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
      reference :created_by, on_delete: :nilify
      reference :released_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :prepare do
      primary? true
      description "A ready release: the chosen pipelines pinned, nothing live changes."
      accept [:tenant_id, :name, :note, :imported_from]

      argument :pipeline_ids, {:array, :uuid} do
        description "The pipelines to hold, at their current revision."
      end

      argument :revisions, :map do
        description "The exact selection, pipeline id => revision, in place of pipeline_ids."
      end

      change {AlterneraProxy.Pipelines.Changes.ApplyRelease, activate?: false}
    end

    create :release do
      description "A release live at once: release control turned on, or a rollback."
      accept [:tenant_id, :name, :note]

      argument :from_release_id, :uuid do
        description "An earlier release of the tenant to go back to."
      end

      argument :revisions, :map do
        description "The exact set to release, in place of what is stored."
      end

      change {AlterneraProxy.Pipelines.Changes.ApplyRelease, activate?: true}
    end

    update :activate do
      description "Makes a ready release live."
      accept []
      require_atomic? false

      change {AlterneraProxy.Pipelines.Changes.ApplyRelease, activate?: true}
    end

    destroy :discard do
      description "Deletes a ready release; an activated one is the log and stays."
      require_atomic? false

      validate attribute_equals(:activated_at, nil) do
        message "an activated release cannot be deleted"
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :update, :destroy]) do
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

    attribute :selection, :map do
      allow_nil? false
      default %{}
      public? true
      description "What the release holds: pipeline id => the revision pinned."
    end

    attribute :items, :map do
      public? true
      description "The whole set once activated: pipeline id => revision. Nil until then."
    end

    attribute :activated_at, :utc_datetime_usec do
      public? true
      description "When it went live; nil while it is ready."
    end

    attribute :imported_from, :map do
      public? true
      description "The release it was imported from: its name, number and export time."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :created_by, AlterneraProxy.Accounts.User do
      attribute_writable? true
      public? true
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
