defmodule AlterneraProxy.Testing.TestCompilationStatus do
  @moduledoc """
  Tracks the compilation status of tests (mocks and spies) for each tenant.

  Each tenant has one compilation status record that tracks:
  - Current compilation state (idle, compiling, compiled, failed)
  - Whether compiled tests are enabled (master toggle)
  - Last successful compilation time and duration
  - Error messages from failed compilations
  - Tests hash for change detection
  - Module version number for compiled modules
  - Active version selection for runtime use
  - Available versions for UI display
  """

  use Ash.Resource,
    domain: AlterneraProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "test_compilation_status"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "test_compilation_status"

    routes do
      base "/tenants/:tenant_id/tests/compilation-status"
      index :api_read
      patch :update
    end
  end

  code_interface do
    domain AlterneraProxy.Testing
    define :by_tenant, args: [:tenant_id]
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :status,
        :compiled_enabled,
        :tests_hash,
        :module_version,
        :error_message,
        :compiled_at,
        :compilation_time_us,
        :active_version,
        :available_versions,
        :active_versions,
        :available_versions_by_type,
        :semantics_version
      ]
    end

    read :read do
      primary? true
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
    end

    update :update do
      primary? true

      accept [
        :status,
        :compiled_enabled,
        :compiled_at,
        :compilation_time_us,
        :error_message,
        :tests_hash,
        :module_version,
        :active_version,
        :available_versions,
        :active_versions,
        :available_versions_by_type,
        :semantics_version
      ]

      require_atomic? false
    end

    update :set_compiled_enabled do
      argument :compiled_enabled, :boolean, allow_nil?: false
      require_atomic? false

      change fn changeset, _context ->
        compiled_enabled = Ash.Changeset.get_argument(changeset, :compiled_enabled)
        Ash.Changeset.change_attribute(changeset, :compiled_enabled, compiled_enabled)
      end
    end
  end

  policies do
    # System actor bypass for internal operations (test compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users can only access compilation status for their tenants
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Tenant admins and test admins can manage compilation
    policy action_type([:create, :update]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole,
                 roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end
  end

  validations do
    validate one_of(:status, ["idle", "compiling", "compiled", "failed"])
    validate numericality(:compilation_time_us, greater_than_or_equal_to: 0)
    validate numericality(:module_version, greater_than_or_equal_to: 0)
    validate string_length(:tests_hash, max: 255)
    validate string_length(:error_message, max: 5000)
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

    attribute :status, :string do
      allow_nil? false
      default "idle"
      public? true
      description "Current compilation status: idle, compiling, compiled, failed"
    end

    attribute :compiled_enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Master toggle to enable/disable compiled test execution"
    end

    attribute :compiled_at, :utc_datetime do
      public? true
      description "When the last successful compilation completed"
    end

    attribute :compilation_time_us, :integer do
      public? true
      description "How long the last compilation took in microseconds"
    end

    attribute :error_message, :string do
      public? true
      description "Error message from the last failed compilation"
    end

    attribute :tests_hash, :string do
      public? true
      description "Hash of the tests that were compiled to detect changes"
    end

    attribute :module_version, :integer do
      allow_nil? false
      default 0
      public? true
      description "Version number of the compiled module"
    end

    attribute :active_version, :integer do
      public? true
      description "DEPRECATED: Use active_versions map instead. Kept for backwards compatibility."
    end

    attribute :available_versions, {:array, :integer} do
      default []
      public? true

      description "DEPRECATED: Use available_versions_by_type map instead. Kept for backwards compatibility."
    end

    attribute :active_versions, :map do
      default %{}
      public? true
      description "Active versions by test type: %{mock: 1, spy: 2}"
    end

    attribute :available_versions_by_type, :map do
      default %{}
      public? true
      description "Available versions by test type: %{mock: [1, 2, 3], spy: [1, 2]}"
    end

    attribute :semantics_version, :integer do
      public? true

      description "Matching semantics version (AlterneraProxy.Matching.semantics_version/0) of the last successful compilation; null before the stamp existed"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      attribute_writable? false
    end
  end

  calculations do
    calculate :is_compiling, :boolean, expr(status == "compiling")
    calculate :has_compiled_version, :boolean, expr(not is_nil(active_version))

    # An active mock or spy version compiled under other matching semantics is
    # refused by TestsRuntime and matched interpreted until a recompile.
    calculate :needs_recompile?,
              :boolean,
              {AlterneraProxy.Pipelines.Calculations.NeedsRecompile, active: :active_versions} do
      public? true
      description "An active version exists but was compiled under other matching semantics"
    end

    calculate :using_compiled,
              :boolean,
              expr(compiled_enabled == true and not is_nil(active_version))

    calculate :compilation_age_hours,
              :integer,
              expr(fragment("EXTRACT(EPOCH FROM (? - ?))/3600", now(), compiled_at))
  end

  identities do
    identity :unique_tenant, [:tenant_id]
  end
end
