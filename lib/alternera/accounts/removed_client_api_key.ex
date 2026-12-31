defmodule Alternera.Accounts.RemovedClientApiKey do
  @moduledoc """
  The hash of a client API key that was removed, kept so that a request
  still sending it can be told apart from any other unknown key:
  `Proxy.ClientUse.unknown_keys/3` matches the hashes of the keys nobody
  has against these, and the client's page shows what still sends one of
  its removed keys. Matching the key's first characters instead would show
  one client's leftover traffic, and its addresses, on another's page.

  Written by `Changes.KeepRemovedClientApiKey` when a key is destroyed;
  the key's version history leaves the hash out, which is why it is kept
  here. Read and written only by the system; rows older than
  `refusals_retention_days` (90) are deleted by `Proxy.ClientUse.Flusher`.
  Not exported.

  A client ID and secret from another platform (`existing_pair`) is kept for
  as long as its tenant, also after its client is deleted
  (`Changes.KeepDeletedClientPairs`), when it has no client: where the upstream still checks such pairs, one
  removed here must stay refused rather than become a pair only the upstream
  knows (`Proxy.ApiKeySignIn.attempt_pair/3`).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "client_api_keys_removed"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :client, on_delete: :nilify
    end

    custom_indexes do
      index [:removed_at], all_tenants?: true
      index [:tenant_id, :client_id], all_tenants?: true
    end
  end

  actions do
    defaults [:read, :destroy]

    create :keep do
      accept [
        :id,
        :key_hash,
        :digest_encrypted,
        :key_hint,
        :removed_at,
        :client_id,
        :existing_pair
      ]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    attribute :id, :uuid do
      primary_key? true
      allow_nil? false
      public? true
      writable? true
      description "The removed key's id."
    end

    attribute :key_hash, :string do
      allow_nil? false
      public? true
    end

    attribute :digest_encrypted, :binary do
      sensitive? true
      description "As the key's own (`Accounts.ClientApiKey`)."
    end

    attribute :key_hint, :string do
      allow_nil? false
      public? true
    end

    attribute :existing_pair, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the key was a client ID and secret from another platform."
    end

    attribute :removed_at, :utc_datetime do
      allow_nil? false
      public? true
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :client, Alternera.Accounts.Client do
      description "None once the client is deleted."
      public? true
      attribute_writable? true
    end
  end
end
