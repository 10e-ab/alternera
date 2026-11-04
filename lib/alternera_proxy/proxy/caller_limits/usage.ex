defmodule AlterneraProxy.Proxy.CallerLimits.Usage do
  @moduledoc """
  How many requests a caller has made in a quota window, summed over every
  node: one row per tenant, caller key (`ReverseSignIn.caller_key/2`),
  bucket (`site:<id>` or `forward`), period (`day` or `month`) and window
  start (UTC).

  Written only by `CallerLimits.Flusher`, with one
  `INSERT … ON CONFLICT DO UPDATE SET used = used + EXCLUDED.used` per tick
  for every node's pending counts, which is why it is a plain table rather
  than an action: the add has to happen in the database. Rows of windows
  that ended more than `caller_quota_retention_days` ago are deleted.
  Usage is not configuration, so it is not exported.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "caller_quota_usage"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index [:window_start], all_tenants?: true
    end
  end

  actions do
    defaults [:read, :destroy]
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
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
    global? true
  end

  attributes do
    attribute :caller_key, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :bucket, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :period, :string do
      primary_key? true
      allow_nil? false
      public? true
      constraints match: ~r/\A(day|month)\z/
    end

    attribute :window_start, :utc_datetime do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :used, :integer do
      allow_nil? false
      default 0
      public? true
    end

    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      primary_key? true
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end
end
