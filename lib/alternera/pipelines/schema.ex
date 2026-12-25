defmodule Alternera.Pipelines.Schema do
  @moduledoc """
  A tenant's stored JSON Schema, referred to by name from a Validate JSON
  step, a `json_schema` test assertion or another schema, as
  `{"$ref": "registry:<name>"}`.

  A name is unique in its tenant and carries a namespace (`orders/Order`),
  so an imported definition's `Error` does not collide with another's: the
  API definition with that namespace owns the schema, and a new schema in a
  namespace without one gets a definition that only holds schemas
  (`ApiDefinitions.ensure_for_namespace/2`). A name without a namespace is
  refused on create; one stored before that rule is kept. `format` is `:json_schema` alone today; it is there so
  another format can come without reshaping the rows.

  `source` is the schema as the user wrote it, in YAML (`YamlSource`): its
  comments and key order are kept, and `body`, the map every validator
  reads, is read from it at every save. A save that gives only `body`
  writes the source from it.

  `revision` counts the saves that changed the source or the body, from 1. Every save is
  kept as a version (`Schema.Version`, a snapshot with who made it), and a
  pipeline release records the revision of each schema its pipelines
  reach, so live traffic under release control keeps the body it was
  released with (`SchemaRegistry.pinned/2`).

  A body is checked at save as a validator will read it
  (`SchemaRegistry.Validate`): it builds, every `registry:` reference
  names a schema that exists, and the closure stays within
  `SchemaRegistry.Closure.max_schemas/0`. A save drops the tenant's
  prepared pipelines (`SchemaRegistry.saved/1`), so the next request
  prepares them with the new body; a delete is refused while anything
  refers to the schema (`SchemaRegistry.Validate.NotInUse`).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.YamlSource

  @max_body_bytes 262_144
  @max_source_bytes 2 * @max_body_bytes

  @doc "The largest body, in bytes as JSON."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_body_bytes

  postgres do
    table "pipeline_schemas"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  json_api do
    type "schema"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/schemas"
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

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  code_interface do
    domain Alternera.Pipelines
    define :list_for_tenant, action: :for_tenant, args: [:tenant_id]

    define :get_by_name,
      action: :by_name,
      args: [:tenant_id, :name],
      get?: true,
      not_found_error?: false

    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's schemas."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    read :for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [name: :asc])
    end

    read :by_name do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :name, :string, allow_nil?: false
      get? true
      filter expr(tenant_id == ^arg(:tenant_id) and name == ^arg(:name))
    end

    create :create do
      primary? true
      accept [:tenant_id, :name, :description, :format, :source, :body, :labels]
      change {YamlSource.Change, value: :body, max_bytes: @max_source_bytes}
      validate {SchemaRegistry.Validate, []}, before_action?: true
      change before_action(&__MODULE__.namespaced/2)
      change before_action(&__MODULE__.first_revision/2)
      change after_action(&__MODULE__.ensure_definition/3)
      change after_transaction(&__MODULE__.saved/3)
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:description, :source, :body, :labels]

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The schema's updated_at as you last read it; the update is refused if " <>
                      "the schema was saved since."
      end

      change {YamlSource.Change, value: :body, max_bytes: @max_source_bytes}
      validate {SchemaRegistry.Validate, []}, before_action?: true
      change {SchemaRegistry.LockedSave, versioned: [:body, :source]}
      change after_transaction(&__MODULE__.saved/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      validate {SchemaRegistry.Validate.NotInUse, []}, before_action?: true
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

      description ~s(Unique in the tenant: segments of letters, digits, _, . and -, joined by / for a namespace \(orders/Order\). Referred to as {"$ref": "registry:<name>"}.)
    end

    attribute :description, :string do
      allow_nil? true
      public? true
      constraints max_length: 1000
    end

    # Key-value labels, shown beside the schema on its API definition's
    # Schemas tab, as pipelines and tests have; a change to them keeps the
    # revision.
    attribute :labels, :map do
      allow_nil? false
      default %{}
      public? true
      description "Key-value labels for organizing schemas (text keys and values)"
    end

    attribute :format, :atom do
      allow_nil? false
      default :json_schema
      public? true
      constraints one_of: [:json_schema]

      description "json_schema: a JSON Schema in 2020-12 (the default) or draft 7, by its $schema."
    end

    attribute :source, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false

      description "The schema as YAML, as written (comments and key order kept), at most " <>
                    "#{@max_source_bytes} bytes; JSON given here is kept as YAML."
    end

    attribute :body, :map do
      allow_nil? false
      public? true
      description "The schema read from source, at most #{@max_body_bytes} bytes as JSON."
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true
      description "Counts the saves that changed the text, a comment included, from 1."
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
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
  end

  @doc false
  def first_revision(changeset, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
    name = Ash.Changeset.get_attribute(changeset, :name)

    Ash.Changeset.force_change_attribute(
      changeset,
      :revision,
      SchemaRegistry.first_revision(tenant_id, name)
    )
  end

  @doc false
  # A new schema goes under a namespace (`orders/Order`): the API
  # definition with that namespace owns it.
  def namespaced(changeset, _context) do
    name = Ash.Changeset.get_attribute(changeset, :name)

    if is_binary(name) and ApiDefinitions.namespace_of(name) == nil,
      do:
        Ash.Changeset.add_error(changeset,
          field: :name,
          message:
            "needs a namespace, the API definition that owns it: <namespace>/#{name} " <>
              "(common/#{name}, orders/#{name})"
        ),
      else: changeset
  end

  @doc false
  # The namespace gets a schema library when it has no definition
  # (`ApiDefinitions.ensure_for_namespace/2`), in the same transaction. An
  # import, which creates the definition itself after its schemas, says so
  # with `definition_follows: true` in the context.
  def ensure_definition(changeset, schema, _context) do
    if Map.get(changeset.context, :definition_follows) == true do
      {:ok, schema}
    else
      namespace = ApiDefinitions.namespace_of(schema.name)

      case ApiDefinitions.ensure_for_namespace(schema.tenant_id, namespace) do
        :ok -> {:ok, schema}
        # Logged by `ensure_for_namespace/2`.
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc false
  def saved(_changeset, {:ok, record}, _context) do
    SchemaRegistry.saved(record.tenant_id)
    {:ok, record}
  end

  def saved(_changeset, result, _context), do: result
end
