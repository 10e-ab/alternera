defmodule ReactiveProxy.SSL.ProxyClientCertificateTombstone do
  @moduledoc """
  The fingerprint of a deleted `ReactiveProxy.SSL.ProxyClientCertificate`,
  and the tenant that deleted it.

  A client still configured with a deleted certificate keeps presenting it.
  Without a record of the deletion, any other tenant could register that same
  certificate and the holder would authenticate into it and be recorded
  there. `ValidateProxyClientCertificate` refuses a fingerprint tombstoned by
  a DIFFERENT tenant; the deleting tenant may register it again.

  Written by `ReactiveProxy.SSL.Changes.TombstoneProxyClientCertificate` inside
  the destroy's transaction, so every caller (UI, MCP, JSON:API) leaves one.
  Tenants cannot be deleted while they still hold certificates (they are
  deletion blockers), so every certificate of a deleted tenant went through
  that destroy first.

  `tenant_id` is a plain uuid, deliberately neither a foreign key nor
  attribute multitenancy: the row is looked up globally and must survive the
  tenant. System-only: no tenant role, super admin included, reads or writes
  it, and it is exposed over no JSON:API, GraphQL or MCP surface.
  """

  use Ash.Resource,
    domain: ReactiveProxy.SSL,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_client_certificate_tombstones"
    repo ReactiveProxy.Repo
  end

  actions do
    defaults [:read]

    # Upsert on the fingerprint: when the certificate is deleted again, the
    # tombstone belongs to the tenant that deleted it last (the same tenant
    # keeps its row, with a fresh timestamp).
    create :record do
      accept [:fingerprint_sha256, :tenant_id]
      upsert? true
      upsert_identity :unique_fingerprint
      upsert_fields [:tenant_id, :deleted_at]
      change set_attribute(:deleted_at, &DateTime.utc_now/0)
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

  attributes do
    uuid_primary_key :id

    attribute :fingerprint_sha256, :string do
      allow_nil? false
      constraints min_length: 1
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
    end

    attribute :deleted_at, :utc_datetime_usec do
      allow_nil? false
    end
  end

  identities do
    identity :unique_fingerprint, [:fingerprint_sha256]
  end
end
