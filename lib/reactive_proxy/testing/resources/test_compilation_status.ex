defmodule ReactiveProxy.Testing.TestCompilationStatus do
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
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "test_compilation_status"
    repo ReactiveProxy.Repo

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
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :by_tenant, args: [:tenant_id]
    define :update
    define :set_status, args: [:status, :error_message]
    define :record_compilation
    define :record_failure, args: [:error_message]
    define :set_active_version, args: [:active_version]
    define :set_compiled_enabled, args: [:compiled_enabled]
    define :get_or_create_for_tenant, args: [:tenant_id]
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
        :available_versions_by_type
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
        :available_versions_by_type
      ]

      require_atomic? false
    end

    update :set_status do
      accept [:status, :error_message]
      require_atomic? false

      validate one_of(:status, ["idle", "compiling", "compiled", "failed"])
    end

    update :record_compilation do
      accept [
        :compiled_at,
        :compilation_time_us,
        :tests_hash,
        :module_version,
        :available_versions
      ]

      require_atomic? false

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.change_attribute(:status, "compiled")
        |> Ash.Changeset.change_attribute(:compiled_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(:error_message, nil)
      end
    end

    update :record_failure do
      argument :error_message, :string, allow_nil?: false
      require_atomic? false

      change fn changeset, _context ->
        error_message = Ash.Changeset.get_argument(changeset, :error_message)

        changeset
        |> Ash.Changeset.change_attribute(:status, "failed")
        |> Ash.Changeset.change_attribute(:error_message, error_message)
        |> Ash.Changeset.change_attribute(:compiled_at, nil)
        |> Ash.Changeset.change_attribute(:compilation_time_us, nil)
      end
    end

    update :set_active_version do
      argument :active_version, :integer, allow_nil?: true
      require_atomic? false

      change fn changeset, _context ->
        active_version = Ash.Changeset.get_argument(changeset, :active_version)
        Ash.Changeset.change_attribute(changeset, :active_version, active_version)
      end

      validate fn changeset, _context ->
        active_version = Ash.Changeset.get_argument(changeset, :active_version)
        available_versions = Ash.Changeset.get_attribute(changeset, :available_versions) || []

        # Allow nil (for interpreted mode) or a version that exists in available_versions
        if active_version && active_version not in available_versions do
          {:error, field: :active_version, message: "must be one of the available versions"}
        else
          :ok
        end
      end
    end

    update :set_compiled_enabled do
      argument :compiled_enabled, :boolean, allow_nil?: false
      require_atomic? false

      change fn changeset, _context ->
        compiled_enabled = Ash.Changeset.get_argument(changeset, :compiled_enabled)
        Ash.Changeset.change_attribute(changeset, :compiled_enabled, compiled_enabled)
      end
    end

    # Get or create compilation status for a tenant
    action :get_or_create_for_tenant do
      argument :tenant_id, :uuid, allow_nil?: false

      run fn input, _context ->
        tenant_id = input.arguments.tenant_id

        case __MODULE__
             |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
             |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
          {:ok, [status]} ->
            {:ok, status}

          {:ok, []} ->
            # Create new status record
            __MODULE__
            |> Ash.Changeset.for_create(:create, %{tenant_id: tenant_id})
            |> Ash.create(actor: ReactiveProxy.SystemActor.new())

          {:error, error} ->
            {:error, error}
        end
      end
    end

    # Action for starting compilation process
    action :compile do
      argument :force, :boolean, default: false

      run fn input, context ->
        tenant_id =
          if context.actor && context.actor.current_tenant_id do
            context.actor.current_tenant_id
          else
            nil
          end

        if is_nil(tenant_id) do
          {:error, "No tenant context available"}
        else
          case __MODULE__
               |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
               |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
            {:ok, [status]} ->
              if status.status == "compiling" && !input.arguments.force do
                {:error, "Compilation already in progress"}
              else
                # Set status to compiling
                status
                |> Ash.Changeset.for_update(:set_status, %{
                  status: "compiling",
                  error_message: nil
                })
                |> Ash.update(actor: ReactiveProxy.SystemActor.new())
              end

            {:ok, []} ->
              {:error, "No compilation status found for tenant"}

            error ->
              error
          end
        end
      end
    end
  end

  policies do
    # System actor bypass for internal operations (test compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Tenant actors: read access for any role (API key auth)
    bypass [
      actor_attribute_equals(:__struct__, ReactiveProxy.Accounts.Tenant),
      action_type(:read)
    ] do
      authorize_if expr(tenant_id == ^actor(:id))
    end

    # Users can only access compilation status for their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # Tenant admins and test admins can manage compilation
    policy action_type([:create, :update]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    # Tenant admins and test admins can trigger compilation
    policy action(:compile) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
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
  # Enforced by test/reactive_proxy/multitenancy_invariant_test.exs.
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

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end
  end

  calculations do
    calculate :is_compiling, :boolean, expr(status == "compiling")
    calculate :has_compiled_version, :boolean, expr(not is_nil(active_version))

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
