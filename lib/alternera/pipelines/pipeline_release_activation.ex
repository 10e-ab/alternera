defmodule Alternera.Pipelines.PipelineReleaseActivation do
  @moduledoc """
  A release made live in one named environment (`Testing.Environment`
  whose `source` is `:releases`): the environment serves the newest of its
  rows. `items` is the whole set it serves, pipeline id => revision, as
  `PipelineRelease.items` is for the tenant's own live set; `api_versions`
  and `api_releases_as_of` are what its traffic reads of the API
  definitions, recorded when it went live. The release's pins (schemas,
  definitions, examples) are the release's own.

  The tenant's default environment (a request in none) keeps its pointer in
  `pipelines.released_revision` and its log in `PipelineRelease` itself;
  rows here are for named environments only. The rows are the log, never
  changed but for their compile and their git writes; written by
  `Pipelines.EnvironmentReleases.activate/4`.

  `compile_state`, `compiled_version` and `compile_error` say how the
  environment runs the set: nil before any compile (interpreted, as
  without the `compiled_pipelines` licence), `:compiling`, `:compiled`
  with the version it runs (`Pipelines.CompiledModule`, shared with every
  environment whose set compiles the same), or `:failed` with why. Only
  the system writes them (`Pipelines.EnvironmentCompiles`, in SQL), and
  only on an environment's newest row.

  `git_*` say how the release was written to the next environment's git
  branch, and `write_back_*` how it was written back to the environment's
  own branch, when it has one and the release did not come from it
  (`Pipelines.EnvironmentGit`, in SQL).

  The environment is a plain column (Pipelines does not depend on
  Testing): the database deletes its rows with it.
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pipeline_release_activations"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
      reference :release, on_delete: :delete
      reference :activated_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :environment_id, :activated_at],
        name: "pipeline_release_activations_newest_index"
    end
  end

  actions do
    defaults [:read]

    create :record do
      description "Records a release made live in an environment."

      accept [
        :tenant_id,
        :release_id,
        :environment_id,
        :items,
        :api_versions,
        :api_releases_as_of,
        :activated_by_id
      ]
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
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :environments}
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end
  end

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

    attribute :environment_id, :uuid do
      allow_nil? false
      public? true
      description "The environment it went live in."
    end

    attribute :items, :map do
      allow_nil? false
      public? true
      description "The whole set the environment serves: pipeline id => revision."
    end

    attribute :api_versions, :map do
      public? true

      description "The API versions its traffic reads: API definition id => the exact " <>
                    "release version, recorded when it went live."
    end

    attribute :api_releases_as_of, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "Its traffic picks among the API definition releases made by then."
    end

    attribute :compile_state, :atom do
      public? true
      constraints one_of: [:compiling, :compiled, :failed]
      description "How the set is compiled: nil before any compile (interpreted)."
    end

    attribute :compiled_version, :integer do
      public? true
      description "The compiled version the environment runs, while compile_state is compiled."
    end

    attribute :compile_error, :string do
      public? true
      description "Why the compile failed, while compile_state is failed."
    end

    attribute :git_state, :atom do
      public? true
      constraints one_of: [:writing, :written, :failed]

      description "Writing the release to the next environment's git branch: nil when " <>
                    "there is none to write to."
    end

    attribute :git_branch, :string do
      public? true
      description "The branch the release was written to."
    end

    attribute :git_commit, :string do
      public? true
      description "The commit the branch holds the release in, while git_state is written."
    end

    attribute :git_error, :string do
      public? true
      description "Why the write failed, while git_state is failed."
    end

    attribute :write_back_state, :atom do
      public? true
      constraints one_of: [:writing, :written, :failed]

      description "Writing the release back to this environment's own git branch, when it " <>
                    "has one and the release did not come from it (a hotfix): nil otherwise."
    end

    attribute :write_back_branch, :string do
      public? true
      description "The environment's own branch the release was written back to."
    end

    attribute :write_back_commit, :string do
      public? true
      description "The commit the branch holds the release in, while write_back_state is written."
    end

    attribute :write_back_error, :string do
      public? true
      description "Why the write back failed, while write_back_state is failed."
    end

    create_timestamp :activated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? true
    end

    belongs_to :release, Alternera.Pipelines.PipelineRelease do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :activated_by, Alternera.Accounts.User do
      attribute_writable? true
      public? true
    end
  end
end
