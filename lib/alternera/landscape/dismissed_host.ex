defmodule Alternera.Landscape.DismissedHost do
  @moduledoc """
  A host the tenant chose not to name as a system (spec 070): telemetry, a
  package mirror. It is left out of the unassigned hosts
  (`Landscape.Traffic.unassigned/3`) until it is restored, which deletes
  the row. A dismissed host that an endpoint later claims belongs to that
  system as any other host does.

  The host is stored as `HostPattern.normalize/1` gives it (lower case, no
  trailing dot, no port): every port of it is dismissed.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "dismissed_hosts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :dismiss do
      primary? true
      accept [:host]
      upsert? true
      upsert_identity :unique_host
      upsert_fields []

      change fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :host) do
          host when is_binary(host) ->
            Ash.Changeset.force_change_attribute(
              changeset,
              :host,
              Alternera.HostPattern.normalize(host)
            )

          _other ->
            changeset
        end
      end
    end

    destroy :restore do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type(:destroy) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  validations do
    validate string_length(:host, min: 1, max: 253)
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :host, :string do
      allow_nil? false
      public? true
      constraints max_length: 300
      description "The host, without a port."
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_host, [:tenant_id, :host]
  end
end
