defmodule Alternera.Testing.CompiledTestModule do
  @moduledoc """
  Stores compiled bytecode modules for tests (mocks and spies).

  Each compiled module contains:
  - BEAM bytecode for fast execution
  - Optional source code for debugging
  - Version number for tracking and rollback
  - Metadata for compilation details (test count, mock/spy counts, etc.)
  """

  use Ash.Resource,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "compiled_test_modules"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "compiled_test_module"

    routes do
      base "/tenants/:tenant_id/tests/compiled-modules"
      get :read
      index :api_read
      delete :destroy
    end
  end

  code_interface do
    domain Alternera.Testing
    define :by_tenant_version_and_type, args: [:tenant_id, :version, :test_type]
    define :latest_by_tenant_and_type, args: [:tenant_id, :test_type]
    define :versions_by_tenant_and_type, args: [:tenant_id, :test_type]
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :module_name,
        :version,
        :test_type,
        :beam_bytecode,
        :source_code,
        :metadata
      ]

      # Validate bytecode is not empty
      validate fn changeset, _context ->
        bytecode = Ash.Changeset.get_attribute(changeset, :beam_bytecode)

        if bytecode && byte_size(bytecode) > 0 do
          :ok
        else
          {:error, field: :beam_bytecode, message: "cannot be empty"}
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

    read :by_tenant_version_and_type do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :version, :integer, allow_nil?: false
      argument :test_type, :atom, allow_nil?: false

      filter expr(
               tenant_id == ^arg(:tenant_id) and version == ^arg(:version) and
                 test_type == ^arg(:test_type)
             )
    end

    read :latest_by_tenant_and_type do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :test_type, :atom, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and test_type == ^arg(:test_type))
      prepare build(sort: [version: :desc], limit: 1)
    end

    read :versions_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc])
    end

    read :versions_by_tenant_and_type do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :test_type, :atom, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and test_type == ^arg(:test_type))
      prepare build(sort: [version: :desc])
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end
  end

  policies do
    # System actor bypass for internal operations (test compilation)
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
    # 1MB limit for source code
    validate string_length(:source_code, max: 1_000_000)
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

    attribute :test_type, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:mock, :spy]
      description "Type of tests in this module: :mock or :spy"
    end

    attribute :beam_bytecode, :binary do
      allow_nil? false
      # Sensitive data, not exposed in JSON API
      public? false
      description "Compiled BEAM bytecode"
    end

    attribute :source_code, :string do
      # Not public: it holds every mock's response headers and body as
      # literals, and the Tests page shows it to an unmasked reader only.
      public? false
      description "Optional source code for debugging"
    end

    attribute :metadata, :map do
      default %{}
      public? true

      description """
      Compilation metadata including:
      - test_count: Total number of compiled tests
      - mock_count: Number of mock tests
      - spy_count: Number of spy tests
      - compile_time_ms: Time taken to compile
      - elixir_version: Elixir version used for compilation
      - patterns: List of optimized patterns
      """
    end

    create_timestamp :inserted_at
    # No updated_at since modules are immutable once created
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :compilation_status, Alternera.Testing.TestCompilationStatus do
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
    identity :unique_tenant_version_type, [:tenant_id, :version, :test_type]
  end
end
