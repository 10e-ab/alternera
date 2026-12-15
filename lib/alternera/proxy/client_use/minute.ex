defmodule Alternera.Proxy.ClientUse.Minute do
  @moduledoc """
  How many requests a client made in one minute at one bucket (`site:<id>`
  or `forward`), summed over every node: one row per tenant, client,
  bucket and minute (UTC, the minute's start).

  Written only by `Proxy.ClientUse.Flusher`, with one
  `INSERT … ON CONFLICT DO UPDATE SET calls = calls + EXCLUDED.calls` per
  tick for every node's finished minutes, which is why it is a plain table
  rather than an action. Rows older than `minutes_retention_days` (31) are
  deleted. Use is not configuration, so it is not exported.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "client_use_minutes"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :client, on_delete: :delete
    end

    custom_indexes do
      index [:minute], all_tenants?: true
      index [:tenant_id, :client_id, :minute], all_tenants?: true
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
    attribute :bucket, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :minute, :utc_datetime do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :calls, :integer do
      allow_nil? false
      default 0
      public? true
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      primary_key? true
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :client, Alternera.Accounts.Client do
      primary_key? true
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end
end
