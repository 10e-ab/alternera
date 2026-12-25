defmodule Alternera.Pipelines.ApiDefinitionRelease do
  @moduledoc """
  A released version of an API definition (`Pipelines.ApiDefinition`) or a
  schema library (a definition with no operations): its document as it was
  at one revision, under a semantic version (`Pipelines.Semver`), with
  every registry schema it reaches, body and all (`schemas`). A release is
  never changed: what it says is what every link to it reads, whatever the
  definition and the registry hold later.

  A link names a definition and a version range: a Validate API definition
  step (`ApiDefinitions.StepSettings`, the setting beside the name with
  `_version` after its key) and a step's registry reference
  (`registry:orders/Order@^1.4`, `SchemaRegistry`). The range picks the
  highest release it matches (`ApiDefinitions.Versions.resolve/4`).

  A definition that refers to schemas of another namespace says which
  releases of it it was written against, in its document under
  `x-alternera-dependencies` (`common: ^2.1`), and a release takes those
  schemas from the highest release of each that matches
  (`ApiDefinitions.Versions.release/4`); its own namespace's schemas are
  taken as they are stored. `dependencies` keeps the versions it took.

  A release is made from the definition as it is stored
  (`release/4`), or written as an import gives it (`:import`). It is not
  deleted; the definition's delete takes its releases with it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Pipelines.ApiDefinitions.Versions

  @doc "Releases the definition as it is stored; see `ApiDefinitions.Versions.release/4`."
  defdelegate release(tenant_id, definition_id, version, opts), to: Versions

  postgres do
    table "api_definition_releases"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :api_definition, on_delete: :delete
      reference :released_by, on_delete: :nilify
    end
  end

  code_interface do
    domain Alternera.Pipelines
    define :list_for_tenant, action: :for_tenant, args: [:tenant_id]
    define :list_for_definition, action: :for_definition, args: [:tenant_id, :api_definition_id]
  end

  actions do
    defaults [:read]

    read :for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [inserted_at: :desc])
    end

    read :for_definition do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :api_definition_id, :uuid, allow_nil?: false

      filter expr(tenant_id == ^arg(:tenant_id) and api_definition_id == ^arg(:api_definition_id))

      prepare build(sort: [inserted_at: :desc])
    end

    create :create do
      primary? true
      description "A release as `ApiDefinitions.Versions` builds it, or as an import gives it."

      accept [
        :tenant_id,
        :api_definition_id,
        :name,
        :namespace,
        :version,
        :revision,
        :base_path,
        :document,
        :schemas,
        :examples,
        :dependencies,
        :notes,
        :released_by_id,
        :imported
      ]

      change &Versions.ValidVersion.trim/2
      validate {Versions.ValidVersion, []}
      change after_transaction(&__MODULE__.saved/3)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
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
  end

  changes do
    # A definition's export carries its releases, so a new one is a change of
    # the definition (`updated_since`).
    change {Alternera.Changes.TouchParent,
            parents: [{Alternera.Pipelines.ApiDefinition, :api_definition_id}]}
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "The definition's name when it was released."
    end

    attribute :namespace, :string do
      allow_nil? false
      public? true
      constraints max_length: 200

      description "The definition's namespace when it was released: a registry reference " <>
                    "under it with a version reads this release's schemas."
    end

    attribute :version, :string do
      allow_nil? false
      public? true
      constraints max_length: 40
      description "MAJOR.MINOR.PATCH, unique for the definition."
    end

    attribute :revision, :integer do
      allow_nil? false
      public? true
      description "The definition's revision it was made from."
    end

    attribute :base_path, :string do
      allow_nil? true
      public? true
      constraints max_length: 500
    end

    attribute :document, :map do
      allow_nil? false
      public? true
      description "The OpenAPI document as released, its schemas referred to as registry:<name>."
    end

    attribute :schemas, :map do
      allow_nil? false
      default %{}
      public? true

      description "Every registry schema the release reaches: name => %{revision, body}, " <>
                    "its own namespace's whole."
    end

    attribute :examples, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description "The definition's examples (Pipelines.ApiExample) as released: a list of " <>
                    "%{operation, key, revision, body}, by operation and key."
    end

    attribute :dependencies, :map do
      allow_nil? false
      default %{}
      public? true

      description "The release of each other namespace it took schemas from: namespace => version."
    end

    attribute :notes, :string do
      allow_nil? true
      public? true
      constraints max_length: 5000
    end

    attribute :imported, :boolean do
      allow_nil? false
      default false
      public? true
      description "Written by an import rather than released here."
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :api_definition, Alternera.Pipelines.ApiDefinition do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :released_by, Alternera.Accounts.User do
      domain Alternera.Accounts
      allow_nil? true
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_version, [:tenant_id, :api_definition_id, :version]
  end

  @doc false
  def saved(_changeset, {:ok, record}, _context) do
    Versions.saved(record.tenant_id)
    {:ok, record}
  end

  def saved(_changeset, result, _context), do: result
end
