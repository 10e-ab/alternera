defmodule Alternera.Pipelines.StoreConfig do
  @moduledoc """
  The settings of one named pipeline store (spec 062).

  This row is the part of a store that is shared by all instances: the
  store's name, its default time to live, its limits, whether its keys and
  values are secret, and its `kind`. A store with no row is local and works
  with the tenant defaults (`Alternera.Settings.store_settings/1`).

  A `:local` store keeps its entries in memory on each instance apart. A
  `:synchronized` store has one owner instance per key across the cluster
  (`Pipelines.Store.Ring`); `on_unavailable` says what a call does while
  that owner cannot be reached. A `:persistent` store keeps its entries in
  the database (`Pipelines.StoreEntry`, `Pipelines.Store.Persistent`);
  `when_full`, `reads`, `during_outage` and `read_cache_ms` are its own.
  Reads from memory and the use of a store during a database outage need
  a copy of the whole store on each instance (`Pipelines.Store.Copies`), so
  a store too large for one is refused them
  (`Pipelines.StoreConfig.FitsInMemory`). Making a store synchronized
  needs the `synchronized_store` licence, making it persistent the
  `persistent_store` licence; making it local again never needs either.

  Every write invalidates the limits cache of
  `Alternera.Pipelines.Store.Limits` for the tenant, on every instance.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits

  @writable_fields [
    :name,
    :default_ttl_seconds,
    :max_entries,
    :max_value_bytes,
    :max_bytes,
    :secret,
    :description,
    :kind,
    :on_unavailable,
    :when_full,
    :reads,
    :during_outage,
    :read_cache_ms
  ]

  postgres do
    table "pipeline_store_configs"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Pipelines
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

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Synchronized and persistent stores are licensed. Setting a store
    # back to local stays free, so a lapsed installation can still make a
    # store local.
    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAttributeTo, attribute: :kind, values: [:synchronized]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :synchronized_store}
      authorize_if always()
    end

    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAnyAttribute, attributes: [:on_unavailable]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :synchronized_store}
      authorize_if always()
    end

    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAttributeTo, attribute: :kind, values: [:persistent]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :persistent_store}
      authorize_if always()
    end

    policy [
      action_type([:create, :update]),
      {Alternera.Policies.ChangingAnyAttribute,
       attributes: [:when_full, :reads, :during_outage, :read_cache_ms]}
    ] do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :persistent_store}
      authorize_if always()
    end

    # Any tenant member may read store configs.
    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Tenant admins and developers write them.
    policy action_type([:create, :update, :destroy]) do
      # A key acts with the lower of its role and its owner's: a
      # log_viewer key of a tenant admin must not pass on the owner's
      # membership (`ApiKeyRole` only fails to authorize, it never forbids).
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end

    # The secret mark is a tenant admin's: a developer reads masked, and
    # taking the mark off (an update, an upsert over the row, deleting
    # the row) would show them the store's values.
    policy [
      action_type([:create, :update, :destroy]),
      {Alternera.Pipelines.StoreConfig.ChangesSecret, []}
    ] do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  validations do
    validate {Alternera.Pipelines.StoreConfig.FitsInMemory, []}, on: [:create, :update]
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

      description "Most entries the store holds on one instance, or in all for a persistent store (nil = tenant default)"
    end

    attribute :max_value_bytes, :integer do
      public? true
      constraints min: 1
      description "Largest single value in bytes (nil = tenant default)"
    end

    attribute :max_bytes, :integer do
      public? true
      constraints min: 1

      description "Most bytes the store holds on one instance, or in all for a persistent store (nil = tenant default)"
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
      constraints one_of: [:local, :synchronized, :persistent]

      description "Where the entries live: local (each proxy instance keeps its own in memory), synchronized (in memory, one owner instance per key across the cluster, so every instance sees one value) or persistent (in the database, shared by every instance and kept through restarts). Synchronized needs the synchronized_store licence, persistent the persistent_store licence"
    end

    attribute :on_unavailable, :atom do
      allow_nil? false
      default :fail
      public? true
      constraints one_of: [:fail, :local]

      description "What a synchronized store does when the instance that owns a key cannot be reached: fail (the step fails with store_unavailable) or local (this instance keeps the key itself until the owner is back, so the count or the seen-list is per instance meanwhile)"
    end

    attribute :when_full, :atom do
      allow_nil? false
      default :refuse
      public? true
      constraints one_of: [:refuse, :evict]

      description "What a persistent store does with a new key when it holds max_entries or max_bytes: refuse (the write fails with store_full; keys that are there can still be changed) or evict (the entries that expire soonest, then the oldest, are removed first)"
    end

    attribute :reads, :atom do
      allow_nil? false
      default :memory
      public? true
      constraints one_of: [:memory, :database]

      description "Where a persistent store's reads are answered: memory (from a copy of the whole store on each instance, no database call; a change made on another instance is seen within moments, at most about 30 seconds) or database. Writes and updates always go to the database first. A store over 100,000 entries or 50 MB is read from the database"
    end

    attribute :during_outage, :atom do
      allow_nil? false
      default :read_only
      public? true
      constraints one_of: [:refuse, :read_only, :read_write]

      description "What a persistent store does while the database is away and Database offline mode is on: refuse (reads and writes fail with store_unavailable), read_only (reads are answered from the instance's copy, writes fail) or read_write (writes are kept in memory too and stored when the database is back; two instances can both write one key, so not for payments or locks). A store over 100,000 entries or 50 MB refuses"
    end

    attribute :read_cache_ms, :integer do
      allow_nil? false
      default 1_000
      public? true
      constraints min: 0, max: 60_000

      description "With reads from the database: how long, in milliseconds, each instance may answer a read of a persistent store from what it read last before asking the database again (0 = always ask). A write elsewhere normally reaches every copy at once; this is the bound when it does not"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 500
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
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
