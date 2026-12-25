defmodule Alternera.Pipelines.ApiExample do
  @moduledoc """
  One example of an API definition's operation: a scenario, a use case
  with its request and the responses it expects
  (`ApiDefinitions.Examples`, which has the format). It belongs to one
  definition (`api_definition_id`) and names its operation by the
  `Operations` key (`GET /orders`, the path as the document writes it)
  and its `key`, the name OpenAPI's named examples share; the three are
  unique together.

  No document refers to an example: the stored document keeps none
  (`ApiDefinitions.Import` reads them out), and writing the document out
  (Download, Serve API) writes each example back as Example Objects under
  its key (`ApiDefinitions.Examples.expand/2`). When the document changes
  under an example (a path renamed, a parameter dropped) the example is
  kept, detached, and left out of what is written; a save of its body is
  refused until it fits the operation again (`ApiExamples.Validate`).

  `source` is the example as the user wrote it, in YAML (`YamlSource`),
  and `body` the map read from it at every save, as on a schema.
  `revision` counts the saves that changed either, or the key (a rename),
  from 1; every save is kept as a version, so a release that pinned a
  revision (`PipelineRelease.pinned_examples`, `ApiDefinitionRelease.examples`)
  reads it back after later edits (`ApiExamples`), under the key it had
  then.

  `position` is where the example stands among its operation's, the order
  they are listed in everywhere (the key breaks a tie). A new example
  lands last (`ApiExamples.LandLast`); `ApiExamples.move/3` and
  `ApiExamples.reorder/5` change it, outside the update action: a move
  takes no revision, makes no version and leaves `updated_at`, so an
  editor open on the example still saves.

  A save drops the tenant's prepared pipelines and tells the pages listing
  definitions (`ApiDefinitions.saved/1`): a Serve API step serves the
  examples too.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.SchemaRegistry.LockedSave
  alias Alternera.Pipelines.YamlSource

  @max_body_bytes 262_144
  @max_source_bytes 2 * @max_body_bytes

  @doc "The largest body, in bytes as JSON."
  @spec max_body_bytes() :: pos_integer()
  def max_body_bytes, do: @max_body_bytes

  @doc """
  Whether `key` is one a person or an agent may give a new example:
  letters, digits, dots, dashes and underscores. A document's own named
  examples keep the names it writes (`ApiDefinitions.Import`), so the
  resource itself takes any key.
  """
  @spec valid_new_key?(String.t()) :: boolean()
  def valid_new_key?(key) when is_binary(key), do: Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, key)

  @doc "What `valid_new_key?/1` refuses, in words."
  @spec new_key_rule(String.t()) :: String.t()
  def new_key_rule(noun \\ "key"),
    do: "A #{noun} is letters, digits, dots, dashes and underscores (open-orders)."

  @key_taken_message "is already used by another example of this operation"

  @doc "What a key another example of the operation has is refused with, under `key`."
  @spec key_taken_message() :: String.t()
  def key_taken_message, do: @key_taken_message

  postgres do
    table "pipeline_api_examples"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :api_definition, on_delete: :delete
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
    define :for_definition, action: :for_definition, args: [:api_definition_id]

    define :by_key,
      action: :by_key,
      args: [:api_definition_id, :operation, :key],
      not_found_error?: false

    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    read :for_definition do
      argument :api_definition_id, :uuid, allow_nil?: false
      filter expr(api_definition_id == ^arg(:api_definition_id))
      prepare build(sort: [operation: :asc, position: :asc, key: :asc])
    end

    read :by_key do
      description "The example of a definition's operation with that key, nil for none."
      get? true
      argument :api_definition_id, :uuid, allow_nil?: false
      argument :operation, :string, allow_nil?: false
      argument :key, :string, allow_nil?: false

      filter expr(
               api_definition_id == ^arg(:api_definition_id) and
                 operation == ^arg(:operation) and key == ^arg(:key)
             )
    end

    create :create do
      primary? true
      accept [:tenant_id, :api_definition_id, :operation, :key, :source, :body, :labels]
      change {YamlSource.Change, value: :body, max_bytes: @max_source_bytes}
      validate {ApiExamples.Validate, []}, before_action?: true
      change ApiExamples.LandLast
      change after_transaction(&__MODULE__.saved/3)
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:key, :source, :body, :labels]

      argument :expected_updated_at, :utc_datetime_usec do
        allow_nil? true

        description "The example's updated_at as you last read it; the update is refused if " <>
                      "the example was saved since."
      end

      change {YamlSource.Change, value: :body, max_bytes: @max_source_bytes}
      validate {ApiExamples.Validate, []}, before_action?: true
      # A rename takes the next revision too: a release that pinned the
      # one before reads the example back under the key it had.
      change {LockedSave, versioned: [:body, :source, :key], noun: "example"}
      change after_transaction(&__MODULE__.saved/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false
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

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [{Alternera.Pipelines.ApiDefinition, :api_definition_id}]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :operation, :string do
      allow_nil? false
      public? true
      constraints max_length: 2100

      description "The operation it is an example of: the method in capitals, a space and the " <>
                    "path as the document writes it (GET /orders/{id})."
    end

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 200

      description "The name the operation's named examples share for this scenario " <>
                    "(premium-customer); unique per operation."
    end

    attribute :labels, :map do
      allow_nil? false
      default %{}
      public? true
      description "Key-value labels for organizing examples (text keys and values)"
    end

    attribute :source, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false

      description "The example as YAML, as written (comments and key order kept), at most " <>
                    "#{@max_source_bytes} bytes; JSON given here is kept as YAML."
    end

    attribute :body, :map do
      allow_nil? false
      public? true

      description "The example read from source: summary, description, request (path, query, " <>
                    "headers, cookies, body) and responses, at most #{@max_body_bytes} bytes " <>
                    "as JSON."
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true

      description "Counts the saves that changed the text, a comment included, or the key, " <>
                    "from 1."
    end

    attribute :position, :integer do
      allow_nil? false
      default 0
      public? true

      description "Where the example stands among its operation's, from 0: the order they " <>
                    "are listed and written out in (the key breaks a tie). A new example " <>
                    "lands last; ApiExamples.move/3 changes it."
    end

    timestamps()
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
  end

  identities do
    # The refusal is the save check's (`ApiExamples.Validate`), which
    # leaves a create's key to this.
    identity :unique_scenario, [:tenant_id, :api_definition_id, :operation, :key] do
      field_names [:key]
      message @key_taken_message
    end
  end

  @doc false
  def saved(_changeset, {:ok, record}, _context) do
    ApiDefinitions.saved(record.tenant_id)
    ApiDefinitions.changed(record.tenant_id, record.api_definition_id, :changed)
    {:ok, record}
  end

  def saved(_changeset, result, _context), do: result
end
