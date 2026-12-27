defmodule Alternera.Testing.SimulatorHost do
  @moduledoc """
  A real system the tenant's simulations may call, and how fast.

  With no row, no simulation reaches any real system: a call the run would
  let through fails instead (`Testing.Simulator.ProxyHook`). A row allows the
  hosts its pattern matches (an exact host or `*.` and a domain, never every
  host) and, with a rate, holds back the calls that would exceed it, counted
  over all of the tenant's runs together. Only a tenant admin changes them. A running simulation reads them
  when it starts and again when they change.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Testing.Changes.{AnnounceSimulatorHosts, NormalizeHostPattern}
  alias Alternera.Testing.Validations.HostPattern

  postgres do
    table "simulator_hosts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain Alternera.Testing
    define :list, action: :list
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read]

    read :list do
      description "The tenant's allowed hosts by pattern."
      prepare build(sort: [host_pattern: :asc])
    end

    create :create do
      primary? true
      accept [:tenant_id, :host_pattern, :max_per_second]
      change NormalizeHostPattern
      validate HostPattern
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:host_pattern, :max_per_second]
      change NormalizeHostPattern
      validate HostPattern
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  changes do
    change AnnounceSimulatorHosts, on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :host_pattern, :string do
      allow_nil? false
      public? true
      constraints max_length: 500

      description "The host a simulation may call: an exact host, or `*.` and a domain."
    end

    attribute :max_per_second, :integer do
      public? true
      constraints min: 1, max: 100_000

      description "The most calls a second the tenant's simulations may send to it. Empty: no limit."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_host, [:tenant_id, :host_pattern]
  end
end
