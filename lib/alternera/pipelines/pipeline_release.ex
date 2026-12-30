defmodule Alternera.Pipelines.PipelineRelease do
  @moduledoc """
  One release of a tenant's pipelines. `selection` is what it holds, pipeline
  id => revision, pinned when it is made. It waits, *ready*, until it is
  activated, and can be exported in the meantime; an imported release lands
  here too.

  Activating puts the selection over what is live and keeps the result in
  `items`, the whole released set, so releases made side by side do not undo
  each other and going back to a release is one more release with its
  `items` (`Changes.ApplyRelease`). `items` is nil on a ready release.

  `version` is a semantic version (`Pipelines.Semver`), unique in the
  tenant; `number` counts every release, those made live at once (release
  control turned on, a rollback) included, which have no version.

  `pinned_tests` holds the tests of those pipelines as the release froze them
  (`Testing.PipelineTests.freeze/2`), which its file carries. They hold
  recorded values and are not public: they leave only through
  `Exporter.export_release/2`, masked for its reader. `pinned_triggers`
  holds their triggers as it froze them, written when it is activated
  (`Pipelines.Triggers.Transfer`): a new one arrives disabled.

  The rows are the log; what the proxy reads is
  `pipelines.released_revision`, which the activation's transaction writes.
  See `Pipelines.Releases`.
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias Alternera.Pipelines.ApiDefinitions.Versions.ValidVersion
  alias Alternera.Pipelines.ReleaseApi

  postgres do
    table "pipeline_releases"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
      reference :created_by, on_delete: :nilify
      reference :released_by, on_delete: :nilify
    end
  end

  # Every route is a generic action answering `ReleaseApi`'s map, as the
  # MCP tools do; `pinned_tests` holds recorded values and stays off them.
  json_api do
    type "pipeline_release"

    routes do
      base "/tenants/:tenant_id/pipeline-releases"
      route :get, "/", :api_list
      route :post, "/", :api_create
      route :post, "/control", :api_set_control
      route :get, "/environments", :api_environments
      route :get, "/:id", :api_get
      route :post, "/:id/activate", :api_activate
      route :post, "/:id/promote", :api_promote
      route :post, "/:id/rollback", :api_roll_back
      route :get, "/:id/export", :api_export
      route :delete, "/:id", :api_discard
    end
  end

  actions do
    defaults [:read]

    action :api_list, :map do
      description "The tenant's releases, newest first: number, name, state, what each holds."
      run fn input, context -> ReleaseApi.list(input.arguments, context) end
    end

    action :api_get, :map do
      description "One release."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> ReleaseApi.get(input.arguments, context) end
    end

    action :api_create, :map do
      description "A ready release of the chosen pipelines at their current revisions, " <>
                    "with their tests frozen. Nothing live changes."

      argument :pipeline_ids, {:array, :uuid},
        description: "The pipelines it holds; every pipeline without it"

      argument :version, :string,
        constraints: [max_length: 40],
        description: "MAJOR.MINOR.PATCH; the next minor without one"

      argument :name, :string, constraints: [max_length: 200]
      argument :note, :string, constraints: [max_length: 5000]
      run fn input, context -> ReleaseApi.create(input.arguments, context) end
    end

    action :api_activate, :map do
      description "Make a ready release live, over what is live now. Needs release control. " <>
                    "With environment_id, make it live in that environment instead: its " <>
                    "selection over what the environment serves, any release, no release " <>
                    "control needed."

      argument :id, :uuid, allow_nil?: false

      argument :environment_id, :uuid,
        description:
          "An environment that takes releases (licensed): the release goes live there only"

      run fn input, context -> ReleaseApi.activate(input.arguments, context) end
    end

    action :api_promote, :map do
      description "Make a release live in the next environment, in the tenant's order, after " <>
                    "the furthest one it is live in; the default environment (Live) is last " <>
                    "and needs release control. Environments that follow saves are skipped."

      argument :id, :uuid, allow_nil?: false
      run fn input, context -> ReleaseApi.promote(input.arguments, context) end
    end

    action :api_roll_back, :map do
      description "Go back to a release. With environment_id, in that environment: the set " <>
                    "the release served there when it was last made live in it. Without, " <>
                    "for the default environment: a new release with its set, which needs " <>
                    "release control."

      argument :id, :uuid, allow_nil?: false

      argument :environment_id, :uuid,
        description: "An environment that takes releases (licensed); the default one without"

      run fn input, context -> ReleaseApi.roll_back(input.arguments, context) end
    end

    action :api_environments, :map do
      description "What each environment runs, in the tenant's order with the default one " <>
                    "(Live) last: its release and its pipelines' revisions."

      run fn input, context -> ReleaseApi.environments(input.arguments, context) end
    end

    action :api_discard, :map do
      description "Delete a ready release; an activated one is the log and stays."
      argument :id, :uuid, allow_nil?: false
      run fn input, context -> ReleaseApi.discard(input.arguments, context) end
    end

    action :api_export, :map do
      description "The release's file as YAML, or as a directory of files, masked for the caller."
      argument :id, :uuid, allow_nil?: false

      argument :layout, :atom,
        default: :file,
        constraints: [one_of: [:file, :directory]],
        description:
          "file: one YAML document (yaml). directory: the form git carries, " <>
            "release.yaml and a file per pipeline with no database ids or export time " <>
            "(files, each with path, content and encoding utf8 or base64)."

      argument :include_files, :boolean,
        default: true,
        description:
          "Carry the uploaded files its steps pin (WebAssembly modules, base64). " <>
            "false names them by digest in files_left_out instead."

      run fn input, context -> ReleaseApi.export(input.arguments, context) end
    end

    action :api_set_control, :map do
      description "Switch release control. Turning it on releases what is served, so " <>
                    "traffic does not change."

      argument :release_control, :boolean
      run fn input, context -> ReleaseApi.set_control(input.arguments, context) end
    end

    create :prepare do
      primary? true
      description "A ready release: the chosen pipelines pinned, nothing live changes."
      accept [:tenant_id, :version, :name, :note, :imported_from]
      change &ValidVersion.trim/2
      validate {ValidVersion, []}

      argument :pipeline_ids, {:array, :uuid} do
        description "The pipelines to hold, at their current revision."
      end

      argument :revisions, :map do
        description "The exact selection, pipeline id => revision, in place of pipeline_ids."
      end

      argument :triggers, :map do
        description "The triggers it holds, pipeline id => documents, in place of the ones " <>
                      "saved (an imported release's)."
      end

      argument :api_versions, :map do
        description "The API versions it records, API definition id => an exact release " <>
                      "version, in place of each definition's Active version (an imported " <>
                      "release's, as its file recorded them)."
      end

      change {Alternera.Pipelines.Changes.ApplyRelease, activate?: false}
    end

    create :release do
      description "A release live at once: release control turned on, or a rollback."
      accept [:tenant_id, :version, :name, :note]
      change &ValidVersion.trim/2
      validate {ValidVersion, []}

      argument :from_release_id, :uuid do
        description "An earlier release of the tenant to go back to."
      end

      argument :revisions, :map do
        description "The exact set to release, in place of what is stored."
      end

      change {Alternera.Pipelines.Changes.ApplyRelease, activate?: true}
    end

    update :activate do
      description "Makes a ready release live."
      accept []
      require_atomic? false

      change {Alternera.Pipelines.Changes.ApplyRelease, activate?: true}
    end

    update :change_selection do
      description "Adds pipelines to a ready release at their current revision, or takes them out."
      accept []
      require_atomic? false

      argument :add, {:array, :uuid} do
        default []
        description "Pipelines to hold at their current revision; one held already moves to it."
      end

      argument :revisions, :map do
        default %{}
        description "Pipelines to hold at exactly this revision: pipeline id => revision."
      end

      argument :remove, {:array, :uuid} do
        default []
        description "Pipelines to take out of the release."
      end

      change Alternera.Pipelines.Changes.EditSelection
    end

    destroy :discard do
      description "Deletes a ready release; an activated one is the log and stays."
      require_atomic? false

      validate attribute_equals(:activated_at, nil) do
        message "an activated release cannot be deleted"
      end

      change Alternera.Pipelines.Changes.GuardDiscard
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # The API's reads: a member of the tenant.
    policy action([:api_list, :api_get, :api_environments]) do
      authorize_if {Alternera.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :developer, :log_viewer]}
    end

    # The writes, and the export (`ExportImport.Picks.may_export?/2`), which
    # is masked for whom it is.
    policy action([
             :api_export,
             :api_create,
             :api_activate,
             :api_promote,
             :api_roll_back,
             :api_discard
           ]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    # Release control is a setting of the tenant (`Tenant`'s update policy
    # asks the same), so switching it stays with the tenant admin.
    policy action(:api_set_control) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/alternera/multitenancy_invariant_test.exs.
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

    attribute :version, :string do
      public? true
      constraints max_length: 40

      description "MAJOR.MINOR.PATCH, unique in the tenant; a ready release made without " <>
                    "one gets the next minor. Nil on one made live at once (release control " <>
                    "turned on, a rollback) and on one made before releases had versions."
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

    attribute :pinned_tests, :map do
      description "The chosen pipelines' tests when it was made: pipeline id => their documents."
    end

    attribute :pinned_triggers, :map do
      description "The chosen pipelines' triggers when it was made: pipeline id => their " <>
                    "documents (`Pipelines.Triggers.Transfer`), written when it is activated."
    end

    attribute :pinned_schemas, :map do
      description "Every registry schema of the tenant when it was made: name => revision " <>
                    "(`SchemaRegistry`), what live traffic reads while it is active. Nil " <>
                    "for a release made before schemas were pinned."
    end

    attribute :pinned_examples, :map do
      description "Every API example of the tenant when it was made: example id => its " <>
                    "revision and position (`ApiExamples.pin/0`; the revision alone in a " <>
                    "release made before positions were pinned), what a Serve API step " <>
                    "publishes on live traffic while it is active. Nil for a release made " <>
                    "before examples were pinned."
    end

    attribute :pinned_definitions, :map do
      description "Every API definition of the tenant when it was made: definition id => " <>
                    "revision (`ApiDefinitions`), what release control serves while it is " <>
                    "active. Nil for a release made before definitions were pinned."
    end

    attribute :api_versions, :map do
      public? true

      description "The API versions it uses: API definition id => the exact release version " <>
                    "(3.0.1), each definition's Active version when the release was made " <>
                    "(a rollback's those of the release it goes back to). Live traffic reads " <>
                    "them while it is active (`ApiDefinitions.StepSettings`)."
    end

    attribute :api_releases_as_of, :utc_datetime_usec do
      description "While it is active, live traffic picks among the API definition " <>
                    "releases made by then (`ApiDefinitions.Versions.cutoff/2`): when it " <>
                    "went live (a ready one when it was activated), or a rollback's release's. Nil before it was recorded: " <>
                    "inserted_at stands in."
    end

    attribute :activated_at, :utc_datetime_usec do
      public? true
      description "When it went live; nil while it is ready."
    end

    attribute :imported_from, :map do
      public? true

      description "The release it was imported from: its name, number and export time, " <>
                    "where it was written (source: installation, release, environment, " <>
                    "promoted_by) and the plain values its file suggested for its variables."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :created_by, Alternera.Accounts.User do
      attribute_writable? true
      public? true
    end

    belongs_to :released_by, Alternera.Accounts.User do
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_number, [:tenant_id, :number]
    identity :unique_version, [:tenant_id, :version]
  end
end
