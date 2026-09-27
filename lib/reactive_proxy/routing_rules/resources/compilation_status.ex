defmodule ReactiveProxy.RoutingRules.CompilationStatus do
  @moduledoc """
  Tracks the compilation status of routing rules for each tenant.

  Each tenant has one compilation status record that tracks:
  - Current compilation state (idle, compiling, compiled, failed)
  - Last successful compilation time and duration
  - Error messages from failed compilations
  - Rules hash for change detection
  - Module version number for compiled modules
  - Active version selection for runtime use
  - Available versions for UI display
  """

  alias ReactiveProxy.RoutingRules.RuleEvaluator

  use Ash.Resource,
    domain: ReactiveProxy.RoutingRules,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "rule_compilation_status"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "compilation_status"

    routes do
      base "/tenants/:tenant_id/compilation-status"
      index :api_read
      patch :update
    end
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :status,
        :rules_hash,
        :module_version,
        :error_message,
        :compiled_at,
        :compilation_time_us,
        :active_version,
        :available_versions
      ]

      change fn changeset, context ->
        # Use Map.get for safe access since SystemActor doesn't have current_tenant_id
        case context.actor && Map.get(context.actor, :current_tenant_id) do
          nil -> changeset
          tenant_id -> Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
        end
      end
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
        :compiled_at,
        :compilation_time_us,
        :error_message,
        :rules_hash,
        :module_version,
        :active_version,
        :available_versions
      ]

      require_atomic? false

      # This action accepts :active_version, so writing it here switches the
      # tenant's evaluation mode just as :set_active_version does — and the
      # UI's Activate button takes THIS path. Without the refresh the proxy
      # keeps serving the previously cached mode for up to the eval mode
      # cache TTL (5 minutes), so activation appears not to take effect.
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 RuleEvaluator.refresh_eval_mode_cache(record.tenant_id)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    update :set_status do
      accept [:status, :error_message]
      require_atomic? false

      validate one_of(:status, ["idle", "compiling", "compiled", "failed"])
    end

    update :record_compilation do
      accept [
        :status,
        :compiled_at,
        :compilation_time_us,
        :rules_hash,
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

      validate one_of(:status, ["compiled"])
    end

    update :record_failure do
      accept [:error_message]
      require_atomic? false

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.change_attribute(:status, "failed")
      end
    end

    update :set_active_version do
      accept [:active_version]
      require_atomic? false

      validate fn changeset, _context ->
        active_version = Ash.Changeset.get_attribute(changeset, :active_version)
        available_versions = Ash.Changeset.get_attribute(changeset, :available_versions) || []

        # Allow nil (for interpreted mode) or a version that exists in available_versions
        if active_version && active_version not in available_versions do
          {:error, "Active version must be one of the available versions"}
        else
          :ok
        end
      end

      # Refresh the eval mode cache when active_version changes. Must run
      # after_transaction: inside it, a concurrent reader can repopulate the
      # cache from the pre-commit row and pin the stale mode for a full TTL.
      change after_transaction(fn
               _changeset, {:ok, record}, _context ->
                 RuleEvaluator.refresh_eval_mode_cache(record.tenant_id)
                 {:ok, record}

               _changeset, {:error, error}, _context ->
                 {:error, error}
             end)
    end

    # Action for starting compilation process
    action :compile do
      argument :force, :boolean, default: false

      run fn input, context ->
        tenant_id = context.actor.current_tenant_id

        case __MODULE__.by_tenant(tenant_id, actor: ReactiveProxy.SystemActor.new()) do
          {:ok, [status]} ->
            if status.status == "compiling" && !input.arguments.force do
              {:error, "Compilation already in progress"}
            else
              # Set status to compiling
              case __MODULE__.set_status(status, %{status: "compiling"},
                     actor: ReactiveProxy.SystemActor.new()
                   ) do
                {:ok, updated_status} ->
                  # Trigger async compilation process here
                  # This would typically be handled by a GenServer or background job
                  {:ok, updated_status}

                error ->
                  error
              end
            end

          {:ok, []} ->
            {:error, "No compilation status found for tenant"}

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

    # Users can only access compilation status for their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # Only tenant admins can manage compilation
    policy action_type([:create, :update]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
                   )
    end

    # Only tenant admins can trigger compilation
    policy action(:compile) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(tenant.memberships, user_id == ^actor(:id) and role == :tenant_admin)
                   )
    end
  end

  validations do
    validate one_of(:status, ["idle", "compiling", "compiled", "failed"])
    validate numericality(:compilation_time_us, greater_than_or_equal_to: 0)
    validate numericality(:module_version, greater_than_or_equal_to: 0)
    validate string_length(:rules_hash, max: 255)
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

    attribute :rules_hash, :string do
      public? true
      description "Hash of the rules that were compiled to detect changes"
    end

    attribute :module_version, :integer do
      allow_nil? false
      default 0
      public? true
      description "Version number of the compiled module"
    end

    attribute :active_version, :integer do
      public? true
      description "Currently active version for runtime use (null means use interpreted rules)"
    end

    attribute :available_versions, {:array, :integer} do
      default []
      public? true
      description "List of available compiled versions"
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

    calculate :compilation_age_hours,
              :integer,
              expr(fragment("EXTRACT(EPOCH FROM (? - ?))/3600", now(), compiled_at))
  end

  identities do
    identity :unique_tenant, [:tenant_id]
  end
end
