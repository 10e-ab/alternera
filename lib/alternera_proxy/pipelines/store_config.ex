defmodule AlterneraProxy.Pipelines.StoreConfig do
  @moduledoc """
  The settings of one named pipeline store (spec 062).

  The entries of a store live in memory; this row is the part that is
  shared by all instances: the store's name, its default time to live, its
  limits, whether its keys and values are secret, and its `kind`. A store
  with no row is local and works with the tenant defaults
  (`AlterneraProxy.Settings.store_settings/1`).

  A `:local` store keeps its entries on each instance apart. A
  `:synchronized` store has one owner instance per key across the cluster
  (`Pipelines.Store.Ring`); `on_unavailable` says what a call does while
  that owner cannot be reached. Setting either away from its default needs
  the `synchronized_store` licence; setting it back never does.

  Every write invalidates the limits cache of
  `AlterneraProxy.Pipelines.Store.Limits` for the tenant, on every instance.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits

  @writable_fields [
    :name,
    :default_ttl_seconds,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :secret,
    :description,
    :kind,
    :on_unavailable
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

    # A synchronized store is licensed. Setting it back to the defaults
    # stays free, so a lapsed installation can still make a store local.
    policy [
      action_type([:create, :update]),
      {AlterneraProxy.Policies.ChangingAnyAttribute, attributes: [:kind, :on_unavailable]}
    ] do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :synchronized_store}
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

    attribute :kind, :atom do
      allow_nil? false
      default :local
      public? true
      constraints one_of: [:local, :synchronized]

      description "Where the entries live: local (each proxy instance keeps its own) or synchronized (one owner instance per key across the cluster, so every instance sees one value). Synchronized needs the synchronized_store licence"
    end

    attribute :on_unavailable, :atom do
      allow_nil? false
      default :fail
      public? true
      constraints one_of: [:fail, :local]

      description "What a synchronized store does when the instance that owns a key cannot be reached: fail (the step fails with store_unavailable) or local (this instance keeps the key itself until the owner is back, so the count or the seen-list is per instance meanwhile)"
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
  # The new settings reach every node; a store whose kind changed starts
  # empty in its new kind (`Store.clear_on_every_node/2`).
  def invalidate_limits(changeset, {:ok, record}, _context) do
    Limits.broadcast_invalidate(record.tenant_id)
    if kind_changed?(changeset, record), do: clear_store(record)
    {:ok, record}
  end

  def invalidate_limits(_changeset, {:error, error}, _context), do: {:error, error}

  # A store with no row is local, so a new row or a removed one changes
  # the kind when it is (or was) synchronized.
  defp kind_changed?(%{action_type: :create}, record), do: record.kind != :local
  defp kind_changed?(%{action_type: :destroy}, record), do: record.kind != :local
  defp kind_changed?(%{data: %{kind: before}}, record), do: before != record.kind

  defp clear_store(record) do
    case Store.clear_on_every_node(record.tenant_id, {:named, record.name}) do
      {:ok, _count} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Pipeline store: could not empty #{record.name} (tenant #{record.tenant_id}) " <>
            "after its kind changed: #{inspect(reason)}"
        )
    end
  end
end
