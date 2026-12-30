defmodule Alternera.Pipelines.CompiledModule do
  @moduledoc """
  Stores compiled bytecode modules for pipelines.

  Each compiled module contains:
  - BEAM bytecode for fast execution
  - Optional source code for debugging
  - Version number for tracking and rollback
  - Metadata for compilation details
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  # Characters, as `string_length` counts them.
  @max_source_length 1_000_000

  @doc """
  The longest `source_code` a row accepts. `Storage.store_bytecode/6` stores
  a longer source as nil rather than fail the compile over it.
  """
  def max_source_length, do: @max_source_length

  postgres do
    table "compiled_pipeline_modules"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "compiled_pipeline_module"

    routes do
      base "/tenants/:tenant_id/compiled-pipeline-modules"
      get :read
      index :api_read
      delete :destroy
    end
  end

  # On the resource rather than the domain: the domain lists its resources
  # at compile time, so a call to the domain from code those resources reach
  # put `Alternera.Pipelines` in a compile-time dependency cycle.
  code_interface do
    define :create_compiled_module, action: :create
    define :get_module_by_version, action: :by_tenant_and_version, args: [:tenant_id, :version]
    define :get_latest_module, action: :latest_by_tenant, args: [:tenant_id]
    define :delete_compiled_module, action: :destroy
  end

  actions do
    defaults []

    create :create do
      primary? true
      accept [:tenant_id, :module_name, :version, :beam_bytecode, :source_code, :metadata]

      change fn changeset, context ->
        # Use Map.get for safe access since SystemActor doesn't have current_tenant_id
        case context.actor && Map.get(context.actor, :current_tenant_id) do
          nil -> changeset
          tenant_id -> Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
        end
      end

      # Validate bytecode is not empty
      validate fn changeset, _context ->
        bytecode = Ash.Changeset.get_attribute(changeset, :beam_bytecode)

        if bytecode && byte_size(bytecode) > 0 do
          :ok
        else
          {:error, "BEAM bytecode cannot be empty"}
        end
      end
    end

    read :read do
      primary? true
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant_and_version do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :version, :integer, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and version == ^arg(:version))
    end

    read :latest_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc], limit: 1)
    end

    read :versions_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc])
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end
  end

  policies do
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users can only access modules for their tenants
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # `beam_bytecode` is loaded and run by the node, so whoever can create a
    # row can run code on it. Creation is system-only (the bypass above); no
    # tenant role is admitted, whatever its rank.
    policy action_type(:create) do
      forbid_if always()
    end

    # Tenant admins and developers can delete compiled modules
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

  validations do
    # Note: present() not needed - attributes have allow_nil? false
    validate string_length(:module_name, min: 1, max: 255)
    validate numericality(:version, greater_than: 0)
    validate string_length(:source_code, max: @max_source_length)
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

    attribute :module_name, :string do
      allow_nil? false
      public? true
      description "Name of the compiled Elixir module"
    end

    attribute :version, :integer do
      allow_nil? false
      public? true
      description "Version number of this compiled module"
    end

    attribute :beam_bytecode, :binary do
      allow_nil? false
      # Sensitive data, not exposed in JSON API
      public? false
      description "Compiled BEAM bytecode"
    end

    attribute :source_code, :string do
      # Not public: it holds the steps' settings as literals. The Pipelines
      # page gives it to who may compile.
      public? false
      description "Optional source code for debugging"
    end

    attribute :metadata, :map do
      default %{}
      public? true
      description "Compilation metadata (pipelines count, compile time, etc.)"
    end

    create_timestamp :inserted_at
    # No updated_at since modules are immutable once created
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :compilation_status, Alternera.Pipelines.CompilationStatus do
      source_attribute :tenant_id
      destination_attribute :tenant_id
    end
  end

  calculations do
    calculate :bytecode_size, :integer, expr(fragment("LENGTH(?)", beam_bytecode))

    calculate :source_code_lines,
              :integer,
              expr(
                fragment(
                  "CASE WHEN ? IS NULL THEN 0 ELSE ARRAY_LENGTH(STRING_TO_ARRAY(?, E'\\n'), 1) END",
                  source_code,
                  source_code
                )
              )

    calculate :age_hours,
              :integer,
              expr(fragment("EXTRACT(EPOCH FROM (? - ?))/3600", now(), inserted_at))
  end

  identities do
    identity :unique_tenant_version, [:tenant_id, :version]
  end
end
