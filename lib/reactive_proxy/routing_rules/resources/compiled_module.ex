defmodule ReactiveProxy.RoutingRules.CompiledModule do
  @moduledoc """
  Stores compiled bytecode modules for routing rules.

  Each compiled module contains:
  - BEAM bytecode for fast execution
  - Optional source code for debugging
  - Version number for tracking and rollback
  - Metadata for compilation details
  """

  use Ash.Resource,
    domain: ReactiveProxy.RoutingRules,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "compiled_rule_modules"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "compiled_module"

    routes do
      base "/tenants/:tenant_id/compiled-modules"
      get :read
      index :api_read
      delete :destroy
    end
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

    # Cleanup old versions, keeping only the latest N versions
    action :cleanup_old_versions do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :keep_count, :integer, default: 10

      run fn input, _context ->
        tenant_id = input.arguments.tenant_id
        keep_count = input.arguments.keep_count

        case __MODULE__.by_tenant(tenant_id, actor: ReactiveProxy.SystemActor.new()) do
          {:ok, modules} ->
            modules_to_delete = modules |> Enum.drop(keep_count)

            results =
              Enum.map(modules_to_delete, fn module ->
                __MODULE__.destroy(module, actor: ReactiveProxy.SystemActor.new())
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

        case __MODULE__.by_tenant_and_version(tenant_id, version,
               actor: ReactiveProxy.SystemActor.new()
             ) do
          {:ok, [module]} ->
            try do
              # Validate module name format before atom conversion
              # Expected format: ReactiveProxy.CompiledRules.Tenant<uuid>_v<version>
              with :ok <- validate_module_name_format(module.module_name, tenant_id, version),
                   module_name <- String.to_atom(module.module_name) do
                :code.load_binary(module_name, "", module.beam_bytecode)

                {:ok,
                 %{
                   module_name: module_name,
                   version: module.version,
                   loaded_at: DateTime.utc_now()
                 }}
              end
            rescue
              error ->
                {:error, "Failed to load module: #{inspect(error)}"}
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
    # System actor bypass for internal operations (proxy engine, compilation)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Users can only access modules for their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # Only tenant admins can create/delete compiled modules
    policy action_type([:create, :destroy]) do
      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
                   )
    end

    # Only tenant admins can manage modules
    policy action([:cleanup_old_versions, :load_module]) do
      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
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
      description "Compilation metadata (rules count, compile time, etc.)"
    end

    create_timestamp :inserted_at
    # No updated_at since modules are immutable once created
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :compilation_status, ReactiveProxy.RoutingRules.CompilationStatus do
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

  # Validates that a module name matches the expected format before atom conversion
  # This prevents atom table exhaustion from malicious database entries
  @spec validate_module_name_format(String.t(), Ecto.UUID.t(), integer()) ::
          :ok | {:error, String.t()}
  defp validate_module_name_format(module_name, tenant_id, version) do
    # Normalize tenant_id to string without dashes
    tenant_id_string =
      case tenant_id do
        <<_::binary-16>> -> Ecto.UUID.load!(tenant_id)
        str when is_binary(str) -> str
      end

    clean_tenant_id = String.replace(tenant_id_string, "-", "")
    expected_name = "Elixir.ReactiveProxy.CompiledRules.Tenant#{clean_tenant_id}_v#{version}"

    if module_name == expected_name do
      :ok
    else
      {:error, "Invalid module name format. Expected: #{expected_name}, got: #{module_name}"}
    end
  end
end
