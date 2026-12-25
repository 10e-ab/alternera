defmodule Alternera.Landscape.ClientPart do
  @moduledoc """
  What a person is to a client (plan 072 phase 9, "Login for other
  people"): one part today, `:handles_keys`, given by an admin and by
  nothing else. No part in a system or in the client brings it along,
  because it is about a secret.

  A person with the part and a guest login in the tenant may make,
  replace, end and remove the client's API keys themselves. That right is
  an Ash policy on `Accounts.ClientApiKey`
  (`Accounts.Checks.HandlesClientKeys`), which reads this table; what the
  person may not do (the client's APIs and plan) stays the admin's.

  Like `SystemRole`, every change is kept as a version with who made it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  @parts [:handles_keys]

  @doc "The parts a person can have in a client."
  def parts, do: @parts

  postgres do
    table "client_parts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :person, on_delete: :delete
      reference :client, on_delete: :delete
    end

    custom_indexes do
      index [:client_id]
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id, :person_id, :client_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:actor, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:person_id, :client_id, :part]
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

  changes do
    change {Alternera.Changes.TouchParent, parents: [{Alternera.Landscape.Person, :person_id}]},
      on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :part, :atom do
      allow_nil? false
      public? true
      default :handles_keys
      constraints one_of: @parts
      description "handles_keys: makes, replaces and removes the client's keys."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :person, Alternera.Landscape.Person do
      allow_nil? false
      public? true
    end

    belongs_to :client, Alternera.Accounts.Client do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :one_part, [:tenant_id, :person_id, :client_id] do
      message "this person already has a part in the client"
    end
  end
end
