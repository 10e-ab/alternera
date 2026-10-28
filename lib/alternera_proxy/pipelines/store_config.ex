defmodule AlterneraProxy.Pipelines.StoreConfig do
  @moduledoc """
  The settings of one named pipeline store (spec 062).

  The entries of a store live in memory on each proxy instance; this row is
  the part that is shared by all instances: the store's name, its default
  time to live, its limits and whether its keys and values are secret. A
  store with no row works with the tenant defaults
  (`AlterneraProxy.Settings.store_settings/1`).

  Every write invalidates the limits cache of
  `AlterneraProxy.Pipelines.Store.Limits` for the tenant, on this instance.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Pipelines.Store.Limits

  @writable_fields [
    :name,
    :default_ttl_seconds,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :secret,
    :description
  ]

  postgres do
    table "pipeline_store_configs"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Pipelines
    define :list_for_tenant, action: :for_tenant, args: [:tenant_id]

    define :get_by_name,
      action: :by_name,
      args: [:tenant_id, :name],
      get?: true,
      not_found_error?: false

    define :upsert, action: :upsert, args: [:tenant_id, :name]
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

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
      accept [:tenant_id | @writable_fields]

      change after_transaction(&__MODULE__.invalidate_limits/3)
    end

    create :upsert do
      description "Create the config of a store, or replace the one of that name"

      accept @writable_fields
      upsert? true
      upsert_identity :unique_name
      upsert_fields @writable_fields

      argument :tenant_id, :uuid, allow_nil?: false

      change set_attribute(:tenant_id, arg(:tenant_id))
      change after_transaction(&__MODULE__.invalidate_limits/3)
    end

    update :update do
      primary? true
      require_atomic? false
      accept @writable_fields

      change after_transaction(&__MODULE__.invalidate_limits/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change after_transaction(&__MODULE__.invalidate_limits/3)
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Any tenant member may read store configs.
    policy action_type(:read) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Only tenant admins write them.
    policy action_type([:create, :update, :destroy]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 64, match: ~r/^[A-Za-z0-9_.-]+$/
      description "Store name: letters, digits, underscore, dot and hyphen, 1-64 characters"
    end

    attribute :default_ttl_seconds, :integer do
      public? true
      constraints min: 0

      description "Time to live of an entry when the write names none (nil = tenant default; 0 = never expires)"
    end

    attribute :max_entries, :integer do
      public? true
      constraints min: 1
      description "Most entries the store holds (nil = tenant default)"
    end

    attribute :max_value_bytes, :integer do
      public? true
      constraints min: 1
      description "Largest single value in bytes (nil = tenant default)"
    end

    attribute :max_bytes, :integer do
      public? true
      constraints min: 1
      description "Most bytes the store holds on one instance (nil = tenant default)"
    end

    attribute :secret, :boolean do
      allow_nil? false
      default false
      public? true
      description "Mask the keys and values of this store in recordings and views"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 500
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name], message: "A store with this name already exists"
  end

  @doc false
  def invalidate_limits(_changeset, {:ok, record}, _context) do
    Limits.invalidate(record.tenant_id)
    {:ok, record}
  end

  def invalidate_limits(_changeset, {:error, error}, _context), do: {:error, error}
end
