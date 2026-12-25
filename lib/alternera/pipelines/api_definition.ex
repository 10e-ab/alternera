defmodule Alternera.Pipelines.ApiDefinition do
  @moduledoc """
  A tenant's API definition: an OpenAPI 3.1 document for an API it runs
  through the proxy, the hosts it covers and the namespace its schemas live
  under in the registry (`Pipelines.Schema`). A pipeline is under a
  definition when its `host_pattern` matches one of the definition's hosts
  (`ApiDefinitions.hosts/2`, `ApiDefinitions.Drift.under?/2`) and, with a
  `base_path`, its path conditions can match a path under it
  (`ApiDefinitions.BasePath`); the definition and those pipelines are
  compared in a drift report (`ApiDefinitions.Drift`), never synced.

  `base_path` is OpenAPI's `servers[].url` path: the document's paths are
  written after it, so `/orders` under `/v1` is the request path
  `/v1/orders`.

  The hosts are either a reverse site's (`reverse_site_id`, followed as the
  site's hostnames change) or a typed list (`hosts`, each an exact host or
  `*.suffix`, as a pipeline's host pattern takes); one of the two, not
  both. A site deleted since leaves the definition with no hosts.

  `active_version` is one of its releases (`ApiDefinitionRelease`), set
  with `make_active` (`ApiDefinitions.ActiveVersion` checks it exists): the
  version a pipeline release takes and records (`api_versions`), and what
  live traffic reads without release control. A step that names the
  definition with no version follows it; traffic in an environment that
  follows saves and pipeline tests read the definition as stored, the Draft (`ApiDefinitions.StepSettings`).

  A Validate API definition step names a definition by `name`; a delete
  or a rename is refused while a stored pipeline's step names it
  (`ApiDefinitions.NotInUse`).

  `source` is the document as the user wrote it, in YAML
  (`Pipelines.YamlSource`): its comments and key order are kept, and
  `document`, the map the drift report and the generator read, is read from
  it at every save. A save that gives only `document` writes the source
  from it.

  The document is stored with its schemas in the registry: an import puts
  `components.schemas` there under `namespace` and rewrites
  `#/components/schemas/X` to `registry:<namespace>/X`
  (`ApiDefinitions.OpenApi`), so the stored document refers to them as
  `{"$ref": "registry:<name>"}`, and writing the document out turns them
  back into components.

  `revision` counts the saves that changed what the definition says (the
  document, its hosts, its base path or its namespace), from 1; a change of name,
  description or labels keeps it. Every save is a version (a snapshot with
  who made it), and each records the revision of every registry schema its
  document reaches (`schema_revisions`), so an old revision reads back with
  its schemas as they were. A pipeline release pins every definition's
  revision (`PipelineRelease.pinned_definitions`), as it pins schemas: with
  release control on, the drift report's live side reads the released
  revision.

  A save is locked as a schema's is (`SchemaRegistry.LockedSave`): the
  revision is the locked row's plus one, and an editor's save made stale by
  another is refused (`expected_updated_at`).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource, AshJsonApi.Resource]

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.SchemaRegistry.LockedSave
  alias Alternera.Pipelines.YamlSource

  @max_document_bytes 2_097_152
  @max_source_bytes 2 * @max_document_bytes
  @max_hosts 50
  @versioned_attributes [
    :source,
    :document,
    :hosts,
    :reverse_site_id,
    :base_path,
    :namespace,
    :access_check,
    :scope_holders
  ]

  @doc "The largest document, in bytes as JSON."
  @spec max_document_bytes() :: pos_integer()
  def max_document_bytes, do: @max_document_bytes

  @doc "The most hosts a definition lists."
  @spec max_hosts() :: pos_integer()
  def max_hosts, do: @max_hosts

  @doc "The attributes whose change takes the next revision."
  @spec versioned() :: [atom()]
  def versioned, do: @versioned_attributes

  postgres do
    table "api_definitions"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :reverse_site, on_delete: :nilify
    end
  end

  # Read and delete only: a definition is written through its editor, the
  # MCP tools or an import, which keep its schemas, examples and releases
  # together (`ApiDefinitions`, `ExportImport.ApiDefinitionImport`).
  json_api do
    type "api_definition"

    routes do
      base "/tenants/:tenant_id/api-definitions"
      index :api_read
      get :read
      delete :destroy
    end

    default_fields [
      :id,
      :name,
      :description,
      :namespace,
      :hosts,
      :base_path,
      :labels,
      :revision,
      :changed_at,
      :updated_at
    ]
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at, :changed_at])
  end

  @doc """
  Creates a definition, or turns the schema library holding its namespace
  into it (`ApiDefinitions.create/2`). `insert/2` is the plain create.
  """
  @spec create(map(), keyword()) :: {:ok, Ash.Resource.record()} | {:error, term()}
  def create(attrs, opts \\ []), do: ApiDefinitions.create(attrs, opts)

  code_interface do
    domain Alternera.Pipelines
    define :list_for_tenant, action: :for_tenant, args: [:tenant_id]

    define :get_by_name,
      action: :by_name,
      args: [:tenant_id, :name],
      get?: true,
      not_found_error?: false

    # `create/2` below goes through `ApiDefinitions.create/2`, which
    # inserts with this or turns a schema library into the new API.
    define :insert, action: :create
    define :update
    define :make_active, args: [:active_version]
    define :destroy
  end

  actions do
    defaults [:read]

    read :for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [name: :asc])
    end

    # The JSON:API index: paginated, as every collection route is.
    read :api_read do
      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [name: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :changed_at}
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_name do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :name, :string, allow_nil?: false
      get? true
      filter expr(tenant_id == ^arg(:tenant_id) and name == ^arg(:name))
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :labels,
        :namespace,
        :hosts,
        :reverse_site_id,
        :base_path,
        :source,
        :document,
        :access_check,
        :scope_holders
      ]

      change &ApiDefinitions.normalize_base_path/2
      change &ApiDefinitions.Access.put_holders/2
      change {YamlSource.Change, value: :document, max_bytes: @max_source_bytes}
      validate {ApiDefinitions.Validate, []}, before_action?: true
      change before_action(&ApiDefinitions.record_schema_revisions/2)
      change after_transaction(&__MODULE__.saved/3)
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :description,
        :labels,
        :namespace,
        :hosts,
        :reverse_site_id,
        :base_path,
        :source,
        :document,
        :access_check,
        :scope_holders
      ]

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The definition's updated_at as you last read it; the update is refused " <>
                      "if the definition was saved since."
      end

      change &ApiDefinitions.normalize_base_path/2
      change &ApiDefinitions.Access.put_holders/2
      change {YamlSource.Change, value: :document, max_bytes: @max_source_bytes}
      validate {ApiDefinitions.Validate, []}, before_action?: true
      validate {ApiDefinitions.NotInUse, []}, before_action?: true
      change {LockedSave, versioned: @versioned_attributes, noun: "API definition"}
      change before_action(&ApiDefinitions.record_schema_revisions/2)
      change after_transaction(&__MODULE__.saved/3)
    end

    update :make_active do
      description "Makes one of the definition's releases its Active version: what the next " <>
                    "pipeline release takes, and without release control what live traffic " <>
                    "checks against."

      accept [:active_version]
      require_atomic? false
      change &ApiDefinitions.ActiveVersion.trim/2
      # Not a save of the definition: `updated_at` stays, so an editor open
      # on it elsewhere keeps its Save (`expected_updated_at`).
      change fn changeset, _context ->
        Ash.Changeset.force_change_attribute(changeset, :updated_at, changeset.data.updated_at)
      end

      validate {ApiDefinitions.ActiveVersion, []}, before_action?: true
      change after_transaction(&__MODULE__.saved/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      validate {ApiDefinitions.NotInUse, []}, before_action?: true
      change before_action(&ApiDefinitions.delete_held_schemas/2)
      change {Alternera.Pipelines.Changes.DiscardEditingDraft, kind: :api_definition}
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

    policy action_type([:update, :destroy]) do
      # A key acts with the lower of its role and its owner's: a
      # log_viewer key of a tenant admin must not pass on the owner's
      # membership (`ApiKeyRole` only fails to authorize, it never forbids).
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
      description "Unique in the tenant."
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 1000
    end

    attribute :labels, :map do
      allow_nil? false
      default %{}
      public? true
      description "Key-value labels for organizing definitions (text keys and values)"
    end

    attribute :namespace, :string do
      allow_nil? false
      public? true
      constraints max_length: 200

      description "Where the definition's components.schemas live in the registry " <>
                    "(orders: orders/Order). Unique in the tenant."
    end

    attribute :hosts, {:array, :string} do
      allow_nil? false
      default []
      public? true

      description "The hosts the definition covers, each exact or *.suffix, when it names no " <>
                    "reverse site; at most #{@max_hosts}."
    end

    attribute :base_path, :string do
      allow_nil? true
      public? true
      constraints max_length: 500

      description "The path the document's paths are written after, as OpenAPI's servers " <>
                    "url (/v1: the document's /orders is the request path /v1/orders); none " <>
                    "when its paths are the request paths."
    end

    attribute :access_check, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether the proxy checks every request to the API (a host of it, a path " <>
                    "under its base path) before any pipeline runs: the request must be one " <>
                    "of the document's operations, and its client must hold a scope the " <>
                    "operation's security asks for (scope_holders, or the token it signed " <>
                    "in with). An operation whose security asks for nothing is open."
    end

    attribute :scope_holders, :map do
      allow_nil? false
      default %{}
      public? true

      description "Who holds each scope of the API: scope => {\"groups\": [group names], " <>
                    "\"clients\": [client ids]}. A client holds a scope when it, or one of " <>
                    "its groups, is listed under it; a token's own scopes count as well."
    end

    attribute :source, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false

      description "The OpenAPI document as YAML, as written (comments and key order kept), " <>
                    "at most #{@max_source_bytes} bytes; JSON given here is kept as YAML."
    end

    attribute :document, :map do
      allow_nil? false
      public? true

      description "The OpenAPI 3.1 document, its schemas referred to as registry:<name>; at " <>
                    "most #{@max_document_bytes} bytes as JSON."
    end

    attribute :active_version, :string do
      allow_nil? true
      public? true
      constraints max_length: 40

      description "The Active version: one of the definition's releases, exactly (3.0.1). " <>
                    "A step that names the definition and no version reads it on live " <>
                    "traffic: through the active pipeline release, which recorded it, under " <>
                    "release control; at once without. Nil until a release is made active."
    end

    attribute :schema_revisions, :map do
      allow_nil? false
      default %{}
      public? true

      description "The revision of every registry schema the document reaches when it was " <>
                    "saved: name => revision."
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true

      description "Counts the saves that changed the text (a comment included), the hosts, " <>
                    "the reverse site, the base path or the namespace."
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
      description "When the record or a part of it last changed: an example or a release."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :reverse_site, Alternera.Proxy.ReverseSite do
      domain Alternera.Proxy
      allow_nil? true
      attribute_writable? true
      public? true
    end

    # Its scenarios (`ApiExample`), counted for the APIs list.
    has_many :examples, Alternera.Pipelines.ApiExample do
      destination_attribute :api_definition_id
    end
  end

  aggregates do
    # How many examples it has, counted in the database (the APIs list).
    count :example_count, :examples
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
    identity :unique_namespace, [:tenant_id, :namespace]
  end

  @doc false
  # A save inside a surrounding transaction (`Mcp.DriftFixes`) is announced
  # by its caller once that transaction committed, as
  # `ClearCacheAfterChange` does for pipelines.
  def saved(%{context: %{announce: :after_commit}}, {:ok, _record} = result, _context),
    do: result

  def saved(changeset, {:ok, record}, _context) do
    ApiDefinitions.saved(record.tenant_id)

    ApiDefinitions.changed(
      record.tenant_id,
      record.id,
      if(changeset.action_type == :destroy, do: :deleted, else: :changed)
    )

    {:ok, record}
  end

  def saved(_changeset, result, _context), do: result
end
