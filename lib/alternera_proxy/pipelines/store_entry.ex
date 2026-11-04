defmodule AlterneraProxy.Pipelines.StoreEntry do
  @moduledoc """
  One entry of a persistent pipeline store: the table
  `pipeline_store_entries`, shared by every proxy instance and kept
  through restarts.

  The resource defines the table and its migration. The store reads and
  writes it through `AlterneraProxy.Pipelines.Store.Persistent`, in SQL on
  `AlterneraProxy.Repo`, not through Ash actions: a Store step runs on
  every request, and an action's overhead per call would be most of the
  cost. It has no actions of its own.

  `value` is the entry's value in the external term format
  (`:erlang.term_to_binary/1`), read back with
  `Plug.Crypto.non_executable_binary_to_term(bin, [:safe])`; `value_bytes` is its size as the store's limits measure it.
  `written_at` and `expires_at` are the database's clock, so every
  instance reads the same times.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "pipeline_store_entries"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      # The sweeper's expired rows.
      index [:expires_at], where: "expires_at IS NOT NULL", all_tenants?: true
      # A store's entries in the order eviction takes them.
      index [:tenant_id, :store, :expires_at, :written_at],
        name: "pipeline_store_entries_eviction_index"
    end
  end

  actions do
    defaults []
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    attribute :store, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :key, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :readable_key, :string do
      allow_nil? false
      public? true
    end

    attribute :value, :binary do
      allow_nil? false
    end

    attribute :value_bytes, :integer do
      allow_nil? false
      public? true
    end

    attribute :written_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :expires_at, :utc_datetime_usec do
      public? true
    end
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      primary_key? true
      allow_nil? false
      public? true
    end
  end
end
