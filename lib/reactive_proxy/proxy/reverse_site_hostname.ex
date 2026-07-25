defmodule ReactiveProxy.Proxy.ReverseSiteHostname do
  @moduledoc """
  One row per public hostname claimed by a `ReverseSite`
  (`specs/026-reverse-proxy-support/data-model.md` §2).

  Carries the GLOBAL (cross-tenant) `hostname` uniqueness constraint — the
  entire purpose of this child table (FR-008). Deliberately NOT
  multitenant: the availability check in
  `ReverseSite.Changes.ManageHostnames` must be able to see every tenant's
  claimed hostnames, not just the caller's own tenant's rows. `tenant_id` is
  a plain denormalized attribute (for vhost-cache loads), not an
  Ash multitenancy attribute.

  Managed exclusively via `ReverseSite`'s create/update actions
  (`ReactiveProxy.Proxy.ReverseSite.Changes.ManageHostnames`, always with
  `authorize?: false`) — never exposed as its own JSON:API route. Policies
  deny all direct access except reads reached THROUGH a visible parent
  `ReverseSite` (relationship/aggregate loads).
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "reverse_site_hostnames"
    repo ReactiveProxy.Repo

    references do
      reference :reverse_site, on_delete: :delete
    end

    custom_indexes do
      # Backs the ON DELETE CASCADE from reverse_sites and ManageHostnames'
      # per-site child queries.
      index [:reverse_site_id]
    end
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :destroy
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:reverse_site_id, :tenant_id, :hostname, :wildcard]
    end

    destroy :destroy do
      primary? true
    end
  end

  policies do
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reads are allowed ONLY when loaded through a `ReverseSite` the actor
    # can already see (the `:hostnames` aggregate / `:hostname_records`
    # relationship) — the parent's own policies scope which sites those
    # are, so this leaks nothing across tenants. Without this, the
    # aggregate silently returns [] for tenant-admin actors.
    policy action_type(:read) do
      authorize_if accessing_from(ReactiveProxy.Proxy.ReverseSite, :hostname_records)
    end

    # Writes only ever happen internally (`authorize?: false`) from
    # `ReverseSite.Changes.ManageHostnames` — no direct external access.
    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :hostname, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "Normalized (lowercase, no trailing dot) exact or `*.`-wildcard hostname"
    end

    attribute :wildcard, :boolean do
      allow_nil? false
      default false
      public? true
      description "Derived at write: true when `hostname` starts with `*.`"
    end

    attribute :reverse_site_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
      description "Denormalized owner tenant id, for vhost-cache loads without a join"
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :reverse_site, ReactiveProxy.Proxy.ReverseSite do
      allow_nil? false
      attribute_writable? true
    end
  end

  identities do
    # GLOBAL uniqueness — no tenant scoping. This is what makes the create
    # via `ReverseSite.Changes.ManageHostnames` refuse a hostname already
    # claimed by ANY tenant (FR-008 / acceptance scenario 7).
    identity :unique_hostname, [:hostname]
  end
end
