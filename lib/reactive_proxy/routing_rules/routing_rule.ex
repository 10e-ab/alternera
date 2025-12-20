defmodule ReactiveProxy.RoutingRules.RoutingRule do
  @moduledoc """
  A routing rule defines how incoming requests should be processed and transformed.

  Routing rules are tenant-scoped and can have conditions that determine when they apply,
  as well as transformations that modify requests and responses.
  """

  use Ash.Resource,
    domain: ReactiveProxy.RoutingRules,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    primary_read_warning?: false

  alias ReactiveProxy.RoutingRules.{Condition, Transformation}

  postgres do
    table "routing_rules"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
    end
  end

  json_api do
    type "routing_rule"

    routes do
      base "/tenants/:tenant_id/routing-rules"
      get :read
      post :create
      patch :update
      delete :destroy
      index :by_tenant
    end
  end

  actions do
    defaults []

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata
      ]

      # Extract and set tenant from route params for API requests
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      change fn changeset, context ->
        # Use Map.get to safely access current_tenant_id (handles both User actors and Tenant actors)
        current_tenant_id = context.actor && Map.get(context.actor, :current_tenant_id)

        if current_tenant_id do
          Ash.Changeset.change_attribute(changeset, :tenant_id, current_tenant_id)
        else
          changeset
        end
      end

      # Clear routing rule cache after creation
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}

      # TODO: Re-enable custom validations after fixing atomic compatibility
      # change {__MODULE__.ValidateConditions, []}
      # change {__MODULE__.ValidateTransformations, []}
    end

    update :update_internal do
      accept [
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata
      ]

      # Disable atomic updates to avoid issues with JSONB fields
      require_atomic? false

      # Clear routing rule cache after update
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}

      # TODO: Re-enable custom validations after fixing atomic compatibility
      # change {__MODULE__.ValidateConditions, []}
      # change {__MODULE__.ValidateTransformations, []}
    end

    destroy :destroy_internal do
      require_atomic? false
      # Clear routing rule cache after deletion
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, name: :asc])
      # Extract and set tenant from route params for API requests
      prepare ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute
    end

    read :enabled_by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id) and enabled == true)
      prepare build(sort: [priority: :asc, name: :asc])
    end

    read :by_host_pattern do
      argument :tenant_id, :uuid, allow_nil?: false
      argument :host, :string, allow_nil?: false

      filter expr(
               tenant_id == ^arg(:tenant_id) and
                 enabled == true and
                 fragment("? ~ ?", ^arg(:host), host_pattern)
             )

      prepare build(sort: [priority: :asc])
    end

    read :read do
      primary? true
      # Extract and set tenant from route params for API requests
      prepare ReactiveProxy.RoutingRules.Preparations.SetTenantFromRoute
    end

    update :update do
      primary? true

      accept [
        :name,
        :description,
        :host_pattern,
        :priority,
        :enabled,
        :continue,
        :conditions,
        :request_transformations,
        :response_transformations,
        :metadata
      ]

      require_atomic? false

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Clear routing rule cache after update
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      # Extract and set tenant from route params for API requests
      # Note: For AshJsonApi routes, tenant is set in AshJsonApiRouter before reaching here
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Clear routing rule cache after deletion
      change {ReactiveProxy.RoutingRules.Changes.ClearCacheAfterChange, []}
    end
  end

  policies do
    # Bypass for system operations
    bypass actor_attribute_equals(:admin, true) do
      authorize_if always()
    end

    # Users can only access rules in their tenants
    policy action_type(:read) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end

    # For create, we can't check the relationship yet, but we can check if the tenant_id matches
    policy action_type(:create) do
      authorize_if actor_present()
      authorize_if expr(tenant_id == ^actor(:current_tenant_id))
    end

    # For update and destroy, check the relationship
    policy action_type([:update, :destroy]) do
      authorize_if relates_to_actor_via([:tenant, :memberships, :user])
    end
  end

  validations do
    validate present([:name, :host_pattern])
    validate string_length(:name, min: 1, max: 255)
    validate string_length(:description, max: 1000)
    validate string_length(:host_pattern, min: 1, max: 255)
    validate numericality(:priority, greater_than: 0, less_than_or_equal_to: 1000)
  end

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

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :description, :string do
      public? true
    end

    attribute :host_pattern, :string do
      allow_nil? false
      public? true
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :continue, :boolean do
      allow_nil? false
      default false
      public? true
    end

    # JSONB fields for conditions and transformations
    attribute :conditions, {:array, :map} do
      default []
      public? true
    end

    attribute :request_transformations, {:array, :map} do
      default []
      public? true
    end

    attribute :response_transformations, {:array, :map} do
      default []
      public? true
    end

    # Metadata
    attribute :metadata, :map do
      default %{}
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      attribute_writable? false
    end

    has_many :rule_executions, ReactiveProxy.RoutingRules.RuleExecution
  end

  calculations do
    calculate :conditions_count, :integer, expr(length(conditions))
    calculate :request_transformations_count, :integer, expr(length(request_transformations))
    calculate :response_transformations_count, :integer, expr(length(response_transformations))
  end

  identities do
    identity :unique_name_per_tenant, [:tenant_id, :name]
  end

  # Custom changes for validation
  defmodule ValidateConditions do
    @moduledoc false
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      conditions = Ash.Changeset.get_attribute(changeset, :conditions) || []

      case validate_conditions_format(conditions) do
        :ok ->
          changeset

        {:error, message} ->
          Ash.Changeset.add_error(changeset, field: :conditions, message: message)
      end
    end

    defp validate_conditions_format(conditions) when is_list(conditions) do
      Enum.reduce_while(conditions, :ok, fn condition, _acc ->
        case Condition.changeset(%Condition{}, condition) do
          %{valid?: true} ->
            {:cont, :ok}

          changeset ->
            {:halt, {:error, "Invalid condition: #{format_changeset_errors(changeset)}"}}
        end
      end)
    end

    defp validate_conditions_format(_), do: {:error, "conditions must be a list"}

    defp format_changeset_errors(changeset) do
      changeset.errors
      |> Enum.map(fn {field, {message, _}} -> "#{field} #{message}" end)
      |> Enum.join(", ")
    end
  end

  defmodule ValidateTransformations do
    @moduledoc false
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      request_transformations =
        Ash.Changeset.get_attribute(changeset, :request_transformations) || []

      response_transformations =
        Ash.Changeset.get_attribute(changeset, :response_transformations) || []

      with :ok <- validate_transformations_format(request_transformations, "request"),
           :ok <- validate_transformations_format(response_transformations, "response") do
        changeset
      else
        {:error, message} ->
          if String.contains?(message, "request") do
            Ash.Changeset.add_error(changeset, field: :request_transformations, message: message)
          else
            Ash.Changeset.add_error(changeset, field: :response_transformations, message: message)
          end
      end
    end

    defp validate_transformations_format(transformations, type) when is_list(transformations) do
      Enum.reduce_while(transformations, :ok, fn transformation, _acc ->
        case Transformation.changeset(%Transformation{}, transformation) do
          %{valid?: true} ->
            {:cont, :ok}

          changeset ->
            {:halt,
             {:error, "Invalid #{type} transformation: #{format_changeset_errors(changeset)}"}}
        end
      end)
    end

    defp validate_transformations_format(_, type),
      do: {:error, "#{type}_transformations must be a list"}

    defp format_changeset_errors(changeset) do
      changeset.errors
      |> Enum.map(fn {field, {message, _}} -> "#{field} #{message}" end)
      |> Enum.join(", ")
    end
  end
end
