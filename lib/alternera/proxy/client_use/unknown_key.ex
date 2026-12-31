defmodule Alternera.Proxy.ClientUse.UnknownKey do
  @moduledoc """
  Requests refused for an API key nobody has, per tenant, day (UTC), key
  hash (`Accounts.ClientApiKey.hash/1` of the key sent) and address, summed
  over every node, with the last time one came. The client's page matches
  the hashes against the client's removed keys
  (`Proxy.ClientUse.unknown_keys/3`): something still sending a key that
  was taken away. The hash, not the key's first characters, so a key of
  another client that starts the same way is never shown, and the row holds
  nothing the client sent but its address.

  A key nobody has names no client, so the row is the tenant's. Once a
  tenant has `unknown_keys_per_day` (1,000) rows a day, a new hint or
  address is not stored that day; the check is per write of up to 500
  rows, so one write can pass the cap by that much. The price of the cap:
  a flood of random keys can fill a tenant's day before a removed key is
  sent again, and that key then does not show on the client's page that
  day.
  Written by `Proxy.ClientUse.Flusher`, and its hashes brought under a new
  server key by `Accounts.ClientKeyRekey`; rows older than
  `refusals_retention_days` (90) are deleted. Not exported.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "client_unknown_keys"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index [:day], all_tenants?: true
      index [:tenant_id, :day, :key_hash], all_tenants?: true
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
    attribute :day, :date do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :key_hash, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :address, :string do
      primary_key? true
      allow_nil? false
      public? true
    end

    attribute :refused, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :last_at, :utc_datetime do
      allow_nil? false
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
  end
end
