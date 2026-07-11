defmodule ReactiveProxy.Testing.CompiledTestModule do
  @moduledoc """
  Stores compiled bytecode modules for tests (mocks and spies).

  Each compiled module contains:
  - BEAM bytecode for fast execution
  - Optional source code for debugging
  - Version number for tracking and rollback
  - Metadata for compilation details (test count, mock/spy counts, etc.)
  """

  use Ash.Resource,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "compiled_test_modules"
    repo ReactiveProxy.Repo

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
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :by_tenant, args: [:tenant_id]
    define :by_tenant_and_version, args: [:tenant_id, :version]
    define :by_tenant_version_and_type, args: [:tenant_id, :version, :test_type]
    define :latest_by_tenant, args: [:tenant_id]
    define :latest_by_tenant_and_type, args: [:tenant_id, :test_type]
    define :versions_by_tenant, args: [:tenant_id]
    define :versions_by_tenant_and_type, args: [:tenant_id, :test_type]
    define :destroy
    define :cleanup_old_versions, args: [:tenant_id, :keep_count]
    define :cleanup_old_versions_by_type, args: [:tenant_id, :test_type, :keep_count]
    define :load_module, args: [:tenant_id, :version]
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

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc])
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

    read :latest_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [version: :desc], limit: 1)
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

    # Cleanup old versions, keeping only the latest N versions
    action :cleanup_old_versions do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :keep_count, :integer, default: 3

      run fn input, _context ->
        tenant_id = input.arguments.tenant_id
        keep_count = input.arguments.keep_count

        case __MODULE__
             |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id})
             |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
          {:ok, modules} ->
            modules_to_delete = modules |> Enum.drop(keep_count)

            results =
              Enum.map(modules_to_delete, fn module ->
                module
                |> Ash.Changeset.for_destroy(:destroy)
                |> Ash.destroy(actor: ReactiveProxy.SystemActor.new())
              end)

            errors = Enum.filter(results, &match?({:error, _}, &1))

            if Enum.empty?(errors) do
              {:ok, %{deleted_count: length(modules_to_delete)}}
            else
              {:error, "Failed to delete some modules: #{inspect(errors)}"}
            end

          error ->
            error
        end
      end
    end

    # Cleanup old versions by type, keeping only the latest N versions per type
    action :cleanup_old_versions_by_type do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :test_type, :atom, allow_nil?: false
      argument :keep_count, :integer, default: 3

      run fn input, _context ->
        tenant_id = input.arguments.tenant_id
        test_type = input.arguments.test_type
        keep_count = input.arguments.keep_count

        case __MODULE__
             |> Ash.Query.for_read(:versions_by_tenant_and_type, %{
               tenant_id: tenant_id,
               test_type: test_type
             })
             |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
          {:ok, modules} ->
            modules_to_delete = modules |> Enum.drop(keep_count)

            results =
              Enum.map(modules_to_delete, fn module ->
                module
                |> Ash.Changeset.for_destroy(:destroy)
                |> Ash.destroy(actor: ReactiveProxy.SystemActor.new())
              end)

            errors = Enum.filter(results, &match?({:error, _}, &1))

            if Enum.empty?(errors) do
              {:ok, %{deleted_count: length(modules_to_delete)}}
            else
              {:error, "Failed to delete some modules: #{inspect(errors)}"}
            end

          error ->
            error
        end
      end
    end

    # Load and execute a compiled module
    action :load_module do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :version, :integer, allow_nil?: false

      run fn input, _context ->
        tenant_id = input.arguments.tenant_id
        version = input.arguments.version

        case __MODULE__
             |> Ash.Query.for_read(:by_tenant_and_version, %{
               tenant_id: tenant_id,
               version: version
             })
             |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
          {:ok, [module]} ->
            # Validate module name format before converting to atom
            with :ok <-
                   validate_test_module_name_format(
                     module.module_name,
                     tenant_id,
                     version
                   ) do
              try do
                # Load the BEAM bytecode into the VM
                module_name = String.to_atom(module.module_name)

                :code.load_binary(
                  module_name,
                  ~c"#{module.module_name}.beam",
                  module.beam_bytecode
                )

                {:ok,
                 %{
                   module_name: module_name,
                   version: module.version,
                   loaded_at: DateTime.utc_now()
                 }}
              rescue
                error ->
                  {:error, "Failed to load module: #{inspect(error)}"}
              end
            end

          {:ok, []} ->
            {:error, "Module not found for tenant #{tenant_id} version #{version}"}

          error ->
            error
        end
      end
    end
  end

  policies do
    # System actor bypass for internal operations (test compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users can only access modules for their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # Tenant admins and test admins can create/delete compiled modules
    policy action_type([:create, :destroy]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    # Tenant admins and test admins can manage modules
    policy action([:cleanup_old_versions, :cleanup_old_versions_by_type, :load_module]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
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
      public? true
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
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :compilation_status, ReactiveProxy.Testing.TestCompilationStatus do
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

  # Validates module name format before converting to atom.
  # This prevents atom table exhaustion from malicious database entries.
  @spec validate_test_module_name_format(String.t(), Ecto.UUID.t(), integer()) ::
          :ok | {:error, String.t()}
  defp validate_test_module_name_format(module_name, tenant_id, version) do
    # Normalize tenant_id to string without dashes
    tenant_id_string =
      case tenant_id do
        <<_::binary-16>> -> Ecto.UUID.load!(tenant_id)
        str when is_binary(str) -> str
      end

    clean_tenant_id = String.replace(tenant_id_string, "-", "")
    expected_name = "Elixir.ReactiveProxy.CompiledTests.Tenant#{clean_tenant_id}_v#{version}"

    if module_name == expected_name do
      :ok
    else
      {:error, "Invalid test module name format. Expected: #{expected_name}, got: #{module_name}"}
    end
  end
end
